# hung-patroni-slow-link: two primaries acknowledge commits at once when the leader's Patroni hangs and one standby's
# etcd link is slow.
# Config: 4 nodes, 1 ack, rewind and check_timeline, etcd delay 400 ms, continuous writes; in every run: quorum mode,
#   strict mode, no watchdog device. Not covered: a working watchdog (watchdog.mode required on a host with a
#   device), which resets the hung node before its key expires; not expected to reproduce then.
# Observed behavior:
#   - SPLIT BRAIN: two primaries acknowledge commits at once (0.5 to 2.6 s in the latest run; 3 to 13 commits on the
#     old one)
#   - SILENT DATA LOSS: the commits the old primary acknowledged after the new one promoted are discarded when it is
#     rewound, as are those it acknowledged after the slow standby had voted but before the promotion
# Bad luck needed:
#   - the leader's Patroni hangs for about a minute while its Postgres keeps running, and no watchdog resets it
#   - one standby's etcd link is slow both ways (400 ms here); much slower (2000 ms) exceeds Patroni's etcd
#     timeouts and acts as a cut, so the others defer to that standby and no node leads
#   - no crashes, no write lull, nothing timed against the leader key
# What happens (the new leader is n2 or n3; the log says which):
#  1. Healthy cluster, n1 leads under ANY 1 (n2,n3,n4). n4's link to etcd is slow both ways from the start. A writer
#     commits rows to n1 throughout, and the acknowledged commit is made on n1.
#  2. n1's Patroni HA process hangs (SIGSTOP to it alone); n1's Postgres keeps running as primary and the writer
#     keeps writing.
#  3. n1's key expires. A new leader wins with the others' votes and promotes; a second writer commits to it. n4
#     learns of the new leader late, and until it repoints it keeps acknowledging n1: a vote is only a read.
#  4. After 60 s n1's Patroni resumes, sees it lost the key, and demotes n1.
# Run: ./reproduce.sh hung-patroni-slow-link --rewind on --check-timeline on --sync-count 1 --dcs-delay 400
#      --workload continuous --attempts 3
#   Without --dcs-delay this is the control: every standby repoints at once and there is no split.
# Expected: SPLIT BRAIN, unless n4 itself wins.
# Results (2026-12-03, four clusters running at once):
#   4 nodes, 1 ack, rewind and check_timeline, etcd delay 400 ms, continuous writes:
#     SPLIT BRAIN 3 of 3: n1 acknowledged 12, 3 and 13 commits after the new leader promoted, for 2.4, 0.5 and
#     2.6 s; 17, 7 and 17 acknowledged rows lost
# Earlier runs, each alone (2026-11-29 to 12-03; Patroni 4.1.5 from PyPI, or this branch before the parallel run):
#   the same config (2026-11-30): SPLIT BRAIN 3 of 3 (6, 12 and 17 commits; 7, 17 and 18 rows lost); also on this
#     branch alone: SPLIT BRAIN 3 of 3
#   4 nodes, 1 ack, rewind and check_timeline, continuous writes (control, no delay): no split, 0 of 2
# shellcheck shell=bash disable=SC2034,SC2016   # sourced by reproduce.sh, which reads ABOUT and SETUP_FN
ABOUT="HUNG PATRONI + SLOW ETCD LINK: the leader's Patroni hangs; n4's etcd link is slow (--dcs-delay; needs --workload continuous)"
SETUP_FN=setup_stall
STALL_LEN=60    # how long n1's Patroni hangs
SLOW=n4         # the standby with the slow etcd link (--dcs-delay each way)
N1_IP=$PR_PG_NET.11

setup_stall() {
  [ "$WORKLOAD" = continuous ] || { log "hung-patroni-slow-link needs --workload continuous"; return 1; }
  WINNER=n1
  if [ "$DCS_DELAY_MS" != 0 ]; then
    slow_link_both "$SLOW" "$DCS_DELAY_MS" || { log "tc netem failed"; return 1; }
    log "STEP1 $SLOW's etcd link delayed $DCS_DELAY_MS ms each way"
  fi
  sleep 5; commit_acked STEP1
}
# Delay both directions of node $1's etcd link by $2 ms: its own egress, and etcd's egress to it (tc run from a
# helper container in etcd's network namespace).
slow_link_both() {
  slow_etcd "$1" "$2" || return 1
  docker run --rm --net "container:$(ctr etcd)" --cap-add NET_ADMIN -u root --entrypoint sh "$PR_IMAGE" -c \
    "tc qdisc add dev eth0 root handle 1: prio && tc qdisc add dev eth0 parent 1:3 handle 30: netem delay $2ms &&
     tc filter add dev eth0 parent 1:0 protocol ip u32 match ip dst $PR_DCS_NET.$(ip_octet "$1")/32 flowid 1:3"
}
client_clock() { docker exec "$(ctr client)" date +%s.%N; }   # the writers' clock
# Patroni as PID 1 forks: PID 1 only forwards signals and reaps (Postgres is its child); the HA loop runs in the child.
ha_loop_pid() { docker exec "$(ctr "$1")" sh -c 'for p in /proc/[0-9]*; do grep -q "^Name:.patroni" $p/status && grep -q "^PPid:.1$" $p/status && echo ${p#/proc/}; done'; }
hang()   { docker exec "$(ctr "$1")" sh -c "kill -STOP $(ha_loop_pid "$1")"; }
resume() { docker exec "$(ctr "$1")" sh -c "kill -CONT $(ha_loop_pid "$1")"; }
role_of() { sql "$1" 'select case when pg_is_in_recovery() then $$standby$$ else $$primary$$ end'; }
# Acknowledged commits in the writers' logs from host $1 (an IP), as epoch times.
acks_from() { cat "$OUT"/workload*.log | awk -v h="$1" '$1 == "ACK" && $4 == h {print $3}' | sort -n; }
before() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a < b) }'; }   # $1 < $2, as decimal epoch times
minus()  { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", a - b }'; }

scenario() {
  local t0 new new_ip promoted n_old first_new last_old
  local streaming="select application_name||' '||state||' '||sync_state||' flush '||flush_lsn from pg_stat_replication order by 1"
  local pid state; pid=$(ha_loop_pid n1)
  # shellcheck disable=SC2086
  set -- $pid; [ $# = 1 ] || { broken "could not find exactly one Patroni HA process on n1 (found: '$pid')"; return; }
  t0=$(client_clock); hang n1
  state=$(docker exec "$(ctr n1)" grep State "/proc/$pid/status" | tr -s '\t' ' ')
  case "$state" in *stopped*) ;; *) broken "n1's Patroni HA process did not stop ($state)"; return;; esac
  log "STEP2 hung n1's Patroni HA process ($state); n1's Postgres keeps running; the writer keeps writing."
  story "n1's Patroni hung while its Postgres kept serving"
  if ! wait_for 150 leader_other_than n1; then
    STALLED="NO LEADER: no node took the key within 150 s of the hang"; log "no new leader"; resume n1; return
  fi
  new=$(leader); new_ip=$PR_PG_NET.$(ip_octet "$new")
  wait_for 60 is_primary "$new" || log "$new took the key but did not promote"
  promoted=$(client_clock)
  log "STEP3 $new holds the key and is primary ($(sql "$new" 'show synchronous_standby_names')); n1 is still $(role_of n1)"
  story "$new took the key and promoted while n1 was still primary"
  docker exec -i "$(ctr client)" python3 - x "$new_ip" < lib/workload.py > "$OUT/workload2.log" 2>&1 &
  WORKLOAD2_PID=$!
  log "  second writer started, connected only to $new (rows x<n>, logs to workload2.log)"
  sleep 5
  note "  during the overlap: n1 $(role_of n1) under $(sql n1 'show synchronous_standby_names'), streaming to it: $(sql n1 "$streaming" | tr '\n' ';')"
  note "  during the overlap: $new $(role_of "$new") under $(sql "$new" 'show synchronous_standby_names'), streaming to it: $(sql "$new" "$streaming" | tr '\n' ';')"
  local deadline; deadline=$(awk -v t="$t0" -v l="$STALL_LEN" 'BEGIN { printf "%.3f", t + l }')
  while before "$(client_clock)" "$deadline"; do sleep 2; done
  positions
  resume n1
  log "STEP4 resumed n1's Patroni after $STALL_LEN s; waiting 30 s for it to demote"; story "n1's Patroni resumed after $STALL_LEN s"
  sleep 30; log "  n1 is now $(role_of n1)"
  n_old=$(acks_from "$N1_IP" | awk -v p="$promoted" '$1 > p' | wc -l | tr -d ' ')
  last_old=$(acks_from "$N1_IP" | tail -1); first_new=$(acks_from "$new_ip" | head -1)
  if [ "$n_old" = 0 ]; then SPLIT="No split brain: n1 acknowledged nothing after $new was promoted."; note "$SPLIT"; return; fi
  SPLIT_ACKS=$n_old
  SPLIT="SPLIT BRAIN: n1 acknowledged $n_old commit(s) after $new was promoted (last $(minus "$last_old" "$promoted") s after)"
  if [ -n "$first_new" ] && before "$first_new" "$last_old"; then
    SPLIT+="; both acknowledged in the same window ($new's first ack came $(minus "$last_old" "$first_new") s before n1's last)."
  else
    SPLIT+="; $new's first ack came after n1's last."
  fi
  note "$SPLIT"
}
