# Observation benchmark · 30 December 2026

## Reproduce

Run only on a disposable Docker host with `alpine:latest` cached. The harness creates UUID named Compose projects, five Alpine `sleep` services each, and removes only those projects and volumes in `finally`. It requires the exact source trees for `394d3fb` and `e710a5d` and the matching `mix.lock` (the two locks are identical). For example, from this repository:

```sh
mkdir -p /tmp/node-observe-base /tmp/node-observe-target
git archive 394d3fb | tar -x -C /tmp/node-observe-base
git archive e710a5d | tar -x -C /tmp/node-observe-target
ln -s "$PWD/deps" /tmp/node-observe-base/deps
ln -s "$PWD/deps" /tmp/node-observe-target/deps
(cd /tmp/node-observe-base && mix compile)
(cd /tmp/node-observe-target && mix compile)
python3 scripts/bench-managed-observation.py --projects 4 \
  --baseline /tmp/node-observe-base --target /tmp/node-observe-target
python3 scripts/bench-managed-observation.py --projects 10 \
  --baseline /tmp/node-observe-base --target /tmp/node-observe-target
```

`scripts/bench-observation.exs` makes the private baseline heartbeat collector public **in memory only** and counts its Shell calls. It sets both Bastion URL and registration token to `nil`; the baseline prints a local registration-pending warning, with no Bastion endpoint configured. The target uses its public offline collector. All 20 or 50 container states must be `running` before either measurement. Each version receives the same project files and live containers. The harness compares five cycles, then invalidates one project config and confirms neighbor isolation, restores it, restarts the local Docker event stream, and confirms recovery. The synthetic projects do not run Delivest applications.

Service CPU is `/proc/PID/stat` fields 14–17 (own utime/stime plus reaped children) summed over BEAM and its live descendants. The live child is `erl_child_setup`; its cutime/cstime increased after a Docker CLI. This includes synchronous CLI CPU. Dockerd and the 20/50 container PIDs are measured separately with their own utime/stime. A tick is 10 ms here (`CLK_TCK=100`). The readings cover each collect call, not service launch or Compose setup. Dockerd readings can include concurrent unrelated host work. The exact call count records the collector's Shell commands, not the long lived Docker event process.

## Real Docker results

Host: 16 logical CPUs, Docker 29.10.2. Values below are warm cycles 2–5; initial target cycle compiles configuration and checks versions. These are short local samples, not a 24 hour comparison.

| Projects × services | Version | Service CPU ticks / cycle | dockerd ticks / cycle | Wall time / cycle | Collector calls / cycle | States |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| 4 × 5 | 394d3fb | 180–195 | 20–22 | 1501–1689 ms | 37 | 4 running |
| 4 × 5 | e710a5d | 9–10 | 10–14 | 113–139 ms | 4 | 4 running |
| 10 × 5 | 394d3fb | 463–494 | 57–62 | 3961–4555 ms | 91 | 10 running |
| 10 × 5 | e710a5d | 20–23 | 31–37 | 425–745 ms | 4 | 10 running |
| 10 × 5 | stage 5 worktree, 4000 ms timeout | 28–29 | 39–53 | 482–793 ms | 4 | 10 running |

The 4-project service CPU reduction exceeds 2× even when the complete service process tree is counted; dockerd CPU decreased in the same measured cycles. The baseline call count is 4 config + 5 df + 20 inspect + 8 ps = 37 for four projects and 10 + 11 + 50 + 20 = 91 for ten. The new warm call count is one each of df, docker inspect, docker ps and a failed systemctl probe on this non-systemd workstation. The new initial 4-project cycle had 11 calls. Container sleep process CPU rounded to zero ticks in every cycle. A same-size config change produced one `unknown` and three or nine `running`; after restoring the file and restarting `DockerEvents`, all returned to `running`.

## Timed failure series

Run four samples at a 30 s cadence on the current code, with an 8 s lock held on one project's `RestartGuard` during sample 2:

```sh
python3 scripts/bench-managed-observation.py --projects 4 \
  --baseline /tmp/node-observe-base --target "$PWD" --series
```

With `Heartbeat.collect` default per-task timeout reduced from 6000 to 4000 ms, completion-to-completion intervals were 32.961, 26.020 and 30.361 s. Nearest-rank p95 of these **three** intervals was 32.961 s; max was 32.961 s, so no interval exceeded 60 s. The blocked sample took 4185 ms, reported one `unknown` and three `running`, and the following sample recovered four `running`. Timestamps are captured immediately after collect, before the harness waits for its lock-holder to finish. A preceding 6000 ms exploratory run took 6114 ms for the blocked collect and would have missed the 35 s interval target; its completion timestamps mistakenly included the wait for the lock-holder, so it is excluded from p95.

A corresponding 10 × 5 series on the stage 5 worktree completed at intervals 34.033, 25.748 and 29.824 s, nearest-rank p95 34.033 s. The blocked collect took 4837 ms, reported one `unknown` and nine `running`, and the next sample recovered ten `running`. One timed sample refreshed nine Compose configs and cost 207 service ticks; the warm steady samples were cheaper. These three intervals are still too few to establish the long-window p95.

This is a short local check of the collection deadline and neighbor availability. It does not establish a production p95, real Bastion reconnect, or the absence of rare missed intervals over a day. Restarting `DockerEvents` verifies local event-stream recovery; Bastion connection recovery requires a separate integration test.

## Capacity model and remaining checks

Only 4 × 5 and 10 × 5 were run on Docker. At the end of the 10-project run the shared host had about 3.4 GiB available RAM and 8 GiB of 8 GiB swap in use, so 20 × 5 and 50 × 5 were **not** instantiated. A linear CPU planning estimate from both 10-project warm runs is approximately 40–58 service ticks and 62–106 dockerd ticks at 20, and 100–145 and 155–265 at 50. The wider range reflects changing shared-host load. It is an extrapolation, not a measured bound: daemon lock contention, memory pressure, volumes and live application traffic can make latency nonlinear. The corresponding 30 s period would spend roughly 1.3–1.9% and 3.3–4.8% of one core in the Node process respectively, before real workload and failure overhead. Do not use the model to assert the 35 s or 60 s acceptance targets.

### Deterministic failure and capacity model

`python3 scripts/model-observation-capacity.py` simulates 120 scheduled samples for each size and version. Nominal wall time follows the 4- and 10-project warm ranges: old `0.02 + 0.45 × projects` seconds; new `max(0.1, −0.18 + 0.078 × projects)` seconds. To explore nonlinear degradation, the new case additionally adds **an assumed** `0.015 × max(projects − 20, 0)²` seconds of contention. This coefficient is a stress assumption, not measured at 20 or 50. Old scheduling starts the next sample 30 s after the prior completion, and has no local sample without Bastion. New scheduling starts at the prior start plus `max(30, duration + 1)` seconds and keeps sampling offline.

Cycles 20 and 62 hold one project for 8 s; the old sequential collector waits 8 s, whereas the new collector limits that task to 4 s. Cycles 30–34 simulate a Bastion disconnect, then connection returns at 35. Cycles 60–67 multiply collection wall time by an assumed 2.5 for CPU/I/O contention from a heavy operation. No backup, update, resource consumption or actual connection is performed. Change `--heavy-factor` and `--saturation` to test other assumptions.

| Size | Version | Model p95 local interval | Max local interval | Local gaps >60 s | Max delivery gap | Missed local / delivery samples |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 4 × 5 | old / new | 34.55 / 30 s | 181.82 / 34 s | 1 / 0 | 181.82 / 180 s | 5 / 5; 0 / 5 |
| 10 × 5 | old / new | 41.30 / 30 s | 184.52 / 34 s | 1 / 0 | 184.52 / 180 s | 5 / 5; 0 / 5 |
| 20 × 5 | old / new | 52.55 / 30 s | 189.02 / 34 s | 2 / 0 | 189.02 / 180 s | 5 / 5; 0 / 5 |
| 50 × 5 | old / new | 86.30 / 44.05 s | 202.52 / 55.83 s | 10 / 0 | 202.52 / 180 s | 5 / 5; 0 / 5 |

In this stress model the new 50-project case degrades beyond the 35 s local p95 target, while the 20-project case remains below it. The five disconnected cycles still produce local samples only in the new case. Both versions miss five deliveries and show a roughly three-minute delivery gap. The model does not exercise the Bastion journal, ACK handling, real network recovery or a live heavy operation. It identifies what must be checked on a larger isolated host; it is not acceptance evidence for 20 or 50 projects.

The lock exercise is not a heavy backup/update. For the trial host, schedule one actual backup/update concurrently with 30 s collection, and record its CPU, RSS, PSI, I/O, queue wait and execution time separately from the service, dockerd and projects. Do the same during a forced Bastion disconnect/reconnect, verifying retained journal IDs, one effect and resumption. Compare matched 24 h windows and keep the old archive and state for rollback. These require an approved isolated host or a production window; no such action was performed in this benchmark.
