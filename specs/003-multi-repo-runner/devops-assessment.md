# Devops assessment: feature 003

Scope: the infrastructure risk of running the 003 runner on the shared e2-micro. The first section summarises what the reviews of commit 4050c70 found. The second maps each finding to the redesign. No separate reviewer wrote this file; the planner wrote it from the coordinator's summary of the reviews and the code. Figures are estimates until Q5.

## Findings against commit 4050c70

| ID | Finding | Severity |
|----|---------|----------|
| B1 | Rollback to 002 broke: the plan deleted the 002 state files and the 002 script needs them; the rollback order (Bitwarden value, digest) was not written down | Blocker |
| B2 | Several listeners at once: each waiting Worker holds about 100 MiB, so three repositories could not fit in 512 MiB | Blocker |
| M1 | Health check used a fixed sleep; a slow start looked like a failure | Major |
| M2 | Per-listener roots, hard-linked `bin` slots and a size ceiling to maintain | Major |
| M3 | A permanently failing registration for one repository would restart the container in a loop | Major |
| M4 | The 20-minute job budget could be exceeded by registration, health and `online` polling added together | Major |
| M5 | The VM also runs feiyi (top priority) and tailscale; the runner was sized as if alone | Major |
| M6 | Tailscale addresses were reachable from the runner container | Major |
| minor | The plan assumed 1 GiB of swap; the script creates a 512 MiB file | Minor |
| minor | `repos` output order did not equal the order the listeners would run | Minor |

## How the plan answers each finding

| Finding | Answer | Where |
|---------|--------|-------|
| B1 rollback | The 002 files `/state/.runner*` are never deleted. Rollback order is written: restore the single-value `GH_RUNNER_REPO`, then pin `sha256:bd41e87bc94edb93991d1bdf612530c629fbf393d0ce7696272d465f9604dd27`. A `rollback-002` test replays a frozen copy of the 002 script against the 003 state. | spec FR-322; plan "Rollout and rollback"; T315, T316; AC-322 |
| B2 memory | One listener at a time, so one Worker. Idle is about 70 MiB, a job about 170 MiB plus tools. | plan R-D |
| M1 health | `docker top` polled every 5 s for up to 120 s; returns on the first Listener; no fixed sleep. RestartCount, OOMKilled, cgroup `oom_kill` and memory (current and peak) are printed. | FR-317; AC-317 |
| M2 slots | Gone: one install root. | plan "Alternatives rejected" |
| M3 crash loop | A listener that exits before 60 s without a Worker is a fast failure: the supervisor logs the position and exit code, skips that repository with a backoff from 60 s to 30 minutes, and serves the other. If all are failing it waits. A long run or a Worker followed by an exit still restarts the container (002 behaviour). A daily online-only run turns a dead repository into a red scheduled run. | FR-308, FR-319; AC-307, AC-319 |
| M4 time | The helper keeps a `SECONDS` deadline; `online` gets the remaining budget (`min(N x 120 + 60, max(60, 1140 - SECONDS))`); `runner.sh` skips image prune, journal vacuum, state cleanup, `df` and the memory report after about 700 s. The 840 s and 900 s command timeouts do not change. Worst case in order: checkout and token about 30 s, `setup.sh` usually about 20 s (cap 840), `runner.sh` usually 60 to 180 s (cap 900), `online` up to 300 s. The caps can still sum past 20 minutes in a pathological run; the job timeout then ends it and the previous container is restored by the trap. | FR-318; AC-318 |
| M5 host priority | `--memory 384m --memory-swap 384m` (interim, final cap is `memory.peak` times 1.2 rounded up to 64 MiB), `--oom-score-adj 1000` (first to be killed), `--cpu-shares 128` with `--cpus 1` (lowest weight under contention), `/tmp` 32m, `_diag` 16m, listener heap limit 96 MiB in the listener's own `runtimeconfig.json`. No `--blkio-weight`: it does nothing or fails without BFQ. A test pins the flags. Q5 runs a host memory-pressure test and confirms the runner container dies first. | FR-315, FR-324; AC-315, AC-324 |
| M6 tailscale | `-i docker0 -d 100.64.0.0/10 -j REJECT` in `GHR_FW`, in both `boot.sh` and `runner.sh`; the IPv6 counterpart `fd7a:115c:a1e0::/48` in a `GHR_FW6` chain when ip6tables has a `DOCKER-USER` chain, otherwise the isolation check that the container has no global IPv6 address is the control. `BOOT_REV` 5 and `BOOT_REV_EXPECTED` 5; the isolation check tries the tailscale resolver address; a test pins both rule lists equal and in order. The owner re-pastes `boot.sh`. | FR-316; AC-316; T323 |
| swap | The swap file is 512 MiB (`fallocate -l 512M`), a host safety net; the container has no swap. Docs and plan say 512 MiB. | plan Technical Context |
| order | `repos` sorts by slug (not by repository text, which orders `a/b` and `a-b/c` differently); position equals rotation order everywhere. | FR-303; AC-303 |

## New infrastructure facts introduced by the redesign

- **CPU cost of rotation.** About 3.5 CPU-seconds per 130 s with two repositories, about 11 percent of the 0.25 vCPU sustained allowance, plus about 1 percent for polling (estimates, plan R-C). Nothing rotates with one repository. Q5 measures `cpu.stat`. The window is one constant.
- **Pickup latency.** At most about `N x 120 + 20` s, 4.5 minutes for two repositories. A queued job waits in GitHub's queue (24 hours) while its runner is offline. Q3 confirms GitHub queues rather than fails.
- **Container logs.** Each visit prints the listener's trace; the `local` log driver keeps 30 MB, about 4 days at 330 visits a day. `_diag` is emptied per visit so its 16 MiB tmpfs never fills.
- **Boot.** `boot.sh` stays a thin starter. The container carries its slugs as arguments and label, so a reboot restores the same set and a random first repository.
- **Restart behaviour.** Docker's restart backoff applies only to container exits, which are now rare (long-run crash, reap failure, OOM kill).
- **Monitoring.** Weekly full run, daily online-only run, and the printed RestartCount, OOMKilled, `oom_kill` and memory on every run. No new alerting service.
- **Daily run cost.** One GitHub-hosted runner minute, no SSH, no VM wake-up.

## Residual risks

- The memory and CPU numbers are estimates until Q5.
- The idle window and the 384 MiB cap are first guesses.
- A job running during a deploy still makes `runner.sh` exit 75 (002 R14).
- The stop race (plan R-B) costs an occasional re-run.
