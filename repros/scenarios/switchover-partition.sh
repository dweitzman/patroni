# switchover-partition: an acknowledged commit is lost after a switchover, a slow etcd link and a partition.
# Config: 3 nodes, 1 ack, rewind and check_timeline, etcd delay 2500 ms; in every run: quorum mode, strict mode, no
#   watchdog device. A working watchdog would not help: no process stalls.
# Observed behavior:
#   - SILENT DATA LOSS: a commit the client saw succeed is gone from the active leader; the cluster keeps running
#     and nothing tells the client or the operator
#   - not a stall: the old leader takes over at once and stays writable
# Bad luck needed:
#   - an operator switchover (routine maintenance)
#   - the new leader's link to etcd turns slow (2.5 s, under Patroni's etcd timeout) as it takes over
#   - within seconds, a partition leaves the old leader alone with etcd, cut off from the other nodes
#   - no crashes, no hung process
# What happens (three nodes; with four, n4 sits with n2 and n3, and a commit needs two acks):
#  1. Healthy cluster, n1 leads under ANY 1 (n2,n3). An operator switches over to n2 (patronictl switchover).
#  2. From the moment n2 takes the key, its packets to etcd are delayed (tc netem; replication and REST are not), so
#     n2's first /sync write is late: /sync still names n1. /sync is written in a new primary's first HA cycle
#     after promotion (ha.py:985-995).
#  3. Once n1 streams from n2, the network splits into {n1, etcd} | {n2, n3}. n2's /sync write never lands.
#  4. The client commits a row on n2 and COMMIT returns success, acknowledged by n3.
#  5. n2 cannot reach etcd and demotes; its key expires. n1 reaches no other node, so none is ahead of it, and the
#     leader /sync names counts as healthy with zero votes (ha.py:1385-1386): n1 takes the key and promotes from
#     before the acknowledged commit.
# Finally every link is restored; n2 and n3 are rewound onto n1's timeline, which discards the commit.
# Possible mitigations (not prototyped):
#   - write /sync naming the new primary before it promotes, and do not promote if that write fails
#   - require quorum votes even for the node /sync names, or refuse it when its own WAL shows a later timeline
#     (n1 streamed n2's timeline 2 before the cut)
#   - when the cut comes before n1 learns timeline 2, n1 also promotes to timeline 2 and the cluster wedges:
#     allocate timeline ids through etcd so that no two promotions share one
# Run: ./reproduce.sh switchover-partition --rewind on --check-timeline on --nodes 3 --sync-count 1 --dcs-delay 2500
#      --attempts 3
#   Four nodes, two acks per commit: --sync-count 2 in place of --nodes 3 --sync-count 1.
# Expected: DATA LOST. If the cut comes before n1 has learned timeline 2, n1 promotes to timeline 2 too and the
#   cluster wedges instead (UNWRITABLE). With no delay, n2's /sync write lands first; n1 then refuses, and no node
#   leads during the cut.
# Results (2026-12-03, four clusters running at once):
#   3 nodes, 1 ack, rewind and check_timeline, etcd delay 2500 ms:
#     DATA LOST 3 of 3
#   4 nodes, 2 acks, rewind and check_timeline, etcd delay 2500 ms:
#     DATA LOST 3 of 3
# Earlier runs, each alone (2026-11-29 to 12-03; Patroni 4.1.5 from PyPI, or this branch before the parallel run):
#   3 nodes, 1 ack, rewind and check_timeline, etcd delay 2500 ms: DATA LOST 2 of 3, twice (2026-12-03, and on this
#     branch alone before the parallel run); the others wedged: n1 promoted to timeline 2 as well (an id collision),
#     unwritable and without the acknowledged commit
#   4 nodes, 2 acks, rewind and check_timeline, etcd delay 2500 ms: DATA LOST 2 of 3 (2026-11-29) and 1 of 3 (on this
#     branch alone); the others wedged on the same id collision
# shellcheck shell=bash disable=SC2034,SC2016   # sourced by reproduce.sh, which reads ABOUT and SETUP_FN
ABOUT="PARTITION + SLOW ETCD LINK: switchover n1 -> n2, then {n1, etcd} | {n2, n3, n4} before n2's first /sync write"
SETUP_FN=setup_switchover

setup_switchover() {
  sleep 5
  log "STEP1 switchover n1 -> n2; /sync=$(syncv)"
  docker exec "$(ctr n1)" patronictl -c /tmp/patroni.yml switchover --leader n1 --candidate n2 --force > "$OUT/switchover.txt" 2>&1 &
  wait_for_fast 80 is_leader n2 || { log "n2 never took the key"; return 1; }
  if [ "$DCS_DELAY_MS" != 0 ]; then
    slow_etcd n2 "$DCS_DELAY_MS" || { log "tc netem failed"; return 1; }
    log "STEP2 n2's packets to etcd now delayed $DCS_DELAY_MS ms"
  fi
  # Wait until n1 streams from n2, so n1 follows n2's timeline and a later promotion of n1 picks a new timeline id
  # (otherwise both branches are timeline 2, which hides this loss behind a wedged cluster).
  wait_for_fast 20 streams_from n2 n1 || { log "n1 never streamed from n2; setup failed"; return 1; }
  # shellcheck disable=SC2086
  cut_etcd $STANDBYS; cut_replication n1
  log "  cut after n1 streamed from n2; n1's timeline: $(timeline_of n1)"
  note "STEP3 n2 took the leader key; then {n1, etcd} | {$(echo $STANDBYS | tr ' ' ,)}. /sync=$(syncv); /failover=$(etcd get --print-value-only /service/demo/failover)"
  story "switchover n1 -> n2; {n1, etcd} | {$(echo $STANDBYS | tr ' ' ,)} cut right after n2 took the key"
  WINNER=n2; wait_for 30 is_primary n2 || { log "n2 did not promote"; return 1; }
  commit_acked STEP4
}

scenario() {
  local since new; since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  story "the acknowledged commit was made on n2"
  wait_for 90 not_primary n2
  log "STEP5 n2 in recovery: $(sql n2 'select pg_is_in_recovery()') (empty: Postgres stopped); waiting for a new leader"
  if ! wait_for 150 leader_other_than n2; then
    STALLED="NO LEADER: no node took the leader key within 150 s of n2 demoting (/sync=$(syncv))."; story "no new leader"; return
  fi
  new=$(leader); votes "$since"
  docker logs --since "$since" "$(ctr "$new")" 2>&1 | grep -iE "failover|switchover|healthiest|quorum|leader race|acquired" |
    sed "s/^/  [$new] /" | cut -c1-170 | tee -a "$OUT/events.log"
  note "STEP5 $new took the key ($(pos "$new")); /sync=$(syncv)"
  story "n2 demoted; $new took the key"
  if [ "$(has_acked "$new")" = 0 ]; then note "STEP5 new leader $new lacks the acknowledged commit"; LOST_AT=STEP5; fi
}
