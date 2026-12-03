# shellcheck shell=bash
# Shared steps for every scenario, sourced by ./reproduce.sh. The only actions: crashes (docker kill), restarts,
# network cuts and delays, client SQL, and reads of state. Patroni and Postgres do every election, rewind and
# promotion themselves.
#
# Nodes are n1 to n4 (containers pr-n1 to pr-n4, or prK-n1 to prK-n4 with --instance K); n1 leads at the start.
# Rows of table t: base; acked, the commit the client sees succeed; unacked1..5000, a write no standby
# acknowledges; marker-..., commits that prove the final leader is active.
#
# State shared with the scenarios and reproduce.sh:
#   OUT                  this attempt's output directory (set by reproduce.sh)
#   WINNER, VOTER        the node that leads after step 2 of the shared setup, and the other one of n2 and n4
#   ACK_TIME, ACK_LSN, ACK_SSN, ACK_BY   when, where, under which synchronous_standby_names and by whom the
#                        acknowledged commit was acknowledged
#   STORY                the events of the attempt, for the verdict (appended to by story)
#   LOST_AT              the step at which a leader without the acknowledged commit was elected
#   STALLED              set by a scenario when no node could lead: the verdict becomes NO LEADER
#   SPLIT, SPLIT_ACKS    set by hung-patroni-slow-link: what the old primary acknowledged after the new one
#                        promoted, and how many commits
#   BROKEN               set (by broken) when a step of the schedule did not happen: the attempt is not counted
#   CHECK_FAILED         set when the final check could not be made: the attempt is not counted
#   OUTCOME, HEADLINE, VERDICT   set by the verdict at the end of the attempt
NODES="n1 n2 n3"; [ "${NODE_COUNT:-4}" = 3 ] || NODES+=" n4"   # --nodes 3 drops n4
STANDBYS=${NODES#n1 }

# --- Logging -------------------------------------------------------------------------------------------------------
log()   { echo "$(date +%H:%M:%S) $*" | tee -a "$OUT/events.log"; }
note()  { echo "$*" >> "$OUT/evidence.txt"; log "$*"; }   # also kept for the end-of-attempt summary
story() { STORY="${STORY:+$STORY; }$*"; }                 # one event of the story told in the verdict
# A step of the schedule did not happen: log it, and do not count the attempt.
broken() { BROKEN="${BROKEN:+$BROKEN; }$*"; log "SCHEDULE BROKE: $*"; }

# --- Reading state -------------------------------------------------------------------------------------------------
etcd()   { docker exec "$(ctr etcd)" etcdctl "$@" 2>/dev/null; }
leader() { etcd get --print-value-only /service/demo/leader | head -1; }
syncv()  { etcd get --print-value-only /service/demo/sync | head -1; }
# The newest timeline recorded in /history (a JSON list of [timeline, lsn, ...] entries).
history_timeline() { etcd get --print-value-only /service/demo/history | grep -oE '\[[0-9]+' | tail -1 | tr -d '['; }
# Client SQL on node $1. Bounded, so a commit waiting for a standby never hangs the harness.
sql() { local n=$1; shift; docker exec "$(ctr "$n")" timeout 60 psql -X -tA -U postgres -h 127.0.0.1 -c "$@" 2>/dev/null; }
# A field of node $1's Patroni REST status, as a jq filter. Bounded, so a frozen Patroni never hangs the harness.
api() { docker exec "$(ctr "$1")" sh -c "curl -s -m 5 localhost:8008/patroni | jq -r '$2'" 2>/dev/null; }
timeline_of() { api "$1" .timeline; }
has_acked()   { sql "$1" "select count(*) from t where id='acked'"; }
# Role, timeline and the WAL position Patroni reports to voters (the highest of its written, received and replayed).
pos() {
  local s; s=$(api "$1" '"\(.role) \(.timeline) \([.xlog.location, .xlog.received_location, .xlog.replayed_location] | map(select(. != null)) | max // 0)"')
  [ -n "$s" ] || return
  # shellcheck disable=SC2086
  set -- $s
  if [ "$2" = null ]; then echo "$1, Postgres not running"; else printf '%s timeline %s position 0x%x' "$1" "$2" "${3:-0}"; fi
}
positions() { local n; for n in $NODES; do log "  $n: $(pos "$n"), has the acknowledged commit: $(has_acked "$n")"; done; }
# Each node's first check_timeline refusal since $1.
refusals() {
  local since=$1 n; shift
  for n; do docker logs --since "$since" "$(ctr "$n")" 2>&1 | grep -m1 "behind last known cluster timeline" | sed "s/^.*INFO: /  [$n] /"; done |
    tee -a "$OUT/events.log"
}
# Election lines from every node's Patroni log since $1.
votes() {
  local n pattern="Got quorum vote|promoted self|Could not take out TTL lock|ahead of my|timeline .* behind"
  pattern+="|Exception when working with leader|starting as a secondary|running pg_rewind"
  for n in $NODES; do
    docker logs --since "$1" "$(ctr "$n")" 2>&1 | grep -E "$pattern" | sed "s/^/  [$n] /" | cut -c1-150
  done | tee -a "$OUT/events.log"
}

# --- Conditions, for wait_for ---------------------------------------------------------------------------------------
# Wait up to $1 seconds for a command to succeed.
wait_for() { local secs=$1 i; shift; for ((i = 0; i < secs; i++)); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
# The same, polling every 0.2 s, for the few steps whose timing matters (switchover-partition).
wait_for_fast() { local secs=$1 i; shift; for ((i = 0; i < secs * 5; i++)); do "$@" >/dev/null 2>&1 && return 0; sleep 0.2; done; return 1; }
is_leader()         { [ "$(leader)" = "$1" ]; }
has_leader()        { [ -n "$(leader)" ]; }
no_leader()         { [ -z "$(leader)" ]; }
leader_other_than() { local l; l=$(leader); [ -n "$l" ] && [ "$l" != "$1" ]; }
running()           { [ "$(api "$1" .state)" = running ]; }
is_primary()        { [ "$(sql "$1" 'select pg_is_in_recovery()')" = f ]; }
not_primary()       { [ "$(sql "$1" 'select pg_is_in_recovery()')" != f ]; }
on_timeline()       { [ "$(timeline_of "$1")" = "$2" ]; }
history_records()   { [ "$(history_timeline)" = "$1" ]; }   # the switch from timeline $1 to $1 + 1 is recorded
all_standbys_synchronous() {   # /sync lists every standby
  local n; for n in $STANDBYS; do syncv | grep -qE "\"sync_standby\":\"[^\"]*\b$n\b" || return 1; done
}
streaming_count()   { [ "$(sql "$1" "select count(*) from pg_stat_replication where state='streaming'")" = "$2" ]; }
streams_from()      { [ "$(sql "$1" "select count(*) from pg_stat_replication where application_name='$2' and state='streaming'")" = 1 ]; }
received_past()     { [ "$(sql "$1" "select pg_last_wal_receive_lsn() > '$2'")" = t ]; }
replayed_past()     { [ "$(sql "$1" "select pg_last_wal_replay_lsn() >= '$2'")" = t ]; }
# $1 leads timeline 2 under ANY 1 ($2), and /sync has quorum 0.
leads_with_one_voter() {
  on_timeline "$1" 2 && [ "$(sql "$1" 'show synchronous_standby_names')" = "ANY 1 ($2)" ] && syncv | grep -q '"quorum":0'
}
has_quorum_standby() { [ "$(sql "$1" "select count(*) from pg_stat_replication where sync_state='quorum'")" = 1 ]; }

# --- Faults ----------------------------------------------------------------------------------------------------------
crash()   { local n; for n; do docker kill "$(ctr "$n")" >/dev/null; done; }    # power loss: the machine and its address vanish
restart() { local n; for n; do docker start "$(ctr "$n")" >/dev/null; done; }   # the server comes back
# Clean partitions: a node keeps running; only its network links change. n1 is $PR_PG_NET.11 (replication and
# REST) and $PR_DCS_NET.11 (etcd), and so on.
ip_octet()        { echo $((10 + ${1#n})); }
cut_replication() { local n; for n; do docker network disconnect "$PR_PROJECT-net" "$(ctr "$n")" >/dev/null 2>&1; done; }
cut_etcd()        { local n; for n; do docker network disconnect "$PR_PROJECT-dcs" "$(ctr "$n")" >/dev/null 2>&1; done; }
isolate()         { cut_replication "$@"; cut_etcd "$@"; }
reconnect_etcd()  { local n; for n; do docker network connect --ip "$PR_DCS_NET.$(ip_octet "$n")" "$PR_PROJECT-dcs" "$(ctr "$n")" >/dev/null 2>&1; done; }
reconnect() {
  local n; for n; do docker network connect --ip "$PR_PG_NET.$(ip_octet "$n")" "$PR_PROJECT-net" "$(ctr "$n")" >/dev/null 2>&1; done
  reconnect_etcd "$@"
}
# Delay node $1's packets to etcd by $2 ms (tc netem); a reconnect clears it.
slow_etcd() { docker exec -u root "$(ctr "$1")" sh -c "tc qdisc add dev \$(ip -o -4 addr | awk -v p=' $PR_DCS_NET.' 'index(\$0, p) {print \$2}') root netem delay $2ms"; }

# --- A healthy cluster: n1 leads, n2 to n4 are quorum standbys ------------------------------------------------------
cluster_up() {
  docker compose down -v >/dev/null 2>&1   # this instance only: the project is $PR_PROJECT
  docker compose build -q >/dev/null 2>&1 || { log "image build failed"; return 1; }
  docker compose up -d etcd n1 >/dev/null 2>&1
  wait_for 90 is_leader n1 || { log "n1 never became leader"; return 1; }
  # shellcheck disable=SC2086
  docker compose up -d $STANDBYS >/dev/null 2>&1
  wait_for 200 all_standbys_synchronous || { log "$STANDBYS never all became synchronous: $(syncv)"; return 1; }
  wait_for 60 streaming_count n1 "$(echo $STANDBYS | wc -w | tr -d ' ')"
  sql n1 "create table t(id text primary key, note text)" >/dev/null
  sql n1 "insert into t values('base', 'before any fault')" >/dev/null
  log "healthy: leader n1, synchronous_standby_names=$(sql n1 'show synchronous_standby_names'), /sync=$(syncv)"
  workload_start
}

# --- The shared setup, steps 1 to 3 ---------------------------------------------------------------------------------
# 1. n2 and n4 crash; n1's next write reaches only n3, so no standby can acknowledge it; then n1 and n3 crash.
# 2. n2 and n4 restart; one (WINNER) wins with the other's (VOTER's) vote and starts timeline 2.
# 3. The client commits the row acked on WINNER, and COMMIT returns success.
setup_shared() {
  local base ahead; base=$(sql n3 'select pg_last_wal_receive_lsn()')
  crash n2 n4
  write_unacked
  wait_for 6 received_past n3 "$base" || { log "n3 never received the unacknowledged write; setup failed"; return 1; }
  ahead=$(sql n3 'select pg_last_wal_receive_lsn()')
  crash n1 n3
  note "STEP1 n2 and n4 crashed; n1's unacknowledged write reached only n3 (to $ahead on timeline 1; n2 and n4 stopped at $base); n1 and n3 crashed."
  restart n2 n4
  elect_without_n3 && commit_acked STEP3
}
# The same with clean partitions instead of crashes; every node keeps running. In step 1, n2 and n4 lose the
# replication network (they keep etcd), then n1 and n3 are cut off from everything and n2 and n4 reconnect.
setup_shared_partition() {
  local base ahead; base=$(sql n3 'select pg_last_wal_receive_lsn()')
  cut_replication n2 n4
  write_unacked
  wait_for 6 received_past n3 "$base" || { log "n3 never received the unacknowledged write; setup failed"; return 1; }
  ahead=$(sql n3 'select pg_last_wal_receive_lsn()')
  isolate n1 n3; reconnect n2 n4
  note "STEP1 n2 and n4 lost the replication network (etcd kept); n1's unacknowledged write reached only n3 (to $ahead on timeline 1; n2 and n4 stopped at $base); then n1 and n3 were cut off from everything, etcd included."
  elect_without_n3 && commit_acked STEP3
}
# n1's write while n2 and n4 are gone; its COMMIT waits for a second standby that never answers.
write_unacked() {
  log "  n1 writes the unacknowledged rows under synchronous_standby_names=$(sql n1 'show synchronous_standby_names')"
  ( sql n1 "begin; insert into t select 'unacked'||g, repeat('u',200) from generate_series(1,5000) g; commit;" >/dev/null ) &
}
elect_without_n3() {
  wait_for 240 leader_other_than n1 || { log "no leader among n2 and n4"; return 1; }
  WINNER=$(leader); VOTER=n2; [ "$WINNER" = n2 ] && VOTER=n4
  wait_for 150 leads_with_one_voter "$WINNER" "$VOTER" || { log "$WINNER never reached ANY 1 ($VOTER): $(syncv)"; return 1; }
  wait_for 30 has_quorum_standby "$WINNER"
  note "STEP2 $WINNER won with $VOTER's vote and leads on timeline 2; synchronous_standby_names=ANY 1 ($VOTER), /sync=$(syncv)"
}

# The client commits the row acked on WINNER; $1 is the story's step label. Success means a quorum standby flushed
# it. A COMMIT that errors, or that does not return within 60 s (timeout kills the client), means the setup failed.
commit_acked() {
  local out
  if ! out=$(docker exec "$(ctr "$WINNER")" timeout 60 psql -X -tA -U postgres \
      -h 127.0.0.1 -c "insert into t values('acked', 'acknowledged under quorum commit')" 2>&1) ||
     echo "$out" | grep -qE "WARNING|ERROR"; then
    note "$1 the acknowledged commit did not return success ($out); setup failed"; return 1
  fi
  ACK_TIME=$(date +%H:%M:%S); ACK_LSN=$(sql "$WINNER" 'select pg_current_wal_lsn()')
  ACK_SSN=$(sql "$WINNER" 'show synchronous_standby_names')
  # Standbys that flushed it, not every quorum standby (a cut-off one stays listed until its walsender times out).
  ACK_BY=$(sql "$WINNER" "select string_agg(application_name, ', ') from pg_stat_replication where sync_state='quorum' and flush_lsn >= '$ACK_LSN'")
  ACK_BY=${ACK_BY:-a quorum of its standbys}
  note "$1 the acknowledged commit returned success at $ACK_TIME on $WINNER (acknowledged by $ACK_BY under $ACK_SSN; LSN at most $ACK_LSN, timeline $(timeline_of "$WINNER"))"
}

# Crash the current leader up to $2 times, labelling the k-th crash $1.k; stop as soon as a leader without the
# acknowledged commit is elected.
crash_leaders() {
  local label=$1 k old new since
  for ((k = 1; k <= $2; k++)); do
    old=$(leader); since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    crash "$old"; log "$label.$k crashed leader $old; waiting for its key to expire"
    wait_for 150 no_leader || { broken "the key of crashed leader $old did not expire"; return; }
    wait_for 200 has_leader || { broken "nobody took leadership after $old crashed"; return; }
    new=$(leader); votes "$since"; story "leader $old crashed, $new elected"
    if [ "$(has_acked "$new")" = 0 ]; then
      note "$label.$k new leader $new ($(pos "$new")) lacks the acknowledged commit"; LOST_AT=$label.$k; restart "$old"; return
    fi
    log "$label.$k new leader $new ($(pos "$new")) has the acknowledged commit"; restart "$old"
    wait_for 60 running "$old"; sleep 12   # let the restarted node settle before the next crash
  done
}

# --- Optional continuous-write workload (--workload continuous) ------------------------------------------------------
# A client commits numbered rows to whichever node is primary, throughout the attempt. Unknown outcomes (connection
# lost at commit) never count.
workload_start() {
  [ "${WORKLOAD:-}" = continuous ] || return 0
  docker compose up -d client >/dev/null 2>&1
  docker exec "$(ctr client)" rm -f /tmp/stop >/dev/null 2>&1
  docker exec -i -e PR_PG_NET="$PR_PG_NET" "$(ctr client)" python3 - < lib/workload.py > "$OUT/workload.log" 2>&1 &
  WORKLOAD_PID=$!
  log "workload: continuous writer started (logs to workload.log)"
}
# Stop the writers, then check every acknowledged row is on the final leader $1. Sets WORKLOAD_LOST.
workload_check() {
  WORKLOAD_LOST=0
  [ "${WORKLOAD:-}" = continuous ] || return 0
  docker exec "$(ctr client)" touch /tmp/stop >/dev/null 2>&1
  local p w; for p in ${WORKLOAD_PID:-} ${WORKLOAD2_PID:-}; do
    w=0; while kill -0 "$p" 2>/dev/null && [ $w -lt 30 ]; do sleep 1; w=$((w + 1)); done; kill "$p" 2>/dev/null
  done
  local acked missing
  acked=$(cat "$OUT"/workload*.log 2>/dev/null | grep -c '^ACK ')
  local present
  if ! present=$(sql "$1" "select id from w") || { [ "$acked" -gt 0 ] && [ -z "$present" ]; }; then
    CHECK_FAILED="${CHECK_FAILED:+$CHECK_FAILED; }could not read the workload table on $1"; return
  fi
  missing=$(comm -23 <(cat "$OUT"/workload*.log | grep '^ACK ' | awk '{print $2}' | sort -u) <(echo "$present" | sort -u))
  printf '%s\n' "$missing" | grep . > "$OUT/workload-missing.txt"
  if [ -z "$missing" ]; then log "  workload: all $acked acknowledged rows present on $1"; return; fi
  WORKLOAD_LOST=$(printf '%s\n' "$missing" | grep -c .)
  note "  WORKLOAD LOSS: $WORKLOAD_LOST of $acked acknowledged rows are absent from the final leader $1 (all in workload-missing.txt); first few: $(printf '%s\n' "$missing" | head -10 | tr '\n' ' ')"
}

# --- The end of every attempt: heal, check, verdict ------------------------------------------------------------------
heal_and_verdict() {
  # shellcheck disable=SC2086
  { reconnect $NODES; restart $NODES; } 2>/dev/null
  log "FINAL every node started and every link restored; settling 60 s"; sleep 60
  local final n; final=$(leader)
  if [ -z "$final" ]; then
    CHECK_FAILED="no node held the leader key after healing"; for n in $NODES; do docker logs "$(ctr "$n")" > "$OUT/patroni-$n.log" 2>&1; done
    decide ""; return
  fi
  docker exec "$(ctr "$final")" patronictl -c /tmp/patroni.yml list 2>/dev/null | tee -a "$OUT/events.log"
  for n in $NODES; do docker logs "$(ctr "$n")" > "$OUT/patroni-$n.log" 2>&1; done
  log "final leader: $final, $(pos "$final"), /sync=$(syncv)"
  # Prove the final leader active with a marker commit, then look for the acknowledged commit on that connection.
  docker exec -i "$(ctr "$final")" timeout 300 python3 - "$(echo "${OUT#out/}" | tr / -)" \
    < lib/final_primary_check.py > "$OUT/final-primary-check.txt" 2>&1
  cat "$OUT/final-primary-check.txt" >> "$OUT/events.log"
  [ "$(leader)" = "$final" ] || CHECK_FAILED="${CHECK_FAILED:+$CHECK_FAILED; }$final no longer held the leader key after the marker commit"
  log "replica consistency (same rows as $final, amcheck, WAL errors):"; replica_check "$final"
  workload_check "$final"
  for n in $NODES; do
    note "  rows on $n ($(pos "$n")): $(sql "$n" "select string_agg(id, ',' order by id) from t where id !~ '^(unacked|marker-)'")"
  done
  decide "$final"
}

# Replica consistency, for every standby streaming from the final leader $1. Inconsistent means a read or amcheck
# error at any replay position, or different rows for the same query once it has replayed past $1's position.
# Sets INCONSISTENT.
replica_check() {
  local final=$1 n st rows lead_rows chk target caught bad desc
  local rows_q="select string_agg(id||'='||md5(note), ',' order by id) from t where id !~ '^unacked'"
  INCONSISTENT=""
  sql "$final" "create extension if not exists amcheck" >/dev/null
  target=$(sql "$final" 'select pg_current_wal_lsn()'); lead_rows=$(sql "$final" "$rows_q")
  for n in $NODES; do
    [ "$n" = "$final" ] && continue
    st=$(sql "$final" "select state||' '||sync_state from pg_stat_replication where application_name='$n'")
    case "$st" in streaming*) ;; *) log "  replica $n: not streaming from $final (${st:-no connection})"; continue;; esac
    caught=yes; wait_for 30 replayed_past "$n" "$target" || caught=no
    rows=$(docker exec "$(ctr "$n")" timeout 30 psql -X -tA -U postgres -h 127.0.0.1 -c "$rows_q" 2>&1)
    chk=$(docker exec "$(ctr "$n")" timeout 30 psql -X -tA -U postgres -h 127.0.0.1 -c "select bt_index_check('t_pkey', true)" 2>&1 | tr '\n' ' ')
    echo "$chk" | grep -q "does not exist" && chk="(amcheck not replayed yet)"
    bad=""
    echo "$rows $chk" | grep -q "ERROR" && bad="a read or amcheck error"
    [ -z "$bad" ] && [ $caught = yes ] && [ "$rows" != "$lead_rows" ] && bad="different rows after replaying past $target"
    if [ -z "$bad" ]; then log "  replica $n ($st, replayed to target: $caught): no inconsistency found"; continue; fi
    desc="$n ($st from $final, replayed to target: $caught): $bad; rows {$(echo "$rows" | sed 's/=[0-9a-f]*//g')}"
    desc+=" vs leader {$(echo "$lead_rows" | sed 's/=[0-9a-f]*//g')}; amcheck: ${chk:-ok}"
    INCONSISTENT="${INCONSISTENT:+$INCONSISTENT; }$desc"; note "  REPLICA INCONSISTENT: $desc"
  done
}

# The verdict for final leader $1 (empty if none), from final-primary-check.txt. Sets OUTCOME, HEADLINE, VERDICT.
# Not counted: a schedule step that did not happen (BROKEN), or a final check that could not be made.
decide() {
  local final=$1 r="" result="" marker="" holders="" ssn=""
  [ -n "$final" ] && r=$(grep '^RESULT' "$OUT/final-primary-check.txt" 2>/dev/null)
  [ -n "$r" ] && IFS='|' read -r result marker holders ssn _ <<< "${r#RESULT }"
  [ -n "$final" ] && [ -z "$r" ] && CHECK_FAILED="${CHECK_FAILED:+$CHECK_FAILED; }the check on $final gave no result"
  local what="The acknowledged commit returned success at ${ACK_TIME:-?} on ${WINNER:-?} (acknowledged by ${ACK_BY:-?} under ${ACK_SSN:-?}). Then: ${STORY:-no further events}."
  if [ -n "${BROKEN:-}" ]; then
    OUTCOME=SETUP-FAILED; HEADLINE="SCHEDULE BROKE (not counted)"
    VERDICT="A step of the schedule did not happen: $BROKEN. This attempt does not count."; return
  fi
  if [ -n "${CHECK_FAILED:-}" ]; then
    OUTCOME=CHECK-FAILED; HEADLINE="CHECK FAILED (not counted)"
    VERDICT="$what The final check could not be made: $CHECK_FAILED. This attempt does not count."; return
  fi
  case "$result" in
    acked-absent)
      OUTCOME=DATA-LOST; HEADLINE="DATA LOST"
      VERDICT="$what Now $final is the active leader: a marker commit ($marker) returned success under $ssn (standbys at or past it: $holders), and on that same connection the acknowledged commit is missing.";;
    acked-present)
      OUTCOME=NO-LOSS; HEADLINE="NO LOSS"
      VERDICT="$what The acknowledged commit is present on the active leader $final (a marker commit there returned success under $ssn).";;
    *)  # No marker was acknowledged, so the leader is not proven active: never a loss verdict.
      if [ "$marker" = acked-absent-in-data ]; then
        OUTCOME=UNWRITABLE-ACKED-ABSENT; HEADLINE="UNWRITABLE, ACKNOWLEDGED COMMIT ABSENT FROM ITS DATA (not counted as loss)"
      else
        OUTCOME=UNWRITABLE-ACKED-PRESENT; HEADLINE="UNWRITABLE, ACKNOWLEDGED COMMIT PRESENT (not counted as loss)"
      fi
      VERDICT="$what Leader $final acknowledged no marker commit within 3 minutes (each attempt cancelled after 30 s), so it is not proven active and this is not counted as a loss. Read-only evidence: the acknowledged commit is ${marker#acked-} in $final's data.";;
  esac
  [ -n "$INCONSISTENT" ] && VERDICT+=" Also, a replica streaming from $final is inconsistent with it: $INCONSISTENT."
  if [ -n "${STALLED:-}" ] && [ "$OUTCOME" = NO-LOSS ]; then
    OUTCOME=NO-LEADER; HEADLINE="NO LEADER (availability; no data lost)"
    VERDICT="$STALLED Once the stranded node returned, $final took the key and the acknowledged commit is present on it."
  fi
  if [ "$WORKLOAD_LOST" -gt 0 ]; then
    VERDICT+=" Continuous workload: $WORKLOAD_LOST acknowledged row(s) absent from $final."
    [ "$OUTCOME" = NO-LOSS ] && { OUTCOME=DATA-LOST; HEADLINE="DATA LOST (continuous workload)"; }
  fi
  if [ "${SPLIT_ACKS:-0}" -gt 0 ]; then
    VERDICT+=" $SPLIT"
    OUTCOME="SPLIT-BRAIN"; HEADLINE="SPLIT BRAIN ($SPLIT_ACKS commits acknowledged by the old primary after the new one promoted; $WORKLOAD_LOST acknowledged rows lost)"
  elif [ -n "${SPLIT:-}" ]; then
    VERDICT+=" $SPLIT"
  fi
}
