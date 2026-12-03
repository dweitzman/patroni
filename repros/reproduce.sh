#!/usr/bin/env bash
# Entry point: ./reproduce.sh SCENARIO [options]. See README.md.
set -u
ARGS_LINE="./reproduce.sh $*"
cd "$(dirname "$0")" || exit 2

usage() {
  cat <<'EOF'
Usage: ./reproduce.sh SCENARIO [options]

Runs a fault schedule on a four-node Patroni cluster (n1 to n4) in Docker, then checks whether a commit the
client saw succeed is missing from the active leader. The script only crashes, restarts, partitions or pauses containers, runs
ordinary SQL, and reads state; Patroni and Postgres do every election, rewind and promotion themselves.

Scenarios (each file in scenarios/ tells its story at the top):
EOF
  for f in scenarios/*.sh; do printf '  %-29s %s\n' "$(basename "$f" .sh)" "$(sed -n 's/^ABOUT="\(.*\)"$/\1/p' "$f")"; done
  cat <<'EOF'

Options. Defaults are Patroni's, except synchronous_mode: quorum and synchronous_mode_strict, which are always on:
  --rewind on|off          use_pg_rewind (default off)
  --check-timeline on|off  check_timeline (default off)
  --sync-count N           synchronous_node_count: standby acks per commit, in quorum mode (default 1)
  --nodes 3|4              cluster size (default 4; 3 only for switchover-partition, timeline-collision-aligned)
  --fast-lease             ttl 20, loop_wait 2, retry_timeout 5 (default 30, 10, 10)
  --watchdog MODE          watchdog.mode: automatic (default; Docker has no watchdog device), off, required
  --dcs-delay MS           slow an etcd link by MS ms: the new leader's packets (switchover-partition,
                           timeline-collision-aligned), or n4's link both ways (hung-patroni-slow-link)
  --crashes N              leader crashes after the acknowledged commit (restart-diverged default 4,
                           restart-during-ttl default 0)
  --workload continuous    also commit numbered rows throughout; every acknowledged one must survive
  --attempts N             run N attempts (default 1)
  --keep                   leave the containers running afterwards
  --clean                  remove instance K's containers and networks (with --instance K; default 0), then exit
  --instance K             run cluster K (0 to 9, default 0) with its own containers, networks and subnets, so
                           several can run at once; they compete for CPU, which can shift a race's rate
  --results                print the results table from results/tally.txt

Prerequisites: bash, Docker with Compose v2. An attempt takes 3 to 6 minutes.
EOF
}

# Markdown table of every attempt recorded in results/tally.txt, one row per scenario and configuration.
results() {
  [ -f results/tally.txt ] || { echo "No attempts recorded yet (results/tally.txt)."; return; }
  echo "| Scenario | Config | Counted | Lost | Split brain | No leader | Unwritable | Not lost | Not counted | Last run | Harness |"
  echo "|---|---|---|---|---|---|---|---|---|---|---|"
  awk '{ c = substr($2, 1, length($2) - 1); gsub(/_/, ", ", c); gsub(/-/, " ", c); k = $1 " | " c; n[k]++; r[k, $3]++; d[k] = $5; h[k] = substr($6, 9) }
    END { for (k in n) { nc = r[k, "SETUP-FAILED"] + r[k, "CHECK-FAILED"]
            printf "| %s | %d | %d | %d | %d | %d | %d | %d | %s | %s |\n", k, n[k] - nc, r[k, "DATA-LOST"],
              r[k, "SPLIT-BRAIN"], r[k, "NO-LEADER"], r[k, "UNWRITABLE-ACKED-ABSENT"] + r[k, "UNWRITABLE-ACKED-PRESENT"],
              r[k, "NO-LOSS"], nc, d[k], h[k] } }' results/tally.txt | sort
}

SCEN=""; ATTEMPTS=1; KEEP=0; CLEAN=0; WORKLOAD=none
USE_PG_REWIND=false; CHECK_TIMELINE=false; SYNC_COUNT=1; TTL=30; LOOP_WAIT=10; RETRY_TIMEOUT=10
WATCHDOG_MODE=automatic; DCS_DELAY_MS=0; NODE_COUNT=4; INSTANCE=0
onoff() { case $1 in on) echo true;; off) echo false;; *) usage >&2; exit 2;; esac; }
# An option's value: present, and not another option.
value() { case "${2:-}" in ""|-*) echo "$1 needs a value" >&2; exit 2;; *) echo "$2";; esac; }
while [ $# -gt 0 ]; do
  case $1 in
    --rewind) USE_PG_REWIND=$(onoff "${2:-}") || exit 2; shift;;
    --check-timeline) CHECK_TIMELINE=$(onoff "${2:-}") || exit 2; shift;;
    --sync-count) SYNC_COUNT=$(value "$1" "${2:-}") || exit 2; shift;;
    --nodes) NODE_COUNT=$(value "$1" "${2:-}") || exit 2; shift;;
    --fast-lease) TTL=20; LOOP_WAIT=2; RETRY_TIMEOUT=5;;
    --watchdog) WATCHDOG_MODE=$(value "$1" "${2:-}") || exit 2; shift;;
    --dcs-delay) DCS_DELAY_MS=$(value "$1" "${2:-}") || exit 2; shift;;
    --crashes) CRASHES=$(value "$1" "${2:-}") || exit 2; export CRASHES; shift;;
    --workload) WORKLOAD=$(value "$1" "${2:-}") || exit 2; shift;;
    --attempts) ATTEMPTS=$(value "$1" "${2:-}") || exit 2; shift;;
    --keep) KEEP=1;;
    --clean) CLEAN=1;;
    --instance) INSTANCE=$(value "$1" "${2:-}") || exit 2; shift;;
    --results) results; exit 0;;
    -h|--help) usage; exit 0;;
    -*) usage >&2; exit 2;;
    *) SCEN=$1;;
  esac; shift
done
[ $CLEAN = 1 ] || { [ -n "$SCEN" ] && [ -f "scenarios/$SCEN.sh" ]; } || { usage >&2; exit 2; }
command -v docker >/dev/null || { echo "Docker is required"; exit 2; }
case "$DCS_DELAY_MS:$SCEN" in 0:*|*:switchover-partition|*:hung-patroni-slow-link|*:timeline-collision-aligned) ;;
  *) echo "note: --dcs-delay applies only to switchover-partition, hung-patroni-slow-link and timeline-collision-aligned" >&2;; esac
case "$NODE_COUNT:$SCEN" in 4:*|3:switchover-partition|3:timeline-collision-aligned) ;;
  *) echo "--nodes must be 4, or 3 with switchover-partition or timeline-collision-aligned" >&2; exit 2;; esac
export USE_PG_REWIND CHECK_TIMELINE SYNC_COUNT TTL LOOP_WAIT RETRY_TIMEOUT WATCHDOG_MODE DCS_DELAY_MS WORKLOAD NODE_COUNT

# Instance K's names and subnets (docker-compose.yml reads these); instance 0 keeps the original ones.
case $INSTANCE in [0-9]) ;; *) echo "--instance must be 0 to 9" >&2; exit 2;; esac
if [ "$INSTANCE" = 0 ]; then PR_PROJECT=patroni-repro; PR_CTR="pr"
else PR_PROJECT=patroni-repro-$INSTANCE; PR_CTR=pr$INSTANCE; fi
PR_PG_NET=172.28.$INSTANCE    # replication and REST: n1..n4 at .11-.14, client at .20
PR_DCS_NET=172.29.$INSTANCE   # etcd links: etcd at .2, n1..n4 at .11-.14
# Image tag from the build inputs' contents: another checkout or a fix branch never reuses or overwrites it.
PR_IMAGE=${PR_IMAGE:-patroni-repro:src-$(cd .. && find patroni setup.py requirements.txt README.rst repros/docker \
  -type f ! -path '*/__pycache__/*' -print0 | LC_ALL=C sort -z | xargs -0 cksum | cksum | cut -d' ' -f1)}
export PR_PROJECT PR_CTR PR_PG_NET PR_DCS_NET PR_IMAGE
ctr() { echo "$PR_CTR-$1"; }   # container name of n1..n4, etcd or client
# Remove this instance's containers and networks: the cleanup for a run killed without its exit trap.
clean() {
  docker rm -fv "$(ctr n1)" "$(ctr n2)" "$(ctr n3)" "$(ctr n4)" "$(ctr etcd)" "$(ctr client)" >/dev/null 2>&1
  docker network rm "$PR_PROJECT-net" "$PR_PROJECT-dcs" >/dev/null 2>&1
}
[ $CLEAN = 0 ] || { clean; echo "Instance $INSTANCE removed."; exit 0; }
busy=$(docker ps -a --format '{{.Names}}' | grep -E "^$PR_CTR-(n[1-4]|etcd|client)\$"
       docker network ls --format '{{.Name}}' | grep -E "^$PR_PROJECT-(net|dcs)\$")
[ -z "$busy" ] || { echo "Instance $INSTANCE is in use or left over (--keep): $(echo "$busy" | tr '\n' ' ')" \
  "(if no run is using it: ./reproduce.sh --clean --instance $INSTANCE)" >&2; exit 2; }

# The configuration in words: what varies between runs (quorum and strict are always on), then run conditions.
LABEL="$NODE_COUNT nodes, $SYNC_COUNT ack$([ "$SYNC_COUNT" = 1 ] || echo s)"
case "$USE_PG_REWIND:$CHECK_TIMELINE" in
  true:true) LABEL+=", rewind and check_timeline";;   true:false) LABEL+=", rewind, no check_timeline";;
  false:true) LABEL+=", no rewind, check_timeline";;  false:false) LABEL+=", no rewind, no check_timeline";;
esac
[ "$WATCHDOG_MODE" = automatic ] || LABEL+=", watchdog $WATCHDOG_MODE"
[ "$TTL" = 30 ] || LABEL+=", ttl $TTL"
[ "$DCS_DELAY_MS" = 0 ] || LABEL+=", etcd delay $DCS_DELAY_MS ms"
[ "$WORKLOAD" = continuous ] && LABEL+=", continuous writes"
# The same, file-safe, for directory and tally names.
CONFIG=$(echo "$LABEL" | sed 's/, /_/g; s/ /-/g; s/check_timeline/check-timeline/g')

. lib/common.sh
. "scenarios/$SCEN.sh"
trap '[ $KEEP = 1 ] || docker compose down -v >/dev/null 2>&1' EXIT
HARNESS=$(cat reproduce.sh docker-compose.yml lib/* scenarios/* docker/* | cksum | cut -d' ' -f1)
BATCH=out/$(date +%Y%m%d-%H%M%S)-$SCEN-$CONFIG$([ "$INSTANCE" = 0 ] || echo "-instance-$INSTANCE"); mkdir -p "$BATCH" results
LOST=0; SPLITS=0; DONE=0; NOLEAD=0

# What ran, with which configuration and versions.
header() {
  { echo "scenario:        $SCEN - $ABOUT"
    echo "command:         $ARGS_LINE"
    echo "attempt:         $1 of $ATTEMPTS (batch $BATCH)"
    echo "configuration:   $LABEL (full file: patroni.yml)"
    echo "instance:        $INSTANCE (containers $(ctr n1) etc., subnets $PR_PG_NET.0/24 and $PR_DCS_NET.0/24)"
    echo "harness version: $HARNESS (cksum of the harness files)"
    echo "started:         $(date '+%F %T %Z')"; } > "$OUT/run.txt"
}
versions() {
  { echo "patroni:         $(docker exec "$(ctr n1)" patroni --version 2>&1)"
    echo "postgres:        $(docker exec "$(ctr n1)" postgres --version 2>&1)"
    echo "etcd:            $(docker exec "$(ctr etcd)" etcd --version 2>&1 | head -1)"; } >> "$OUT/run.txt"
  docker exec "$(ctr n1)" cat /tmp/patroni.yml > "$OUT/patroni.yml" 2>/dev/null
}

attempt() {
  OUT=$BATCH/attempt-$1; mkdir -p "$OUT"; : > "$OUT/evidence.txt"
  OUTCOME=SETUP-FAILED; HEADLINE="SETUP FAILED"; LOST_AT=-
  STORY=""; STALLED=""; SPLIT=""; SPLIT_ACKS=0; BROKEN=""; CHECK_FAILED=""; INCONSISTENT=""
  WINNER=""; VOTER=""; WORKLOAD_LOST=0; WORKLOAD_PID=""; WORKLOAD2_PID=""
  exec 3>&1 4>&2 > >(tee "$OUT/console.log") 2>&1
  header "$1"
  log "attempt $1 of $ATTEMPTS: $SCEN ($ABOUT); $LABEL"
  if cluster_up && versions && ${SETUP_FN:-setup_shared}; then scenario; heal_and_verdict
  else VERDICT="The schedule could not be set up (a step did not happen); this attempt does not count."; fi
  { echo "Attempt $1 of $ATTEMPTS: $HEADLINE"; echo "$VERDICT" | fold -s -w 110 | sed 's/^/  /'; } > "$OUT/verdict.txt"
  { echo; cat "$OUT/verdict.txt"; echo "  Details: $OUT/"; echo; } | tee -a "$OUT/events.log"
  echo "ended:           $(date '+%F %T %Z')" >> "$OUT/run.txt"
  exec 1>&3 2>&4 3>&- 4>&-
  case $OUTCOME in
    DATA-LOST) LOST=$((LOST + 1));;
    SPLIT-BRAIN) SPLITS=$((SPLITS + 1));;
    NO-LEADER) NOLEAD=$((NOLEAD + 1));;
  esac
  case $OUTCOME in SETUP-FAILED|CHECK-FAILED) ;; *) DONE=$((DONE + 1));; esac
  echo "attempt $1: $HEADLINE -> $OUT/" >> "$BATCH/summary.txt"
  echo "$SCEN $CONFIG: $OUTCOME lost-at=$LOST_AT $(date +%F) harness=$HARNESS $OUT instance=$INSTANCE" >> results/tally.txt
}

for ((i = 1; i <= ATTEMPTS; i++)); do attempt "$i"; done
S="Summary of $DONE counted attempts ($SCEN, $LABEL): data lost in $LOST, split brain in $SPLITS, no leader in $NOLEAD."
echo "$S" | tee -a "$BATCH/summary.txt"
echo "Batch: $BATCH/summary.txt   All attempts: results/tally.txt"
