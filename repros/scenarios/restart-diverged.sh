# restart-diverged: with rewind off, a stale node is elected and an acknowledged commit is lost after a two-step
# outage and restarts.
# Config: 4 nodes, 2 acks, no rewind, no check_timeline; in every run: quorum mode, strict mode, no watchdog device.
# Observed behavior:
#   - SILENT DATA LOSS: a commit the client saw succeed is gone from the active leader; the cluster keeps running
#     and nothing tells the client or the operator
#   - not a stall: the cluster stays writable throughout
# Bad luck needed:
#   - a full-cluster outage in two steps (setup): two nodes crash, the leader writes once more, then the last two
#     crash; the first two restart
#   - the other two restart while the new leader leads (ordinary restarts)
#   - one to four later leader crashes; each election is a race the stale node can win
#   - no network faults
# What happens (the shared setup is setup_shared in lib/common.sh; n2 and n4 may swap roles, and the log says which):
#  1. n2 and n4 crash. n1's next write reaches only n3, so no standby acknowledges it. n1 and n3 crash.
#     n3 now holds timeline-1 WAL past the point where n2 and n4 stopped.
#  2. n2 and n4 restart. n2 wins with n4's vote and starts timeline 2 under ANY 1 (n4).
#  3. The client commits a row on n2 and COMMIT returns success: n4 has flushed it. This is the acknowledged commit.
#  4. n1 and n3 restart while n2 leads. With use_pg_rewind off, n3 stays on timeline 1, reporting a higher
#     LSN than the acknowledged commit's. Nothing flags it.
#  5. The leader crashes, up to --crashes times (default 4). In each election n3 races and counts the vote of any
#     voter whose LSN is not ahead of its own, whatever the voter's timeline. Once n3 (or n1) wins, the acknowledged
#     commit is lost.
# Finally every node restarts, and the verdict checks the active leader for the acknowledged commit.
# Run: ./reproduce.sh restart-diverged --sync-count 2 --attempts 3
# Expected: DATA LOST. With check_timeline on, n3 is refused and the commit survives.
# Results (2026-12-03, four clusters running at once):
#   4 nodes, 2 acks, no rewind, no check_timeline:
#     DATA LOST 1 of 2, at the second leader crash
# Earlier runs, each alone (2026-11-29 to 12-03; Patroni 4.1.5 from PyPI, or this branch before the parallel run):
#   the same config (2026-11-29): DATA LOST 3 of 3, each at the first leader crash
#   4 nodes, 2 acks, rewind and check_timeline: NO LOSS, 0 of 2
# shellcheck shell=bash disable=SC2034,SC2016   # sourced by reproduce.sh, which reads ABOUT and SETUP_FN
ABOUT="n1 and n3 restart while n2 leads; then the leader crashes (up to --crashes, default 4)"
scenario() {
  restart n1 n3; story "n1 and n3 restarted while $WINNER led"
  wait_for 90 running n1 && wait_for 90 running n3 || { broken "n1 or n3 was not running 90 s after restarting"; return; }
  sleep 25   # two HA loops, so a rewind would have run if enabled
  log "STEP4 n1 and n3 restarted while $WINNER leads. The acknowledged commit is at or below $ACK_LSN on timeline 2. Reported positions:"
  positions
  crash_leaders STEP5 "${CRASHES:-4}"
}
