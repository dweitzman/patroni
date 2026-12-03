# restart-during-ttl-partition: with rewind off, a stale node is elected and never becomes writable; the
# partition version of restart-during-ttl.
# Config: 4 nodes, 2 acks, no rewind, no check_timeline; in every run: quorum mode, strict mode, no watchdog device.
# Observed behavior:
#   - STALL (unwritable leader): the elected leader acknowledges no commit for at least the 3-minute check
#   - that leader lacks a commit the client saw succeed; whether it is lost if the leader later becomes writable is
#     not shown
# Bad luck needed:
#   - two partitions in sequence (setup; the partition version of the two-step outage): two nodes lose replication,
#     the leader writes once more, then it and the last node are cut off; every node keeps running
#   - the new leader is cut off from everything
#   - a stale node reconnects within the cut-off leader's 30 s key lifetime
#   - no crashes
# What happens (the shared setup is setup_shared_partition in lib/common.sh; n2 and n4 may swap roles):
#  1. n2 and n4 lose the replication network (etcd kept); n1's next write reaches only n3, unacknowledged. n1 and n3
#     are then cut off from everything, etcd included. n3 holds timeline-1 WAL past where n2 and n4 stopped.
#  2. n2 and n4 get the replication network back. n2 wins with n4's vote on timeline 2.
#  3. The client commits a row on n2 and COMMIT returns success: n4 has flushed it. This is the acknowledged commit.
#  4. n2 is cut off from everything. Its leader key still names it until it expires (ttl 30 s).
#  5. n3's links are restored while the key still names n2. n3's divergence check cannot reach n2, so n3 stays a
#     replica on timeline 1, reporting a higher LSN than the acknowledged commit's.
#  6. n2's key expires. n3 and n4 race; n4 votes for n3 because n4's LSN is not ahead of n3's.
# Finally every link is restored, and the verdict checks the active leader for the acknowledged commit.
# Run: ./reproduce.sh restart-during-ttl-partition --sync-count 2 --attempts 6
# Expected: UNWRITABLE, ACKNOWLEDGED COMMIT ABSENT: n3 leads without the commit and acknowledges no commit for the
#   whole 3-minute check. Never counted as a loss, since the leader is not proven active. With rewind on, n4
#   usually wins and nothing stalls.
# Results (2026-12-03, four clusters running at once):
#   4 nodes, 2 acks, no rewind, no check_timeline:
#     UNWRITABLE 1 of 2 (the acknowledged commit absent from the leader's data); the other no loss
# Earlier runs, each alone (2026-11-29 to 12-03; Patroni 4.1.5 from PyPI, or this branch before the parallel run):
#   the same config (2026-11-29): UNWRITABLE 2 of 3; the third had no loss but left a corrupt quorum standby (missing
#     rows the leader has)
#   4 nodes, 2 acks, rewind and check_timeline: NO LOSS, 0 of 2
# shellcheck shell=bash disable=SC2034,SC2016   # sourced by reproduce.sh, which reads ABOUT and SETUP_FN
ABOUT="PARTITION: n2 is cut off and n3 reconnects while n2's key is alive, so n3 skips its rewind and races"
SETUP_FN=setup_shared_partition
scenario() {
  local since new; since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  isolate "$WINNER"; story "$WINNER was cut off from everything (etcd included)"
  log "STEP4 cut $WINNER off from everything; the leader key still names $(leader)"
  reconnect n3; story "n3's links were restored while $WINNER's leader key was alive"
  sleep 12   # one HA loop for n3, so its divergence check runs against the unreachable leader
  log "STEP5 restored n3's links; its check against $WINNER:"
  docker logs --since "$since" "$(ctr n3)" 2>&1 | grep -E "Exception when working with leader|running pg_rewind|primary_timeline" |
    head -3 | cut -c1-150 | sed 's/^/  /' | tee -a "$OUT/events.log"
  log "STEP5 reported positions (the acknowledged commit is at or below $ACK_LSN on timeline 2):"
  positions
  wait_for 60 no_leader || { broken "the cut-off leader's key did not expire"; return; }
  wait_for 200 has_leader || { broken "nobody took leadership"; return; }
  new=$(leader); votes "$since"; story "$new elected"
  if [ "$(has_acked "$new")" = 0 ]; then note "STEP6 new leader $new ($(pos "$new")) lacks the acknowledged commit"; LOST_AT=STEP6; return; fi
  log "STEP6 new leader $new ($(pos "$new")) has the acknowledged commit"
}
