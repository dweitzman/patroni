# Lost commits, stalls, split brain and corruption in scenarios with Patroni

A Docker kit that reproduces lost commits, stalls, split brain and corruption in scenarios with Patroni 4.1.5 (the
latest release as of 2026-12; PostgreSQL 16.6, etcd 3.5.16) under synchronous quorum replication. Patroni is
unmodified; the kit only arranges bad luck (crashes, restarts, network cuts, a slow link, a hung process) and lets
Patroni and Postgres do every election, rewind and promotion themselves. The image builds Patroni from this checkout:
v4.1.5 on this branch; a mitigation branch adds its change and reruns the scenario it addresses.

## Scenarios

Every run uses `synchronous_mode: quorum`, `synchronous_mode_strict: true` and data checksums, in containers with
no watchdog device. What varies is named in full wherever a result is given: the number of nodes, the standby acks
each commit waits for (`synchronous_node_count`, in quorum mode), and whether `use_pg_rewind` and `check_timeline`
are on. No run includes a working watchdog, WAL archiving or `failsafe_mode`.

Each scenario file starts with the same fields, in order: its config, the observed behavior, the bad luck needed,
what happens step by step, possible mitigations (where we have suggestions; none is prototyped), the command to run,
what to expect, and its results under every config tried.

**With `use_pg_rewind` and `check_timeline` on:**

| Observed behavior | Scenario | Config | Bad luck needed | Rate |
|---|---|---|---|---|
| **Silent data loss** (in runs alone, sometimes a wedged cluster whose leader lacks the commit instead) | [switchover-partition](scenarios/switchover-partition.sh) | 3 nodes, 1 ack, rewind and check_timeline, etcd delay 2500 ms | an operator switchover, the new leader's etcd link turning slow, then a partition within seconds; no crashes | 3 of 3; with 4 nodes, 2 acks: 3 of 3 |
| **Split brain** for 0.5 to 2.6 s in the latest run, then **silent data loss** of the old primary's commits (7 to 17 rows per run there; up to 18 earlier) | [hung-patroni-slow-link](scenarios/hung-patroni-slow-link.sh) | 4 nodes, 1 ack, rewind and check_timeline, etcd delay 400 ms, continuous writes | a hung Patroni that no watchdog resets, one standby's etcd link slow (400 ms each way); no timed cut, no write lull | 3 of 3 |
| **Data files corrupt** on every standby, whose acknowledgements still count, and **silent data loss**: a mechanism demonstration | [timeline-collision-aligned](scenarios/timeline-collision-aligned.sh) | 3 nodes, 1 ack, rewind and check_timeline, etcd delay 2500 ms | switchover-partition's wedged case, the old leader's clients writing on, and WAL record boundaries that the script lines up on purpose (without that, a wedge) | 3 of 3 |
| **Stall**: no leader until one crashed node returns, though the survivors hold every acknowledged commit | [no-leader](scenarios/no-leader.sh) | 4 nodes, 2 acks, rewind and check_timeline | a full-cluster outage in two steps, then two leader crashes seconds apart | 3 of 3 |
| **Stall**: one isolated node stops writes for the whole cluster | [no-leader-partition](scenarios/no-leader-partition.sh) | 4 nodes, 2 acks, rewind and check_timeline | the partition version of the row above; lasts as long as that node's isolation | 3 of 3 |

**Without `check_timeline`:**

| Observed behavior | Scenario | Config | Bad luck needed | Rate |
|---|---|---|---|---|
| **Silent data loss** | [restart-diverged](scenarios/restart-diverged.sh) | 4 nodes, 2 acks, no rewind, no check_timeline | a full-cluster outage in two steps, restarts, then up to four leader crashes | 1 of 2 |
| **Silent data loss**; in an earlier run, also **undetected corruption** (a corrupt standby stayed a quorum standby in 2 of 3 losses) | [restart-during-ttl](scenarios/restart-during-ttl.sh) | 4 nodes, 2 acks, rewind, no check_timeline (as in Patroni's example `postgres0.yml`) | a full-cluster outage in two steps, then a leader crash with restarts inside its key's 30 s lifetime | 1 of 4 |
| **Stall**: the elected leader acknowledges no commit, and lacks the acknowledged commit | [restart-during-ttl-partition](scenarios/restart-during-ttl-partition.sh) | 4 nodes, 2 acks, no rewind, no check_timeline | the partition version of the row above | 1 of 2 |

None of these was reproduced with 4 nodes, 2 acks, rewind and check_timeline (0 of 2, 0 of 3 and 0 of 2 attempts, in an
earlier run with Patroni 4.1.5 from PyPI).

**Rates.** Each rate is the number of attempts that ended in the named verdict, from one batch per scenario; each
scenario's full results are in its file. All rates are from runs of this branch's kit on 2026-12-03, with four
clusters running at once (`--instance`), except timeline-collision-aligned, which ran alone. Run alone,
switchover-partition wedged on a timeline-id collision in 5 of 12 attempts instead of losing the commit; in parallel
it lost it in all 6, so CPU contention may shift that race. The samples are small. A rate says how reliably the kit
hits a narrow window once it arranges the schedule, not how often that schedule occurs in production.

**Two-step outage.** Five scenarios start from a full-cluster outage in two steps (two nodes fail, the leader writes
once more, then the last two fail and only the first two come back), or its partition version.

The documented behavior these scenarios check against (`docs/replication_modes.rst`, v4.1.5):
- "Patroni will not promote a standby unless it is certain that the standby contains all transactions that may have
  returned a successful commit status to client" (line 44);
- in quorum mode, "at all times any subset of voters that can achieve quorum includes at least one node with the
  latest successful commit" (line 135).

## Notation

- **Nodes** are `n1` to `n4`; `n1` leads at the start. Most scenarios share a setup in which `n2` and `n4` come back
  first and one of them wins: each scenario's steps assume `n2`, and the run's log names the real winner.
- **The acknowledged commit** is the row the client commits and sees succeed (row `acked`); every scenario checks
  whether it survives. An **unacknowledged write** (rows `unacked…`) reaches one standby only, so it never returns
  success. A **marker commit** (rows `marker-…`) is a fresh commit on the final leader that proves it is active.
- **The leader key** is the etcd key whose holder may run Postgres as primary. It expires `ttl` seconds (30) after
  its holder last renewed it.
- **`/sync`** is the etcd key recording, in quorum mode, the leader and its synchronous standbys; its **quorum**
  field is how many votes a candidate needs. A **voter** is a node listed there.
- **`ANY k (a,b)`** is a `synchronous_standby_names` value: a COMMIT returns once `k` of the listed standbys have
  flushed it.
- **`/history`** is the etcd key recording each timeline switch; the **cluster timeline** is the newest one there.
  `check_timeline` refuses any candidate on an older timeline.
- **Bad luck** is everything the kit arranges: each scenario lists what has to coincide.

## How these arise

Code references are to Patroni [v4.1.5](https://github.com/patroni/patroni/tree/v4.1.5/patroni).

- **In a new primary's first moments, `/sync` still names the old leader** (switchover-partition). In quorum mode the
  new primary first writes `/sync` in its first HA cycle after promotion
  ([`ha.py:985-995`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/ha.py#L985-L995)), and the leader named in
  `/sync` counts as healthy with zero votes when no node it can reach is ahead
  ([`ha.py:1385-1386`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/ha.py#L1385-L1386)). That rule is
  intentional, for a former leader recovering alone (see the comment at `ha.py:1383`); after a switchover, `/sync`
  can still name the *old* leader in that interval.
- **A vote is only a read** (hung-patroni-slow-link). A standby counted for the new leader can still acknowledge the
  old one, which keeps serving until its own Patroni next runs
  ([`ha.py:1851-1857`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/ha.py#L1851-L1857),
  [`1867`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/ha.py#L1867)). The documented protection
  against a hung leader is the watchdog, which this kit cannot test. The default `watchdog.mode: automatic` runs
  without one when the host has no watchdog device, as in every container.
- **With `check_timeline`, every survivor can be refused** (no-leader, no-leader-partition). A new leader records its
  timeline in `/history` before any follower streams it; if it then dies or is isolated, every survivor is below the
  cluster timeline and refused
  ([`ha.py:1313-1319`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/ha.py#L1313-L1319),
  [`1414-1416`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/ha.py#L1414-L1416)), though under strict mode
  it acknowledged nothing there. The check does not relax on a timeout.
- **A vote compares raw LSNs, not timelines** (restart-diverged, restart-during-ttl, restart-during-ttl-partition). A
  voter supports any candidate whose position is not below its own
  ([`ha.py:1348-1380`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/ha.py#L1348-L1380)), so a node left on
  an old timeline at a higher LSN collects votes from nodes holding the latest commit on a newer one.
  With `check_timeline: true`, such a candidate is refused.
- **With rewind off, a diverged replica is not flagged** (restart-diverged). It is pointed at the new leader and
  shows as a running replica
  ([`postgresql/rewind.py:55, 75`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/postgresql/rewind.py#L50-L78);
  [`ha.py:683-701`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/ha.py#L683-L701)).
- **With rewind on, the divergence check is skipped while a dead leader's key is alive** (restart-during-ttl). The
  check needs the leader to answer; when it does not, the node starts as a replica unchecked
  ([`postgresql/rewind.py:248-249, 271-272`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/postgresql/rewind.py#L248-L272);
  [`ha.py:683-701`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/ha.py#L683-L701)).
- **Timeline ids can be reused** (restart-during-ttl, switchover-partition's wedged case, timeline-collision-aligned).
  A node that never saw a newer timeline promotes to the same id. For a standby holding the other branch under that
  id, the rewind check compares timeline ids
  ([`postgresql/rewind.py:261-262`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/postgresql/rewind.py#L261-L262)),
  so no rewind runs and the standby follows a different history under the same id. pg_rewind also treats equal ids
  as one timeline ("source and target cluster are on the same timeline"). Usually Postgres stops the stream at the
  seam and the cluster wedges; when the WAL record boundaries line up, the standby replays the other history onto its
  own pages, and its data files end up corrupted while it stays a quorum standby.

switchover-partition and timeline-collision-aligned list possible mitigations (not prototyped) in their headers.

## What counts

- **Lost commit (`DATA LOST`):** the acknowledged commit returned success, and after the cluster heals it is absent
  from the active leader. "Active" is proven: a marker commit there returns success, acknowledged by a standby, the
  acknowledged commit is looked up on that same connection, and the node still holds the leader key afterwards.
- **Split brain (`SPLIT BRAIN`):** the old primary acknowledges commits after the new one promoted.
- **Stall:** either no node can take the leader key (`NO LEADER`), or the leader acknowledges no commit for 3
  minutes (`UNWRITABLE`). Neither is ever counted as a loss.
- **Corrupt standby (`REPLICA INCONSISTENT`, reported with the verdict):** a standby streaming from the active leader
  fails a read or amcheck, or returns different rows once it has replayed past the leader's position.
- **Not counted at all:** `SCHEDULE BROKE` (a step of the schedule did not happen, for example a key that did not
  expire or a node that did not start) and `CHECK FAILED` (the final check could not be made, for example no node
  held the leader key). Such attempts appear in the tally but in no rate.

Also not counted: reading unacknowledged data from a stale primary (including a backend cancelled while waiting for
its standby, `docs/replication_modes.rst:63`); a COMMIT that errored or never returned; rows missing only from
replicas; loss under asynchronous fallback, which strict mode rules out.

## What the kit does

| Lever | Everyday event it stands for |
|---|---|
| `docker kill` | a process crash; gentler than a power loss, since the host's page cache survives |
| `docker start` | the server comes back, or a restart after maintenance |
| `docker network disconnect`, later reconnected | a switch, cable or firewall failure isolating a server that keeps running |
| `tc netem delay` on one node's link to etcd (switchover-partition, hung-patroni-slow-link, timeline-collision-aligned) | an etcd link turning slow, or slow throughout |
| `kill -STOP` of Patroni's HA process, Postgres left running (hung-patroni-slow-link) | a hung Patroni with no working watchdog |
| `pg_cancel_backend` of a commit waiting for its standby (timeline-collision-aligned) | a client giving up on a hung commit |
| `pg_logical_emit_message`, non-transactional, of chosen sizes (timeline-collision-aligned) | none: it lines up WAL record boundaries on purpose, as a mechanism demonstration |
| acting once a state is observed (for example "n3 is running") | events happening in that order |

It never edits data files, WAL files, etcd keys or Patroni state, never runs pg_rewind, and uses no clock changes;
it writes WAL only through ordinary SQL.

## Run it

Prerequisites: bash, and Docker with Compose v2. On a Linux host, `--dcs-delay` also needs the `sch_netem` kernel
module (Docker Desktop's VM has it). The kit creates two Docker networks with fixed subnets, 172.28.0.0/24 and
172.29.0.0/24 (172.28.K.0/24 and 172.29.K.0/24 with `--instance K`); if either clashes with an existing network or
VPN route, `docker compose up` fails.

From this directory:

    ./reproduce.sh restart-diverged --sync-count 2 --attempts 3
    ./reproduce.sh --help

Each scenario file's `Run:` line gives its command. Keep the host awake for the whole run (on macOS, prefix the
command with `caffeinate -ims` and keep the lid open): a sleep freezes every container mid-schedule. An attempt takes
3 to 6 minutes and ends with a verdict, for example:

    Attempt 1 of 1: DATA LOST
      The acknowledged commit returned success at 16:04:09 on n4 (acknowledged by n2 under ANY 1 (n2)). Then: n1
      and n3 restarted while n4 led; leader n4 crashed, n1 elected. Now n1 is the active leader: a marker commit
      (marker-...-1) returned success under ANY 1 (n3) (standbys at or past it: n3), and on that same connection
      the acknowledged commit is missing.

Verdicts: `DATA LOST`, `SPLIT BRAIN`, `NO LOSS`, `NO LEADER`, `UNWRITABLE` (with whether the acknowledged commit is
in the leader's data), and the uncounted `SCHEDULE BROKE`, `CHECK FAILED` and `SETUP FAILED`. Every client
statement is bounded, so a stuck cluster cannot hang a run.

`--workload continuous` also runs a client that commits numbered rows to whichever node is primary throughout the
attempt, logging each COMMIT as acknowledged, failed or unknown (connection lost; never counted). Every acknowledged
row must be on the final leader.

**Several clusters at once.** `--instance K` (0 to 9; default 0) runs a separate cluster: Compose project
`patroni-repro-K`, containers `prK-n1` to `prK-n4`, `prK-etcd` and `prK-client`, networks `patroni-repro-K-net` and
`patroni-repro-K-dcs`. Instance 0 uses the original names, subnets and IPs. For example, in a second terminal:

    ./reproduce.sh no-leader --sync-count 2 --rewind on --check-timeline on --instance 1

A run refuses to start if its instance's containers or networks already exist. Every scenario is a timing race, so
parallel runs compete for CPU and can shift rates: published rates should come from runs made alone, or say they
were not. Batch directories of instance K end in `-instance-K`; `run.txt` and the tally record the instance; the
config name does not change. The image is tagged `patroni-repro:src-<checksum>` from its build inputs (Patroni's source
and `docker/`), so instances of one checkout share it and another checkout or branch never reuses it.

**Output.** Each batch writes `out/<time>-<scenario>-<config>/`, never overwritten: `summary.txt`, and per attempt
`run.txt` (command, configuration, versions, harness checksum), `verdict.txt`, `events.log` (the step-by-step log),
`evidence.txt`, `final-primary-check.txt`, `patroni.yml` and each node's Patroni log. `results/tally.txt` gets one
line per attempt, with the harness checksum; `./reproduce.sh --results` prints it as a table. Both are gitignored.
Election and refusal lines are taken from `docker logs --since` a host timestamp, so a large clock skew between the
host and Docker's VM would leave them empty (evidence only; verdicts do not depend on them).

**Tested on** Docker Desktop on macOS (Apple silicon), 2026-11 to 12. Several scenarios are races, so rates may differ on
other machines.

## Configuration

| Setting | Value | Patroni default |
|---|---|---|
| `synchronous_mode` | quorum | off |
| `synchronous_mode_strict` | true | false |
| `synchronous_node_count` | `--sync-count N`, default 1: the standby acks each commit waits for | 1 |
| `use_pg_rewind` | `--rewind on\|off`, default off | false |
| `check_timeline` | `--check-timeline on\|off`, default off | false |
| data checksums | on | off |
| `ttl`, `loop_wait`, `retry_timeout` | 30, 10, 10; `--fast-lease`: 20, 2, 5 (Patroni's shortest lease) | 30, 10, 10 |
| `maximum_lag_on_failover` | 1 MB | 1 MB |
| `watchdog.mode` | automatic (`--watchdog MODE`); Docker gives containers no watchdog device | automatic |

A run's config is named by what varies, in words, for example `3 nodes, 1 ack, rewind and check_timeline, etcd
delay 2500 ms`; output directories and the tally use the same words joined by `_` and `-`. There are no presets.

**`--sync-count 2`** means `ANY 2` standbys. Patroni reduces it when fewer standbys are eligible
(`docs/replication_modes.rst:69`), and strict mode stops the reduction at one
([`global_config.py:153-155`](https://github.com/patroni/patroni/blob/v4.1.5/patroni/global_config.py#L153-L155)),
so every acknowledged commit is on at least two nodes, as documented. The losses above all keep that overlap: a
voter holds the commit. They come from what a vote checks, not from the reduction.
