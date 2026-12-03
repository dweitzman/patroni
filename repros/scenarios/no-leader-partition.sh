# no-leader-partition: with check_timeline on, one isolated node stops writes for the whole cluster; the partition
# version of no-leader.
# Config: 4 nodes, 2 acks, rewind and check_timeline; in every run: quorum mode, strict mode, no watchdog device.
# Observed behavior:
#   - STALL (no leader): no writes while one node is isolated, though the three connected nodes hold every
#     acknowledged commit; it ends when that node's links return
#   - no data loss
# Bad luck needed:
#   - two partitions in sequence (setup; the partition version of the two-step outage): two nodes lose replication,
#     the leader writes once more, then it and the last node are cut off; every node keeps running
#   - the new leader is cut off; the only voter promotes alone
#   - that voter is cut off within seconds, after recording its timeline in etcd but before any node streams it;
#     the outage lasts as long as its isolation
#   - no crashes
# What happens (the shared setup is setup_shared_partition in lib/common.sh; n2 and n4 may swap roles):
#  1-3. As in no-leader, with partitions: n2 leads timeline 2 under ANY 1 (n4) with /sync quorum 0, holding the
#       acknowledged commit, flushed by n4; n1 and n3 are cut off from everything.
#  4. n2 is cut off from everything. n4, the only voter, wins alone, promotes to timeline 3 and records it in
#     /history.
#  5. n4 is cut off from everything before any node has received timeline 3.
#  6. n2, n1 and n3 get their links back. Each is below the cluster timeline (3), so check_timeline refuses each.
#  7. After 90 s n4's links are restored; n4 passes the check and takes the key.
# Run: ./reproduce.sh no-leader-partition --rewind on --check-timeline on --sync-count 2 --attempts 3
# Expected: NO LEADER while n4 is cut off, although the three connected nodes hold every acknowledged commit.
# Results (2026-12-03, four clusters running at once):
#   4 nodes, 2 acks, rewind and check_timeline:
#     NO LEADER 3 of 3, for 65 to 67 s of each 90 s partition, then recovered
# Earlier runs, each alone (2026-11-29 to 12-03; Patroni 4.1.5 from PyPI, or this branch before the parallel run):
#   the same config (2026-11-29): NO LEADER 3 of 3, about 66 s of each 90 s partition
# shellcheck shell=bash disable=SC2034,SC2016   # sourced by reproduce.sh, which reads ABOUT and SETUP_FN
ABOUT="PARTITION: the new leader is cut off right after recording its timeline; no survivor may lead until it returns"
SETUP_FN=setup_shared_partition
PARTITION_LEN=90   # how long the node that recorded the new timeline stays cut off
scenario() {
  local since t0 tcut lead waited out
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  isolate "$WINNER"; story "$WINNER was cut off from everything"
  log "STEP4 cut $WINNER off from everything (n1 and n3 already are); waiting for $VOTER to win and record its new timeline"
  wait_for 90 is_leader "$VOTER" || { broken "$VOTER did not take the key"; return; }
  wait_for 60 on_timeline "$VOTER" 3 && wait_for 60 history_records 2 || { broken "$VOTER did not record timeline 3 in /history"; return; }
  log "STEP4 $VOTER leads on timeline 3; /history records it (cluster timeline 3). No other node is reachable."
  isolate "$VOTER"; tcut=$(date +%s); story "$VOTER promoted to timeline 3 and was cut off before any node received it"
  log "STEP5 cut $VOTER off"
  reconnect "$WINNER" n1 n3; story "$WINNER, n1 and n3 got their links back"
  log "STEP6 restored the links of $WINNER, n1 and n3 (below the cluster timeline); waiting for $VOTER's key to expire"
  wait_for 60 no_leader || { broken "$VOTER's key did not expire"; return; }
  t0=$(date +%s); wait_for $((PARTITION_LEN - (t0 - tcut))) has_leader; lead=$(leader); waited=$(( $(date +%s) - t0 ))
  refusals "$since" "$WINNER" n1 n3
  if [ -n "$lead" ]; then log "STEP6 a leader appeared during the partition after $waited s: $lead"; return; fi
  reconnect "$VOTER"; log "STEP7 restored $VOTER's links after a $PARTITION_LEN s partition; waiting for a leader"
  wait_for 200 has_leader || { broken "no leader even after $VOTER's links were restored"; return; }
  out=$(( $(date +%s) - t0 ))
  STALLED="NO LEADER: the cluster had no leader for $out s; every candidate was refused by check_timeline (cluster timeline 3, candidates on 2 and 1) while $VOTER was cut off; it recovered by itself when $VOTER's links were restored ($(leader) took the key). No acknowledged commit was at stake ($VOTER acknowledged nothing on timeline 3)."
  note "STEP7 $STALLED"
}
