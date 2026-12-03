# timeline-collision-aligned: every standby's data files end up corrupted, and their acknowledgements still
# count, after two promotions pick the same timeline id; a mechanism demonstration in which the script
# lines up the WAL record boundaries on purpose.
# Config: 3 nodes, 1 ack, rewind and check_timeline, etcd delay 2500 ms; in every run: quorum mode, strict mode, no
#   watchdog device. A working watchdog would not help: no process stalls.
# Observed behavior:
#   - SILENT DATA LOSS: the commit acknowledged on n2 is gone from the active leader n1
#   - DATA FILES CORRUPT: both standbys replay n1's timeline 2 on top of pages from n2's timeline 2, which the
#     rewind check treats as the same timeline (postgresql/rewind.py:261-262: equal timeline ids, no rewind);
#     amcheck fails on them and their rows match no committed state
#   - their acknowledgements still count: both stay quorum standbys of n1
# Bad luck needed:
#   - as in switchover-partition's wedged case: an operator switchover, the new leader's etcd link turning slow, and
#     a partition that leaves the old leader alone with etcd before it has streamed from the new one
#   - the old leader's clients keep writing; their commits hang, but the WAL is on its disk
#   - ENGINEERED, not bad luck: the script pads the old leader's WAL with non-transactional messages (ordinary SQL,
#     no commit) of chosen sizes, so that a record ends exactly where the standbys' last record ends. Without this
#     alignment Postgres stops the stream at the seam and the cluster wedges instead (see Results)
# What happens:
#  1. A table `pad` is created while healthy. Switchover n1 -> n2; n2's etcd link turns slow, so its /sync and
#     /history writes are late; n1 is cut off from replication before it streams timeline 2; then
#     {n1, etcd} | {n2, n3}.
#  2. The client commits a row on n2 (acknowledged by n3); n2's clients also write about 200 KB into `pad`.
#  3. n2 demotes. n1 takes the key with zero votes (as in switchover-partition), passes check_timeline because
#     /history still says timeline 1, and promotes. It never saw n2's timeline 2 history, so it also picks timeline 2.
#     A client of n1 writes a row; the commit hangs, is cancelled, and stays committed on n1 only.
#  4. The script reads n3's last replayed record (start Q, length L) with pg_waldump and pads n1's WAL so that n1 has
#     a record at Q of length L; n1's next record then links back to Q, as n3's replay expects.
#  5. The partition heals. The rewind check compares timeline ids (postgresql/rewind.py:261-262); they are equal,
#     so no rewind runs and both standbys follow n1. Their replay accepts n1's records and applies them to pages
#     that hold n2's history.
# Possible mitigations (not prototyped):
#   - prevent the stale election (see switchover-partition); then n1 is never elected here
#   - give every promotion its own timeline id: allocate it with a compare-and-set in etcd and steer Postgres to it
#     with placeholder history files; or keep history files in a shared WAL archive, Postgres's own way of keeping
#     ids unique
#   - decide divergence from Patroni's own /history rather than the timeline id alone
#   - in Postgres: identify a timeline by more than its number, e.g. a random identifier per timeline in history
#     files and page headers, which streaming and pg_rewind would compare (for equal ids pg_rewind reports "source and
#     target cluster are on the same timeline" and rewinds nothing)
# Run: ./reproduce.sh timeline-collision-aligned --rewind on --check-timeline on --nodes 3 --sync-count 1
#      --dcs-delay 2500 --attempts 3
# Expected: DATA LOST, with REPLICA INCONSISTENT on both standbys (amcheck errors, rows that differ from the
#   leader's). SCHEDULE BROKE if the collision does not happen or a concurrent WAL record breaks the alignment.
# Results (2026-12-03, run alone):
#   3 nodes, 1 ack, rewind and check_timeline, etcd delay 2500 ms:
#     DATA LOST 3 of 3, each with both standbys corrupt (amcheck: "item order invariant violated" on t_pkey; rows
#     {acked, base, marker} where the leader has {base, marker, n1-row}) and still acknowledging n1's commits
#   Without the alignment, same schedule (earlier experiments): the cluster wedged, 1 of 1, and also when a standby
#     restarted after the partition healed, 3 of 3; Postgres stopped the stream at the seam
# shellcheck shell=bash disable=SC2034,SC2016   # sourced by reproduce.sh, which reads ABOUT and SETUP_FN
ABOUT="TIMELINE COLLISION + ENGINEERED WAL ALIGNMENT: switchover, slow etcd link, partition; two promotions share timeline 2"
SETUP_FN=setup_aligned
PGWAL=/data/pgdata/pg_wal

setup_aligned() {
  [ "$DCS_DELAY_MS" != 0 ] || { log "timeline-collision-aligned needs --dcs-delay"; return 1; }
  sql n1 "create table pad(v text)" >/dev/null
  sleep 5
  log "STEP1 switchover n1 -> n2; /sync=$(syncv)"
  docker exec "$(ctr n1)" patronictl -c /tmp/patroni.yml switchover --leader n1 --candidate n2 --force > "$OUT/switchover.txt" 2>&1 &
  wait_for_fast 80 is_leader n2 || { log "n2 never took the key"; return 1; }
  cut_replication n1   # n1 never streams n2's timeline 2
  slow_etcd n2 "$DCS_DELAY_MS" || { log "tc netem failed"; return 1; }
  wait_for 30 is_primary n2 || { log "n2 did not promote"; return 1; }
  wait_for_fast 20 streams_from n2 n3 || { log "n3 never streamed from n2; setup failed"; return 1; }
  # shellcheck disable=SC2086
  cut_etcd $STANDBYS
  note "STEP1 {n1, etcd} | {$(echo "$STANDBYS" | tr ' ' ,)}; /sync=$(syncv); /history=$(etcd get --print-value-only /service/demo/history)"
  story "switchover n1 -> n2; n1 cut off before streaming timeline 2; {n1, etcd} | {$(echo "$STANDBYS" | tr ' ' ,)}"
  WINNER=n2; commit_acked STEP2 || return 1
  sql n2 "insert into pad select repeat(md5(g::text), 4) from generate_series(1, 1500) g" >/dev/null
  log "STEP2 n2's clients wrote about 200 KB into pad (n2 at $(sql n2 'select pg_current_wal_lsn()'))"
}

# LSN arithmetic and the padding plan, in Python: WAL positions skip page headers (24 bytes, 40 at a segment start)
# and every record start is 8-byte aligned in the header-free byte stream.
walcalc() {
  python3 - "$@" <<'EOF'
import sys
PAGE, SEG = 8192, 16 * 1024 * 1024
USEG = (PAGE - 40) + (SEG // PAGE - 1) * (PAGE - 24)
def num(s): hi, lo = s.split('/'); return (int(hi, 16) << 32) | int(lo, 16)
def lsn(n): return '%X/%X' % (n >> 32, n & 0xFFFFFFFF)   # Postgres's own format
def bp(p):   # an LSN past its page header -> position in the header-free stream
    seg, off = divmod(p, SEG); page, po = divmod(off, PAGE)
    return seg * USEG + (po - 40 if page == 0 else (PAGE - 40) + (page - 1) * (PAGE - 24) + po - 24)
def start(b):   # header-free position -> the LSN where a record starting there begins
    seg, r = divmod(b, USEG)
    if r < PAGE - 40: return seg * SEG + 40 + r
    page, po = divmod(r - (PAGE - 40), PAGE - 24)
    return seg * SEG + (page + 1) * PAGE + 24 + po
align = lambda n: (n + 7) // 8 * 8
op = sys.argv[1]
if op == 'gap':      # header-free bytes from record start C to record start Q
    print(bp(num(sys.argv[3])) - bp(num(sys.argv[2])))
elif op == 'next':   # where the record after a record at Q of length L starts
    print(lsn(start(bp(num(sys.argv[2])) + align(int(sys.argv[3])))))
EOF
}
waldump() { docker exec "$(ctr "$1")" pg_waldump -p "$PGWAL" -t 2 -s "$2" 2>/dev/null; }
# Records from LSN $2 on, as "lsn tot_len prev rmgr", LSNs in Postgres's format (pg_waldump zero-pads them). WAL a
# non-transactional message wrote is on disk only once the WAL writer flushes it, a fraction of a second later.
records() {
  sleep 1
  waldump "$1" "$2" | sed -nE 's/^rmgr: ([A-Za-z]+) +len \(rec\/tot\): +[0-9]+\/ *([0-9]+), .*lsn: ([0-9A-F]+\/[0-9A-F]+), prev ([0-9A-F]+\/[0-9A-F]+).*/\3 \2 \4 \1/p' |
    sed -E 's#/0+([0-9A-F])#/\1#g'
}
# Non-transactional WAL messages of $@ bytes each, in one statement (no commit, so no wait for a standby).
emit() {
  local k s=""
  for k; do s+="${s:+, }pg_logical_emit_message(false, 'p', repeat('x', $k))"; done
  sql n1 "select $s" >/dev/null
}
insert_lsn() { sql n1 'select pg_current_wal_insert_lsn()'; }

# A client commit on n1 that waits for a standby, which the client gives up on after 2 s: the wait is cancelled
# (statement_timeout does not end it) and the commit stays on n1 only.
hung_commit() {
  docker exec "$(ctr n1)" timeout 30 psql -X -q -U postgres -h 127.0.0.1 -c "$1" >/dev/null 2>&1 &
  sleep 2; sql n1 "select pg_cancel_backend(pid) from pg_stat_activity where wait_event = 'SyncRep'" >/dev/null
  wait $!
}

scenario() {
  local tl p q len n c gap ovs ovl k1 k2 tot from rec
  story "the acknowledged commit was made on n2"
  wait_for 90 not_primary n2
  wait_for 150 is_leader n1 || { STALLED="NO LEADER: n1 did not take the key within 150 s"; story "no new leader"; return; }
  wait_for 60 is_primary n1 || { broken "n1 took the key but did not promote"; return; }
  tl=$(timeline_of n1)
  note "STEP3 n1 took the key and promoted to timeline $tl ($(pos n1)); n2's promotion was also timeline 2"
  story "n1 took the key and promoted to timeline $tl"
  [ "$tl" = 2 ] || { broken "no timeline-id collision: n1 is on timeline $tl"; return; }
  [ "$(has_acked n1)" = 0 ] && { note "STEP3 n1 lacks the acknowledged commit"; LOST_AT=STEP3; }
  wait_for 60 eval '[ "$(sql n1 "select timeline_id from pg_control_checkpoint()")" = 2 ]'   # end-of-recovery checkpoint done
  hung_commit "insert into t values('n1-row', 'written on n1 during the partition')"
  log "STEP3 a client of n1 wrote row n1-row (commit hung, then cancelled; committed on n1 only)"

  # n3's last replayed record: start Q, length L; its next record would start at N.
  wait_for 30 eval '[ "$(sql n3 "select coalesce(pg_last_wal_receive_lsn() <= pg_last_wal_replay_lsn(), true)")" = t ]'
  p=$(sql n3 'select pg_last_wal_replay_lsn()')
  from=$(sql n1 "select '$p'::pg_lsn - 65536")
  rec=$(records n3 "$from")
  read -r q len <<< "$(echo "$rec" | python3 -c "
import sys
p = sys.argv[1]; num = lambda s: (int(s.split('/')[0], 16) << 32) | int(s.split('/')[1], 16)
last = [l.split() for l in sys.stdin if l.strip() and num(l.split()[0]) < num(p)][-1]
print(last[0], last[1])" "$p")"
  [ -n "$q" ] || { broken "could not read n3's last replayed record before $p"; return; }
  n=$(walcalc next "$q" "$len")
  note "STEP4 n3 replayed to $p: its last record starts at $q (length $len); the next would start at $n. n2 is at $(sql n2 'select pg_last_wal_replay_lsn()')"

  # Pad n1 up to Q in bulk, leaving room to calibrate.
  c=$(insert_lsn); gap=$(walcalc gap "$c" "$q")
  [ "$gap" -gt 2000 ] || { broken "n1 ($c) is already within $gap bytes of $q; cannot align"; return; }
  while [ "$gap" -gt 20000 ]; do
    emit $(( gap - 10000 > 1000000 ? 1000000 : gap - 10000 )); c=$(insert_lsn); gap=$(walcalc gap "$c" "$q")
  done
  # Calibrate: a short-form message (10 bytes) and a long-form one (1000 bytes).
  emit 10 1000
  read -r ovs ovl <<< "$(records n1 "$c" | awk '$4 == "LogicalMessage" {print $2}' | head -2 | tr '\n' ' ' | awk '{print $1 - 10, $2 - 1000}')"
  [ -n "$ovl" ] || { broken "could not calibrate message sizes on n1"; return; }
  c=$(insert_lsn); gap=$(walcalc gap "$c" "$q")
  # One message from C that ends where Q starts, then one of n3's length L at Q.
  k1=$(( gap - ovl )); tot=$len
  if [ $(( tot - ovs )) -ge 0 ] && [ $(( tot - ovs + 26 )) -le 255 ]; then k2=$(( tot - ovs )); else k2=$(( tot - ovl )); fi
  [ "$k1" -ge 256 ] && [ "$k2" -ge 0 ] || { broken "no message sizes fit (gap $gap, length $len, overheads $ovs/$ovl)"; return; }
  emit "$k1" "$k2"
  local at; at=$(records n1 "$c" | awk -v q="$q" '$1 == q')
  if [ -z "$at" ] || [ "$(echo "$at" | awk '{print $2}')" != "$len" ] || [ "$(insert_lsn)" != "$n" ]; then
    broken "alignment failed: n1 record at $q: '${at:-none}'; n1 now at $(insert_lsn), wanted $n"; return
  fi
  note "STEP4 aligned: n1 has a record at $q of length $len (calibrated message overheads $ovs and $ovl); n1's next record starts at $n, as n3 expects"
  story "the script padded n1's WAL so its record boundaries line up with n3's"
}
