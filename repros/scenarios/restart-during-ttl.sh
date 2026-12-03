# restart-during-ttl: with rewind on but check_timeline off, a stale node is elected and an acknowledged commit is
# lost when nodes restart while a crashed leader's key is still alive.
# Config: 4 nodes, 2 acks, rewind, no check_timeline (as in Patroni's example postgres0.yml); in every run: quorum
#   mode, strict mode, no watchdog device.
# Observed behavior:
#   - SILENT DATA LOSS: a commit the client saw succeed is gone from the active leader; the cluster keeps running
#     and nothing tells the client or the operator
#   - UNDETECTED CORRUPTION: a standby replays the new leader's WAL on top of a different history; reads and amcheck
#     fail on it, yet it keeps streaming as a quorum standby (listed in synchronous_standby_names, so its
#     acknowledgements count)
# Bad luck needed:
#   - a full-cluster outage in two steps (setup): two nodes crash, the leader writes once more, then the last two
#     crash; the first two restart
#   - the new leader crashes
#   - the other two restart within its leader key's 30 s lifetime
#   - a race: the key must not expire during the restarted node's 3 s failing rewind check
#   - no network faults
# What happens (the shared setup is setup_shared in lib/common.sh; n2 and n4 may swap roles, and the log says which):
#  1. n2 and n4 crash. n1's next write reaches only n3, so no standby acknowledges it. n1 and n3 crash.
#     n3 now holds timeline-1 WAL past the point where n2 and n4 stopped.
#  2. n2 and n4 restart. n2 wins with n4's vote and starts timeline 2 under ANY 1 (n4).
#  3. The client commits a row on n2 and COMMIT returns success: n4 has flushed it. This is the acknowledged commit.
#  4. n2 crashes. n1 and n3 restart at once, while n2's leader key (ttl 30 s) still names it. n3's divergence check
#     cannot reach n2, so even with use_pg_rewind n3 starts as a replica on timeline 1, reporting a higher LSN than
#     the acknowledged commit's.
#  5. n2's key expires. n3 (and n1) race n4 and count n4's vote, because n4's LSN is not ahead of theirs. If n3 or
#     n1 wins, the acknowledged commit is lost, and n4 is later rewound onto the winner's history.
#  6. Only with --crashes N: the leader crashes up to N more times, as in restart-diverged.
# Finally every node restarts, and the verdict checks the active leader for the acknowledged commit, and every
# standby for corruption.
# Run: ./reproduce.sh restart-during-ttl --rewind on --sync-count 2 --attempts 10
# Expected: DATA LOST in some attempts. The winner can reuse timeline id 2, so n2, which holds the commit on its own
#   timeline 2, skips its rewind (postgresql/rewind.py:261-262: equal ids, no rewind), streams the winner's WAL on
#   top of its own, and stays a quorum standby while corrupt (REPLICA INCONSISTENT).
# Results (2026-12-03, four clusters running at once):
#   4 nodes, 2 acks, rewind, no check_timeline:
#     DATA LOST 1 of 4; no corrupt standby this time
# Earlier runs, each alone (2026-11-29 to 12-03; Patroni 4.1.5 from PyPI, or this branch before the parallel run):
#   the same config (2026-11-29): DATA LOST 3 of 6; 2 of the 3 losses also left a corrupt quorum standby
#   4 nodes, 2 acks, rewind and check_timeline: NO LOSS, 0 of 3
# shellcheck shell=bash disable=SC2034,SC2016   # sourced by reproduce.sh, which reads ABOUT and SETUP_FN
ABOUT="n2 crashes; n1 and n3 restart while its leader key is still alive; then up to --crashes more (default 0)"
scenario() {
  local since new; since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  crash "$WINNER"; restart n1 n3; story "$WINNER crashed, and n1 and n3 restarted while its leader key was alive"
  log "STEP4 crashed leader $WINNER; n1 and n3 restarted at once; the leader key still names $(leader)"
  wait_for 25 running n3 || { broken "n3 was not running 25 s after restarting"; return; }
  log "STEP4 n3 is running. The acknowledged commit is at or below $ACK_LSN on timeline 2. Reported positions:"
  positions
  wait_for 60 no_leader || { broken "the crashed leader's key did not expire"; return; }
  wait_for 200 has_leader || { broken "nobody took leadership"; return; }
  new=$(leader); votes "$since"; restart "$WINNER"; story "$new elected"
  if [ "$(has_acked "$new")" = 0 ]; then note "STEP5 new leader $new ($(pos "$new")) lacks the acknowledged commit"; LOST_AT=STEP5; return; fi
  log "STEP5 new leader $new ($(pos "$new")) has the acknowledged commit"
  wait_for 60 running "$WINNER"; sleep 12
  crash_leaders STEP6 "${CRASHES:-0}"
}
