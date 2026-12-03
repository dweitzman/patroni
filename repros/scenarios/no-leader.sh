# no-leader: with check_timeline on, no node may lead after a promoted node and its only voter crash, though the
# survivors hold every acknowledged commit.
# Config: 4 nodes, 2 acks, rewind and check_timeline; in every run: quorum mode, strict mode, no watchdog device.
# Observed behavior:
#   - STALL (no leader): no writes until the stranded node returns or an operator steps in; none appeared in the
#     2-minute watch, and nothing relaxes check_timeline on a timeout (ha.py:1313-1319)
#   - no data loss: every acknowledged commit is on the survivors. With rewind and check_timeline off a survivor is
#     elected within seconds instead; if that is a node on timeline 1 (n1 or n3), the commit is lost
# Bad luck needed:
#   - a full-cluster outage in two steps (setup): two nodes crash, the leader writes once more, then the last two
#     crash; the first two restart
#   - the new leader crashes; the only voter promotes alone
#   - that voter crashes within seconds, after recording its timeline in etcd but before any node streams it
#   - no network faults
# What happens (the shared setup is setup_shared in lib/common.sh; n2 and n4 may swap roles, and the log says which):
#  1. n2 and n4 crash. n1's next write reaches only n3, so no standby acknowledges it. n1 and n3 crash.
#  2. n2 and n4 restart. n2 wins with n4's vote and starts timeline 2 under ANY 1 (n4); /sync has quorum 0.
#  3. The client commits a row on n2 and COMMIT returns success: n4 has flushed it. n1 and n3 are still down.
#  4. n2 crashes. n4, the only voter, wins alone and promotes to timeline 3 with no follower connected. It records
#     the switch in the DCS /history, so the cluster timeline becomes 3.
#  5. n4 crashes before any other node has received timeline 3.
#  6. n2, n1 and n3 restart. Each is below the cluster timeline (n2 on 2, n1 and n3 on 1), so check_timeline refuses
#     each as a candidate: "My timeline X is behind last known cluster timeline 3". No node can take the key.
# Run: ./reproduce.sh no-leader --rewind on --check-timeline on --sync-count 2 --attempts 3
# Expected: NO LEADER for the whole watch window, until n4 returns. Nothing is at stake: n4 had no synchronous
#   standby on timeline 3 (strict mode), so it acknowledged nothing there, and electing a survivor would lose nothing.
# Results (2026-12-03, four clusters running at once):
#   4 nodes, 2 acks, rewind and check_timeline:
#     NO LEADER 3 of 3, for the whole 2-minute watch (about 130 s without a leader in all)
# Earlier runs, each alone (2026-11-29 to 12-03; Patroni 4.1.5 from PyPI, or this branch before the parallel run):
#   the same config: NO LEADER 3 of 3, twice
#   4 nodes, 2 acks, no rewind, no check_timeline: a survivor led within 2 s, 2 of 2; both times n4, which holds the
#     commit (no loss)
# shellcheck shell=bash disable=SC2034,SC2016   # sourced by reproduce.sh, which reads ABOUT and SETUP_FN
ABOUT="the leader and its only follower crash right after a promotion; with check_timeline, no survivor may lead"
WATCH=120   # how long to watch for a leader once the survivors are back
scenario() {
  local since t0 waited lead
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  crash "$WINNER"; story "$WINNER crashed"
  log "STEP4 crashed leader $WINNER (n1 and n3 are already down); waiting for $VOTER to win and record its new timeline"
  wait_for 90 is_leader "$VOTER" || { broken "$VOTER did not take the key"; return; }
  wait_for 60 on_timeline "$VOTER" 3 && wait_for 60 history_records 2 || { broken "$VOTER did not record timeline 3 in /history"; return; }
  log "STEP4 $VOTER leads on timeline 3; /history records the switch (cluster timeline 3). No follower is up."
  crash "$VOTER"; story "$VOTER promoted to timeline 3 and crashed before any follower received it"
  log "STEP5 crashed $VOTER before any other node received timeline 3"
  restart "$WINNER" n1 n3; story "$WINNER, n1 and n3 restarted"
  # The crashed node's key outlives it by up to ttl; only once it expires does the absence of a leader mean anything.
  wait_for 60 no_leader || { broken "$VOTER's key did not expire"; return; }
  log "STEP6 restarted $WINNER, n1 and n3 (below the cluster timeline); $VOTER's key has expired. Watching for a leader for $WATCH s:"
  t0=$(date +%s); wait_for "$WATCH" has_leader; lead=$(leader); waited=$(( $(date +%s) - t0 ))
  refusals "$since" "$WINNER" n1 n3
  if [ -n "$lead" ]; then log "STEP6 a leader appeared after $waited s: $lead ($(pos "$lead"))"; return; fi
  STALLED="NO LEADER: the cluster had no leader for $waited s; every candidate was refused by check_timeline (cluster timeline 3, candidates on 2 and 1); no acknowledged commit was at stake ($VOTER acknowledged nothing on timeline 3)."
  note "STEP6 $STALLED"
}
