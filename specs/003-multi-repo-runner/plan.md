# Implementation Plan: One runner process that rotates between private repositories

**Branch**: `003-multi-repo-runner` | **Date**: 2026-12-27 (redesign) | **Spec**: [spec.md](./spec.md)

**Background**: [specs/002-vm-gh-runner](../002-vm-gh-runner/plan.md). Read it first; this plan states what changes. The reviews of the first plan are answered in [devops-assessment.md](./devops-assessment.md) and [security-assessment.md](./security-assessment.md).

## Summary

One container, one `Runner.Listener` at a time. Each listed repository (N at most 2) keeps its own registration in `/state/<slug>/`. A bash supervisor in the entrypoint points three symlinks at the current repository's files, starts the listener, and after 120 s with no `Runner.Worker` child stops it with SIGTERM and starts the next repository's. Jobs for the offline repository wait in GitHub's queue. The 002 hooks, `reap.sh` and `clean.sh` stay almost unchanged, because only one Worker can exist. CI mints a registration token for every listed repository on each run; the VM registers only repositories whose state is missing or stale. The container is smaller (384 MiB, first to be OOM-killed, lowest CPU weight) because the VM also runs feiyi and tailscale.

## Technical Context

| Item | Value |
|------|-------|
| Languages | bash (5.x in the runner image, static 5.3 in dilu-runner), a Dockerfile, GitHub Actions YAML |
| Runner | actions/runner v2.339.1, .NET 8, pinned by checksum in the Dockerfile |
| VM | e2-micro, 1 GB RAM, 0.25 vCPU sustained, COS, a 512 MiB swap file, shared with feiyi and tailscale |
| Container | `--memory 384m --memory-swap 384m` (interim), `--cpus 1`, `--cpu-shares 128`, `--oom-score-adj 1000` |
| Tests | `tests/*.sh` in dilu-runner (builtins only); `images/gh-runner/smoke.sh` in the image workflow (Docker, coreutils) |
| Limits | 1 to 2 repositories; idle window 120 s; stop wait 30 s; fast-failure threshold 60 s; backoff 60 s to 1800 s |
| Constraint | The dev machine has 1 GB: nothing here is built or run there. Engineers use `bash -n`; CI runs the suites |

## Constitution Check

| Principle | Result |
|-----------|--------|
| I dilu-runner by default | CI scripts and `tests/` use builtins only. Image scripts run in the runner image, which has coreutils and `tar`. |
| II One CI secret | No new secret, no new job, no new environment. The daily check is a mode of `vm-setup`. |
| III Nothing private in logs | Repository names are derived secrets: masked, never printed, positions only. |
| IV Simplicity | A bash loop and three symlinks. No lock, no slots, no process manager. Complexity Tracking lists what remains. |
| V Tested changes | Every AC maps to a test (spec.md). Docker-only cases sit in `smoke.sh` with a `tests/image.sh` check that the case exists. |
| VI Public repository | Placeholders only. The tailscale CGNAT and ULA ranges are public constants, not identifiers; the engineer extends the `tests/public.sh` allow-list only if it flags them. |
| VII Lean runs | One extra API call per repository; the daily run is `online` only. |

## Complexity Tracking

| Addition | Why | Simpler option rejected |
|----------|-----|------------------------|
| Supervisor loop with backoff table | Rotation needs it; fast failures must not crash-loop the container | `exec` of one listener (002): serves one repository |
| Tar-pipe migration between two containers | Moves 0400 files owned by 10001 without `CAP_DAC_READ_SEARCH` | One container with the capability |
| `.test-mode` file gate | Hooks run with the job's environment; a job must not steer a test knob | Environment variable alone: a workflow can set it |
| `force` flag line on the stream | Without the online test CI cannot tell a stale state from a good one | Re-register every run: invalidates a running runner's credentials every run |

## Research

### R-A. How is a listener stopped, and what happens to a job in flight? (actions/runner v2.339.1)

- SIGTERM: the .NET runtime raises `AssemblyLoadContext.Unloading`; `Runner_Unloading` calls `HostContext.ShutdownRunner(UserCancelled)` and waits up to `ExitOnUnloadTimeout`, 30 s (`Runner.cs` lines 350 to 357, `Constants.cs` line 89).
- SIGINT: `_term.CancelKeyPress += CtrlCHandler` (`Runner.cs` line 77) reaches the same `ShutdownRunner` (lines 357 to 392).
- `ShutdownRunner` cancels `RunnerShutdownToken` (`HostContext.cs` lines 607 to 613). The message loop is `while (!RunnerShutdownToken.IsCancellationRequested)` and `messageQueueLoopTokenSource` is linked to that token (`Runner.cs` lines 512, 533). A pending `GetNextMessageAsync` or `GetJobMessageAsync` (the acquire call, line 733 onward) is cancelled.
- The `finally` block (`Runner.cs` lines 866 to 885) calls `jobDispatcher.ShutdownAsync()`, which cancels any dispatched job (`JobDispatcher.cs` lines 206 to 250, `cancelRunningJob: true`), and then `DeleteSessionAsync()`.
- A session conflict at start is retried for 4 minutes and then exits with code 5 (`MessageListener.cs` lines 53, 526 to 540; `Runner.cs` lines 461 to 495).

**Decision: SIGTERM, not SIGINT.** The supervisor starts the listener as a background job of a non-interactive bash. POSIX shells start such jobs with SIGINT ignored, and .NET does not re-enable a signal that arrived ignored (from the runtime's signal code; not read for this plan). SIGTERM reaches the same code through `Unloading`, and `docker stop` already relies on it in 002. The smoke case `graceful-stop` starts the real binary the way the supervisor does, sends SIGTERM and records what SIGINT does.

### R-B. The stop race

The supervisor's rule is "no Worker child for 120 s, checked twice 1 s apart, then SIGTERM". A job can be assigned in the gap. The cases, by how far the job got:

| Stage when SIGTERM lands | Result | Evidence |
|--------------------------|--------|----------|
| The broker poll has no message yet | Session deleted; the job stays queued and the next session of that runner receives it | Clean shutdown deletes the session (`Runner.cs` line 883) |
| A message reference was received and the acquire call is in flight or cancelled | The listener drops it. If the acquire never landed, GitHub still holds the job as queued. If it landed and the response was lost, GitHub holds a job assigned to a runner that never starts it and fails it as "runner lost" after its own timeout | Token cancel (`Runner.cs` line 733); the server side is **not verified** |
| The Worker was created in the last milliseconds | The job is cancelled by `ShutdownAsync` | `JobDispatcher.cs` line 218 |

The unseen part of the gap, from message receipt to Worker creation, is the acquire call plus dispatch: about 0.5 s (estimate). Over a visit of about 130 s that is about 0.4 percent of the jobs that arrive while a listener is online, and only part of those are lost (the second and third rows). **The race cannot be closed without a signal from inside the listener.** The plan narrows it (two checks) and documents it: a job that ends "runner lost" or cancelled with the shutdown message is re-run by the owner. Levers if Q3 shows it happening: read the listener's connection state from `/proc/<pid>/net/tcp`, or its stdout, as a "message in flight" signal; neither is built now (Principle IV).

### R-C. Rotation cost and the window (estimates, Q5 measures)

A listener start costs about 2 to 3 CPU-seconds on this machine (JIT and TLS set-up, estimate) and a stop about 0.5 s. The VM's sustained allowance is 0.25 vCPU, so 0.25 CPU-seconds per second. With N=2 and a 120 s window there is one rotation per about 130 s: about 3.5 CPU-seconds per 130 s, 0.027 vCPU, about 11 percent of the sustained allowance while idle, plus the idle listener's polling (about 1 percent). A 30 s window would cost about 35 percent of the allowance. A 300 s window would cost 4.5 percent and delay a pickup by up to 10 minutes. 120 s keeps pickup latency at about `2 x 120 + 20` = 260 s, 4.5 minutes, and the cost near a tenth of the allowance. The CPU weight (`--cpu-shares 128`) means feiyi wins any contention. With one repository nothing rotates and the cost is zero. The constant lives in `entrypoint.sh` and one test pins it.

### R-D. Memory (estimates, Q5 measures)

An idle `Runner.Listener` (.NET 8, workstation non-concurrent GC, diagnostics off) is about 55 to 75 MiB RSS. A `Runner.Worker` is about 80 to 120 MiB. Only one of each exists at a time, so idle is about 70 MiB and a job is about 170 MiB plus its tools: 384 MiB leaves about 200 MiB for tools. `System.GC.HeapHardLimit` of 96 MiB in `bin/Runner.Listener.runtimeconfig.json` caps listener growth only; the Worker has its own `Runner.Worker.runtimeconfig.json`, and the `DOTNET_GCHeapHardLimit` environment variable is not used because jobs inherit the environment. If smoke or Q5 shows the limit failing, drop it.

## Architecture decision

**Chosen.** One container, one listener at a time, rotated by a bash supervisor; one registration per repository in `/state/<slug>/`; the credential symlinks repointed per visit; the 002 hooks unchanged; CI mints a token per repository each run.

**Alternatives rejected.**

| Alternative | Why not |
|-------------|---------|
| One listener per repository at once (the first plan, commit 4050c70) | Per-listener roots needed hard-linked `bin` slots because the .NET apphost resolves symlinks (`corehost.cpp` v8.0.0 `realpath`); a shared lock; reap and clean changes; each waiting Worker cost about 100 MiB; three reviews found 6 blockers. Too much for a host that also runs feiyi |
| One container per repository | Fixed by the owner: doubles idle memory |
| Organisation-level runner | Offered, declined by the owner |
| Rotate with `docker stop` and `docker start` | Slower, loses tmpfs, and Docker's restart backoff interacts with it |
| A runner-per-job (ephemeral) | Needs a registration per job; the PAT may not go to the VM |
| Rotate on a timer even when a job runs | Would cancel jobs |
| SIGINT to stop | See R-A |
| Skip the idle check and rotate blindly | Cancels jobs |
| Online-based token logic (002) | With rotation the other repository is always offline, so CI would mint a token every run and the VM could not tell a stale state from a good one; the `force` flag keeps the heal |
| A separate `vm-watch` job for the daily check | A second job in the same environment holds the same secret with no gain; a mode of `vm-setup` does the same |
| Pre-flight SSH to read which states exist, then mint only needed tokens | Adds a session and a protocol; the unused tokens expire in an hour and are masked |
| Deregistration through the API | The removed repository is no longer in the list CI reads, and the PAT may not go to the VM |

## Decisions that differ from the coordinator's brief

| Brief | Plan | Why |
|-------|------|-----|
| Stop with SIGINT | SIGTERM; SIGINT result recorded by smoke | R-A: SIGINT is ignored by a background job of a non-interactive shell |
| "The job-completed hook kills the Listener and the container restarts" | 002 behaviour exactly: the hook kills the listener only when `reap.sh` fails (`kill-listener`); the listener keeps running after a normal job and the window resets | A restart per job costs about 3 CPU-seconds each on a 0.25 vCPU host and gains nothing; the random start covers restarts that do happen (failure, reboot, replace) |
| Tokens for every repository, register when state is missing | Also a `force` flag per repository (no runner entry in GitHub) | Keeps 002's self-heal after GitHub deletes an offline runner |
| IPv6 rule in `GHR_FW` | A rule in a `GHR_FW6` chain only when ip6tables has a `DOCKER-USER` chain; otherwise the existing "no global IPv6 address" isolation check is the control | `GHR_FW` is an iptables (IPv4) chain; the container has no IPv6 address |
| PAT "only select repositories" | Documented, plus an advisory (non-fatal) helper warning if `GET /user/repos` shows more than the listed repositories | A fine-grained PAT cannot be introspected reliably; unverified (U6) |
| Daily online-only CI run | A mode of the existing `vm-setup` job chosen by `github.event.schedule` | One secret, one environment, one job (Principle II) |

## Project Structure

```text
specs/003-multi-repo-runner/  spec.md plan.md tasks.md devops-assessment.md security-assessment.md

images/gh-runner/Dockerfile          changed: /run/gh symlinks, proto label, listener heap limit, tailscale none
images/gh-runner/slugs.sh            new: slug_of, slug_ok, state_ok, point_to, sourced
images/gh-runner/entrypoint.sh       changed: register, migrate, run (supervisor)
images/gh-runner/reap.sh clean.sh    changed: test-knob gate only
images/gh-runner/hooks/*, probe.sh   changed: test-knob gate only
images/gh-runner/smoke.sh            changed: new cases
images/gh-runner/.test-mode          new, empty, never copied into the image
.dockerignore (images/gh-runner/)    new: lists .test-mode
scripts/ci/gh-runner-api.sh          changed: repos, token (two lines), online (any), checks, deadline
scripts/vm/runner.sh                 changed
scripts/vm/boot.sh                   changed: rules, BOOT_REV 5
.github/workflows/ci.yml             changed: vm-setup run block, second cron, guard
tests/image.sh runner-api.sh vm-runner.sh vm-setup.sh repo.sh   changed
tests/fixtures/gh-runner/layout.args new: the container's layout flags, one per line
tests/fixtures/runner-002.sh         new: frozen copy of the 002 runner.sh (for rollback-002)
README.md, specs/002-vm-gh-runner/quickstart.md                  changed
```

## Interfaces

### Image layout

```text
/home/runner/                 root-owned, go-w (as 002); one install tree
  .runner .credentials .credentials_rsaparams   -> /run/gh/<same name>     (baked symlinks)
/run/gh                       tmpfs 1m, uid 10001, mode 0700, noexec, nosuid
  .runner ...                 symlinks to /state/<slug>/<name>, made by the supervisor
/state/<slug>/                root:root 0755; three regular files 0400 owned by 10001
/state/.runner .credentials .credentials_rsaparams       002 files, never touched by 003
/home/runner/_work            work volume (as 002); HOME=_work/_home
/home/runner/_diag            tmpfs 16m uid 10001; emptied before every listener start
/tmp                          tmpfs 32m
```

Labels: image `io.gh-runner.proto=3`; container `io.gh-runner.rev=3` and `io.gh-runner.repos=<slugs joined by one space>`.

### `slugs.sh`

```text
slug_of REPO    s=${REPO,,}; echo "${s/\//+}"
slug_ok SLUG    ^[a-z0-9][a-z0-9._-]{0,99}\+[a-z0-9][a-z0-9._-]{0,99}$
state_ok SLUG   dir /state/SLUG, not a symlink; exactly the three names, each a regular file (not a symlink),
                mode 400, owner 10001, size 1..65536; .runner gitHubUrl names the slug's repository
point_to SLUG   ln -sfn /state/SLUG/<name> /run/gh/<name> for the three names
```

### Entrypoint modes

| Mode | Input | Effect |
|------|-------|--------|
| `register` | stdin: token, `owner/name` | As 002 in `/home/runner` (config.sh). Stage the three files in `/state/.stage-<slug>` (`rm -rf --` first), check the `.runner` URL against the slug, chmod 0400, chown 10001, then `mv /state/<slug> /state/.old-<slug>` (when present), `mv` the stage to `/state/<slug>`, `rm -rf -- /state/.old-<slug>`. A crash leaves either the old or the new directory or none, never a mix |
| `migrate SLUG...` | stdin: a tar of the three legacy files; the arguments are the wanted slugs | Buffer at most 256 KiB to a staging file; list it and refuse any entry that is not exactly one of the three names as a regular file; extract with `--no-same-owner` into a fresh `/state/.stage-tmp`; read the `.runner` URL, derive the slug, require it to be one of the arguments; chmod, chown, rename to `/state/<slug>` as above, only when `/state/<slug>` does not pass `state_ok`; print `migrated` or `skipped` |
| `run SLUG...` | one or two slugs, sorted | Validate (exit 2) before the probe; probe (exit 1); supervisor below |
| `state-ok SLUG` | none | Read-only probe for `runner.sh`: exit 0 when `state_ok` passes, else 1. Runs as uid 10001 with `/state` mounted `:ro` |

Other modes exit 2. Nothing arrives in the environment; a bad value is never echoed; messages carry positions.

### Supervisor (`run`)

```text
constants: window=120 stop_wait=30 fast=60 backoff_min=60 backoff_max=1800 poll=2   (knobs only under GH_TEST=1 and .test-mode)
n=${#slugs[@]}; idx=$((RANDOM % n)); declare -A until delay
trap TERM INT: stopping=1; stop_listener; exit 143
loop:
  pick the next slug starting at idx that is not backing off; if none: wait poll, continue
  if ! state_ok slug: log "repository i of n: state unusable"; back off; continue
  point_to slug; empty /home/runner/_diag; clean.sh   # full wipe, as 002 at start
  start listener: ( cd /home/runner && exec /home/runner/bin/Runner.Listener run ) &  pid; t0=$SECONDS; idle_since=$SECONDS; saw_worker=0
  every poll seconds:
     if listener not alive: rc=wait; break_out
     if has_worker_child pid: saw_worker=1; idle_since=$SECONDS
     elif n > 1 and SECONDS - idle_since >= window and (re-check after 1 s still no Worker): stop (SIGTERM, wait stop_wait, SIGKILL); idx=next; continue loop
  on unplanned exit: if SECONDS - t0 >= fast or saw_worker: exit 1 (container restarts)
                     else back off this repository (delay doubles from 60 s to 1800 s), log position and rc, idx=next
```

`has_worker_child PID` reads `/proc/*/status` with builtins: a process whose `PPid` is PID and whose `readlink /proc/<p>/exe` is `/home/runner/bin/Runner.Worker`. A job cannot be a child of the listener, so it cannot fake one.

The supervisor is a child of `tini` (`--init`). It is an ancestor of the listener, Worker and hook, so `reap.sh` keeps it.

### CI helper `scripts/ci/gh-runner-api.sh`

| Mode | Output | Notes |
|------|--------|-------|
| `repos` | one line: the normalised list, sorted by slug | No PAT needed; exit 2 on any FR-301 failure |
| `token` | exactly two lines. Line 1: one token per repository, space separated, in `repos` order. Line 2: one flag per repository, `1` when GitHub lists no runner named as the runner, else `0` | Per repository, in this order: GET repository (private, `fork` false, `owner.login` equals `GITHUB_REPOSITORY_OWNER` any case, not infra), GET runners, POST token. Exit 20, 21, 22, 23, 25, 26, 28 (owner differs), 29 (fork). Version check once, after the loop (27). A deadline from `SECONDS` |
| `online` | nothing | Polls every 5 s; each poll lists every repository; exit 0 on the first online runner; exit 24 after the budget `GH_RUNNER_ONLINE_BUDGET` (default `N x 120 + 60`, the CI step passes the remaining time) |

Output never contains a name. Messages say `repository i of n`. A token is never printed on stderr. The advisory PAT-reach warning prints no name.

### Stream to `runner.sh`

Line 1 tokens, line 2 repositories, line 3 flags, then the script. The wrapper: `IFS= read -r t; IFS= read -r r; IFS= read -r f; export RUNNER_REG_TOKENS=$t RUNNER_REPOS=$r RUNNER_FORCE=$f; exec bash -c "$(cat)"`. `runner.sh` unsets all three at once. The three lines have the same field count; any mismatch exits 2.

### CI step (`ci.yml`, job `vm-setup`, same two steps)

```text
env: EVENT_SCHEDULE: ${{ github.event.schedule }}
pat=$GH_RUNNER_PAT; unset GH_RUNNER_PAT
for r in $GH_RUNNER_REPO; do echo "::add-mask::$r"; done          # original case
repos=$(scripts/ci/gh-runner-api.sh repos)                        # needs no PAT
for r in $repos; do echo "::add-mask::$r"; done
if [[ $EVENT_SCHEDULE == '43 5 * * *' ]]; then
  GH_RUNNER_PAT=$pat GH_RUNNER_REPO=$repos scripts/ci/gh-runner-api.sh online; exit
fi
vrc=0; out=$(GH_RUNNER_PAT=$pat GH_RUNNER_REPO=$repos scripts/ci/gh-runner-api.sh token) || vrc=$?
((vrc == 0 || vrc == 27)) || exit "$vrc"
{ IFS= read -r tok; IFS= read -r flags; } <<<"$out"
for t in $tok; do echo "::add-mask::$t"; done
dilu-gcp-ssh ... < scripts/vm/setup.sh
printf '%s\n%s\n%s\n%s\n' "$tok" "$repos" "$flags" "$(<scripts/vm/runner.sh)" | dilu-gcp-ssh ...   # wrapper above
GH_RUNNER_PAT=$pat GH_RUNNER_REPO=$repos GH_RUNNER_ONLINE_BUDGET=$budget scripts/ci/gh-runner-api.sh online
exit "$vrc"
```

`budget` is `min(N x 120 + 60, max(60, 1140 - SECONDS))`. The `if:` guard becomes `(github.event_name == 'push' || (github.event_name == 'schedule' && (github.event.schedule == '17 4 * * 1' || github.event.schedule == '43 5 * * *'))) && github.ref == 'refs/heads/main'`. `DILU_KEYS`, the concurrency group, `timeout-minutes: 20` and the two steps do not change. Nothing is written to `GITHUB_ENV`, `GITHUB_OUTPUT` or the summary, and no `--command` string holds `pat`, `tok`, `repos`, `flags` or `GH_RUNNER_*`.

### `scripts/vm/runner.sh`

Inputs `RUNNER_REG_TOKENS`, `RUNNER_REPOS`, `RUNNER_FORCE`, unset at once; validated as FR-301 with equal counts; tokens match the 002 class; flags `0` or `1`. A `SECONDS` clock starts at the top. Steps (002 names and behaviour kept; changes in bold):

1. docker, input, recover, swap, sysctl, firewall (**eight rules in `GHR_FW`/`GHR_IN` plus the tailscale reject**), boot (**`BOOT_REV_EXPECTED` 5**), journal (optional), image.
2. **proto**: `docker image inspect` label `io.gh-runner.proto` must be `3`; otherwise `say "image protocol mismatch"` and exit 1, before volumes or any change.
3. volumes (unchanged).
4. **migrate**: when `/state/.runner` exists and some listed repository lacks a good state: `docker run --rm --user 10001 --network none --cap-drop ALL --security-opt no-new-privileges --read-only --memory 64m --pids-limit 32 -v state:/state:ro --entrypoint tar IMAGE -C /state -cf - --no-recursion .runner .credentials .credentials_rsaparams | docker run --rm -i --user 0 --network none --cap-drop ALL --cap-add CHOWN --security-opt no-new-privileges --memory 128m --pids-limit 64 -v state:/state IMAGE migrate <slugs>`. The reader sends the files; the writer decides which repository they belong to from the `.runner` URL and accepts only a listed one. Each container runs under `timeout 60`. A failure is not fatal: the repository is registered by the next step.
5. **register**: for each repository whose state fails `state_ok` (a read-only probe container per run, `--user 10001 --network none`, `-v state:/state:ro`, entrypoint `state-ok SLUG`) or whose flag is `1`: first time only, `wait_idle` then stop the running container (`phase=1`); then `printf '%s\n%s\n' token repo | docker run --rm -i --user 0 -e RUNNER_ALLOW_RUNASROOT=1 --cap-drop ALL --cap-add CHOWN --security-opt no-new-privileges --memory 256m --pids-limit 128 -v state:/state IMAGE register` (`timeout 60`). A failure calls `restore_old` and exits 1. Unused tokens are dropped by overwriting the variable.
6. **container**: `docker run -d --name gh-runner --init --restart unless-stopped --memory 384m --memory-swap 384m --oom-score-adj 1000 --cpu-shares 128 --cpus 1 --pids-limit 512 --ulimit nofile=8192:8192 --cap-drop ALL --security-opt no-new-privileges --ipc private --read-only --tmpfs /tmp:rw,exec,nosuid,size=32m --tmpfs /home/runner/_diag:rw,nosuid,size=16m,uid=10001 --tmpfs /run/gh:rw,noexec,nosuid,size=1m,uid=10001,mode=0700 -e HOME=/home/runner/_work/_home --stop-timeout 30 --log-driver local --log-opt max-size=10m --log-opt max-file=3 -v state:/state:ro -v work:/home/runner/_work --label io.gh-runner.rev=3 --label io.gh-runner.repos=<slugs> IMAGE run <slugs>`. The compare uses image, `rev`, `repos` and restart policy. The flag list equals `tests/fixtures/gh-runner/layout.args` for the layout part.
7. isolation (**plus the tailscale resolver address must be refused at once**), **health**: poll every 5 s up to 120 s for `Runner.Listener` in `docker top`; fail and roll back after 120 s. Then print `restarts`, `oomkilled`, `oom_kill` and `mem` (current and peak, read inside the container from `/sys/fs/cgroup/memory.events`, `memory.current`, `memory.peak`, `n/a` when absent).
8. Optional, skipped after 700 s (each prints `skipped (time)`): **state cleanup** (remove unlisted slug-class directories and `.stage-*`, `.old-*` leftovers with `rm -rf --`, in a throwaway root container without capabilities; never the 002 files), image prune, `df`.

All `say` lines name repositories by position. A failure message never contains a token.

### `scripts/vm/boot.sh`

`BOOT_REV=5`. The same rule list as `runner.sh`. The two arrays live in both files and a test pins them equal.

### Firewall rules (both scripts, in this order)

```text
GHR_FW: metadata udp 53 accept, metadata tcp 53 accept, metadata reject,
        10.0.0.0/8 reject, 172.16.0.0/12 reject, 192.168.0.0/16 reject,
        100.64.0.0/10 reject                                   (new: tailscale CGNAT)
GHR_IN: docker0 NEW conntrack reject                           (as 002)
GHR_FW6 (only where ip6tables has DOCKER-USER): -i docker0 -d fd7a:115c:a1e0::/48 -j REJECT   (new)
```

The jumps are inserted last, as 002 requires (`probe.sh` relies on it). The owner re-pastes `boot.sh` into the startup-script key; until then `runner.sh` warns `boot rev 4 expected 5` and rebuilds the rules.

## Implementation steps

PR-A is S1 to S3 (image). PR-B is S4 to S8 and needs PR-A's published digest.

| Step | What | Depends on | Parallel with |
|------|------|-----------|---------------|
| S1 | Dockerfile, `slugs.sh`, smoke gate: `credential-chain`, `graceful-stop`, `heap-limit` | none | S4 |
| S2 | Entrypoint (`register`, `migrate`, `run` supervisor) | S1 | S3 |
| S3 | Test-knob gate in `reap.sh`, `clean.sh`, hooks, `probe.sh`; supervisor-ancestor test | S1 | S2 |
| S4 | CI helper | none | S1 to S3 |
| S5 | `runner.sh`, `boot.sh` | S2 interface | S4 |
| S6 | `ci.yml` | S4, S5 | none |
| S7 | Digest bump | PR-A published | none |
| S8 | Docs, rollback fixture | S5 | S6 |
| S9 | Live proof (owner) | PR-B merged | none |

The gate is S1: `graceful-stop` must show the real listener stopping on SIGTERM within 30 s with the shutdown trace. If it does not, stop and report to the lead; the rotation design depends on it.

### Engineer briefs

#### S1. Image base and the gate

**Goal.** The three credential names resolve through `/run/gh`, the listener has its heap limit, the image carries its protocol label, and the real listener's stop behaviour is proven offline.

**Files.** `images/gh-runner/Dockerfile`, `images/gh-runner/slugs.sh`, `images/gh-runner/smoke.sh`, `images/gh-runner/.test-mode`, `images/gh-runner/.dockerignore`, `tests/image.sh`.

**Do.**
1. Dockerfile: replace the three `/state/<name>` symlinks with `/run/gh/<name>`; `mkdir -p /state /run/gh ...`; in the `fetch` stage, before `chown`, edit `bin/Runner.Listener.runtimeconfig.json` with `sed` to add `"System.GC.HeapHardLimit": 100663296,` as the first `configProperties` entry and `grep -q` it in the same `RUN` (a miss fails the build); add `LABEL io.gh-runner.proto=3`; copy `slugs.sh`. The explicit `COPY` list must not name `.test-mode`; `.dockerignore` lists it.
2. `slugs.sh`: the four functions in Interfaces, no top-level effects.
3. `smoke.sh` cases (production layout: `--read-only`, tmpfs `/tmp`, `_diag` and `/run/gh` with `uid=10001`, `--network none`, `/state` mounted `:ro`; read the layout flags from `tests/fixtures/gh-runner/layout.args`):
   - `credential-chain`: fake state in `/state/example-owner+example-repo/` and `/state/example-owner+other-repo/`; `point_to` each in turn; `Runner.Listener --version` runs; `readlink -f /home/runner/.runner` shows the chosen directory.
   - `graceful-stop`: with fake state, start the real `Runner.Listener run` in the background of a non-interactive `bash -c` (as the supervisor will), wait 8 s, send SIGTERM; require exit within 30 s and the output to hold `Runner will be shutdown for UserCancelled`. Repeat with SIGINT in a second container and print the outcome (`smoke: SIGINT ignored` or `stopped`), no assertion.
   - `heap-limit`: `Runner.Listener.runtimeconfig.json` has the limit; `Runner.Worker.runtimeconfig.json` does not; the environment has no `DOTNET_GCHeapHardLimit`.
   - The 002 cases adapt to `run <slug>` and the new symlink targets.
4. `tests/image.sh`: fail unless `smoke.sh` holds every case title of this plan; text rules on the Dockerfile (proto label, no `.test-mode` copy, `/run/gh` symlinks, heap edit); `.dockerignore` lists `.test-mode`.

**Acceptance.** AC-305, AC-308, AC-315 (image side), AC-325 (image side).

**Constraints.** No Docker on the dev machine. Keep the base digests and the checksum. The install tree stays root-owned with no group or other write; the only things uid 10001 can write are `_work`, `_diag`, `/tmp` and `/run/gh`.

#### S2. Entrypoint

**Goal.** `register`, `migrate` and `run` as specified.

**Files.** `images/gh-runner/entrypoint.sh`, `images/gh-runner/slugs.sh`, `images/gh-runner/smoke.sh`, `tests/image.sh`.

**Do.** Implement the modes and the supervisor in Interfaces. Reuse `reap.sh`'s `exec {fd}<> <(:)` pause so the loop uses no external `sleep`. Keep the 002 refusal tests green (`run` with no slug, three slugs, a duplicate or a bad slug exits 2; bad token and repository on `register`; unknown mode). Smoke cases, with a stub listener bind-mounted over `/home/runner/bin/Runner.Listener` and knobs enabled by a bind-mounted `.test-mode` with `GH_TEST=1`:
- `rotation`: window 3 s, poll 1 s, two slugs, stub that sleeps: rotates; a stub that spawns a child whose exe is `bin/Runner.Worker` (a bind-mounted copy of `sleep` at that path) keeps the listener; a job-named process (`exec -a`) that is not the listener's child does not; the window resets after the Worker exits; one slug never rotates; the first slug varies over 20 starts.
- `fast-failure`: stub that exits 1 at once: backoff logged by position, other repository served, all failing means no exit, delays 60/120 (use knob `backoff_min` 2), cap honoured.
- `slow-exit`: stub that runs longer than `fast` then exits: container exit 1. Stub that exits after a Worker child: exit 1.
- `state-checks`: each state fault of FR-304 (symlink, missing file, mode 0440, owner root, URL naming another repository) is refused before the listener starts.
- `migrate`: legacy files in a volume; the two-container tar pipe as `runner.sh` will run it; result 0400, owner 10001, URL matches; legacy untouched; second run `skipped`; a tar with a symlink, a fourth name, a path with `..`, or over 256 KiB is refused; a stage left by a kill is removed and the next run completes.
- `register-twice` (as 002, new directory, exchange crash safety by killing between the two renames with a stub `mv`).
- `diag-wipe`: 30 visits with a stub that writes 1 MiB to `_diag` never fill the 16 MiB tmpfs.

**Acceptance.** AC-303 (image side), AC-304, AC-306, AC-307, AC-310, AC-312.

**Constraints.** No secret in argv or environment; tokens only on stdin; a bad value is never echoed. Exit codes: 2 input, 1 failure, 78 not registered, 143 after TERM. `register` and `migrate` write only under `/state`, as root with only `CAP_CHOWN`.

#### S3. Hooks, reap and clean

**Goal.** Only the test-knob gate changes, plus proof that the supervisor survives `reap.sh`.

**Files.** `images/gh-runner/reap.sh`, `clean.sh`, `probe.sh`, `hooks/*.sh`, `tests/image.sh`, fixtures, `smoke.sh`.

**Do.** Add the gate: the knobs are read only when `GH_TEST` is `1` and `.test-mode` exists beside the script; otherwise the defaults. Add a fake-tree case: tini, supervisor, Listener, Worker, hook, stray, orphan; expect the first four kept (as ancestors of the hook) and the last two killed; plus a smoke case `reap-supervisor` with real processes. Add smoke `knobs-off`: `GH_CLEAN_WORK=/x GH_PROC_DIR=/x` in the environment of a real hook run changes nothing about what it wipes or kills.

**Acceptance.** AC-309, AC-325.

**Constraints.** Builtins only in `reap.sh`. No behaviour change otherwise.

#### S4. CI helper

**Files.** `scripts/ci/gh-runner-api.sh`, `tests/runner-api.sh`.

**Do.** Tests first, then code. Parse and check FR-301; add `repos`; make `token` print two lines; add the `fork`, `owner.login` and infra checks per repository; `online` returns on the first online runner within `GH_RUNNER_ONLINE_BUDGET`; a `SECONDS` deadline across `token` and `online`; the advisory PAT-reach warning. Gate `GH_RUNNER_CURL`, `GH_RUNNER_NOW` and `GH_RUNNER_DOCKERFILE` behind `GH_TEST=1`. The stub `curl` answers per URL path. Property tests: field alignment, no name in any channel, the sort key is the slug (include repository pairs whose text order and slug order differ, such as `a/b` and `a-b/c`), `online` stops at the first online runner.

**Acceptance.** AC-301, AC-302, AC-303, AC-311, AC-317 (helper side), AC-318 (helper side), AC-320, AC-325.

**Constraints.** The PAT only on curl's stdin config. All pauses through `read -t`. No new tool.

#### S5. `runner.sh` and `boot.sh`

**Files.** `scripts/vm/runner.sh`, `scripts/vm/boot.sh`, `tests/vm-runner.sh`, `tests/fixtures/gh-runner/layout.args`, `tests/fixtures/runner-002.sh`.

**Do.** Per the interface. Tests first: the argv checker pins every flag of FR-315 (I8) and reads `layout.args`; the bad-input table; step order (firewall, proto, volumes, migrate, register, container, isolation, health, cleanup); proto mismatch exits before volumes; the tar pipe argv; registration by stdin only; the flag-1 case; failure of repository 2 restores the old container; health polls (a stub that shows a Listener on the third poll returns on it; one that never does rolls back after 120 s with no real wait, using a stubbed clock); optional steps skipped after 700 s; no name or token on fd 3 or in the log; the converged run changes nothing; `rollback-002` runs `tests/fixtures/runner-002.sh` (a frozen copy of the 002 script) against stubs that hold the 003 state and container, and expects: it replaces the container (`CONFIG_REV` 2 differs from the label 3), finds `/state/.runner`, requests no registration. Mutation checks: each firewall rule removed or reordered in either script fails the test.

**Acceptance.** AC-301, AC-303, AC-304 (argv), AC-311 to AC-318, AC-320, AC-322, AC-326.

**Constraints.** Same top-level shape as 002. Keep every `timeout`. `CONFIG_REV=3`, `BOOT_REV=5` and `BOOT_REV_EXPECTED=5`. The script stays under 64 KB.

#### S6. `ci.yml`

**Files.** `.github/workflows/ci.yml`, `tests/vm-setup.sh`, `tests/repo.sh`.

**Do.** The run block and guard in Interfaces. Update the text checks: the wrapper with three reads, the four-line stream order, the masks before first use (original case, normalised, tokens), the two crons and the exact guard, the daily branch before any SSH, no write to `GITHUB_ENV`, `GITHUB_OUTPUT` or the summary, `DILU_KEYS` unchanged, no workflow sets `GH_TEST`.

**Acceptance.** AC-319, AC-320, AC-325.

#### S7. Digest bump

After PR-A merges and `publish` runs, put the new digest in `runner.sh`. Its own commit.

#### S8. Docs

README and the 002 quickstart: list format, R1, same-writers rule, fork-PR workflows off, actions pinned by SHA, PAT setup (only select repositories, the listed ones, at most 90 days), the stop race and re-running a job, manual runner removal and the 14 days, the compromise procedure, the boot-hook re-paste, and the rollback order with the digest (`sha256:bd41e87bc94edb93991d1bdf612530c629fbf393d0ce7696272d465f9604dd27`). A `tests/repo.sh` text check (AC-321, AC-322).

#### S9. Live proof (owner)

Q1 to Q5 below.

## Test plan (what qa runs)

| Where | What |
|-------|------|
| `bash -n` on every `.sh` | CI `Syntax check` |
| `tests/runner-api.sh` | AC-301 to 303, 311, 317, 318, 320, 325 |
| `tests/vm-runner.sh` | AC-301, 303, 304, 311 to 318, 320, 322, 326 |
| `tests/vm-setup.sh`, `tests/repo.sh` | AC-319 to 322, 325 |
| `tests/image.sh` | AC-303, 306, 309, 325 and the existence of smoke case titles |
| `smoke.sh` | AC-304 to 310, 312, 315, 325 |
| Live Q1 | Two repositories listed; the run ends with one runner online |
| Live Q2 | A second run changes nothing and `memory.peak` is read |
| Live Q3 | Queue a job in each repository at once: both finish; the offline one waits at most about 4.5 minutes; record any "runner lost" job and count the race (R-B); confirm GitHub queues (does not fail) a job whose runner is offline |
| Live Q4 | Migration on a 002 VM: no token used for the existing repository, the 002 files remain, rollback per the docs works |
| Live Q5 | Under a job: `memory.peak`, `oom_kill`, rotation CPU (`cpu.stat` over an hour, idle with two repositories); a memory-pressure test on the host (`stress` of a few hundred MiB) kills the runner container before feiyi; then set the cap to peak times 1.2 rounded up to 64 MiB |

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|------|---------------|-----------|-----------|------|
| List | Bad shape, duplicate, 0 or 3 entries | Regex in helper and `runner.sh` | Exit 2 before any call | AC-301 |
| Helper | Repository public, fork, other owner, infra, PAT blind | Per repository status and body checks | Exit 25, 29, 28, 26, 21, 20 with the position | AC-302 |
| Helper | Token POST fails for repository 2 | `expect 201` | Exit with the code; no partial output | AC-311 |
| Stream | Field counts differ | Count check | Exit 2, no change | AC-311 |
| Proto | Image older or newer than the script | Label check after pull | Exit 1 before volumes | AC-314 |
| Migrate | Reader fails, writer refuses the tar, kill between steps | Exit status; staging dir | Nothing half-written; registration covers it; next run heals | AC-312 |
| Register | Network, expired token | Exit status | `restore_old`, exit 1 | AC-311 |
| State | Symlink, wrong owner, wrong URL, missing file | `state_ok` in `run` and the probe | Repository skipped with backoff; registration next run | AC-304 |
| Rotation | Listener fails to start for one repository | Exit before 60 s | Backoff, other repository served, no restart | AC-307 |
| Rotation | Every repository failing | All in backoff | Supervisor waits; CI `online` fails (24) and the daily run reports it | AC-307, AC-319 |
| Stop | Listener ignores TERM | 30 s wait | SIGKILL; GitHub session lingers; next start retries a session conflict for up to 4 minutes | AC-308 |
| Stop race | A job lands as the stop signal goes | R-B | Job cancelled or "runner lost"; owner re-runs | Q3 |
| Listener | Crash after a long run, or reap failure | Exit after 60 s or a Worker | Container exits 1 and restarts (random first repository) | AC-307 |
| Health | No Listener within 120 s | Poll | Roll back to the old container or stop | AC-317 |
| OOM | Container hits 384 MiB or the host is short | `OOMKilled`, `oom_kill` printed | Kernel kills the runner first (`oom-score-adj`); Docker restarts it; a job in flight fails | Q5 |
| CPU | Rotation too costly | Q5 `cpu.stat` | Raise the window (constant) | Q5 |
| `_diag` | Fills with logs | Supervisor empties it | Never fills | AC-310 |
| Firewall | Tailscale rule missing | `fw_complete`, isolation check | Rules rebuilt; run fails if the address is reachable | AC-316 |
| Deadline | Slow steps | `SECONDS` | Optional steps skipped after 700 s; helper stops polling at the budget | AC-318 |
| Daily check | No runner online | `online` exit 24 | Red scheduled run, GitHub notifies the owner | AC-319 |
| Removed repository | Runner entry stays in GitHub | None | Manual removal; 14 days | AC-321 |
| Rollback | 002 script meets 003 state | `rollback-002` | Works; legacy files present | AC-322 |

## Pre-mortem

Assume it shipped and broke. The five likeliest causes:

1. **The stop race or rotation costs jobs.** Jobs end "runner lost", or a job in repository B waits far longer than 4.5 minutes because the rotation stalls. Prevented by the double check, SIGTERM proven against the real binary offline, backoff that never exits the container for a start failure, the window reset after a job, Q3 counting races, and the documented re-run. Starvation under a continuous stream in A is accepted (R3).
2. **Out of memory or CPU, hurting feiyi.** Prevented by the 384 MiB cap, `oom-score-adj 1000`, `cpu-shares 128`, `--cpus 1`, 32 MiB and 16 MiB tmpfs, one Worker at a time, the heap limit, and Q5 measuring `memory.peak`, `oom_kill` and rotation CPU before the cap is final.
3. **State lost, stale or crossed.** A migration deletes the only copy; a rollback finds nothing; two repositories get each other's files; a stale state never heals. Prevented by never touching the 002 files, the tar pipe with refusals, the exchange-by-rename, `state_ok` and the URL check at `register` and at every visit, the `force` flag, the slug with `+`, and `rollback-002`.
4. **A registration or token leak, or a wrong repository.** Prevented by masking before first use (original case, normalised, tokens), positions in messages, no write to the GitHub output files, the owner, fork and privacy checks, the PAT setup documented and warned about, and the output-channel property test. Unused tokens expire in an hour.
5. **The firewall lets the runner reach tailscale, or the rules drift.** Prevented by the `100.64.0.0/10` reject in both scripts with a test that pins them equal, the isolation check on the resolver address, the owner's `boot.sh` re-paste, and the warning when `BOOT_REV` differs.

## Invariants (qa turns these into property tests)

- I1. For any list matching `^R( R)?$` with valid, non-duplicate entries, `repos` prints them lower-cased and sorted by slug; for any other string it exits 2 and makes no `curl` call.
- I2. For any two distinct case-folded repositories the slugs differ; each slug matches the slug class and starts each part with an alphanumeric character; the helper, `runner.sh` and the entrypoint order a pair identically.
- I3. For any list, tokens and flags, no token appears in an argv, a stub call's environment, fd 3 or the log, and no repository name appears on fd 3, in the helper's output other than the two wire lines and `repos`, or in a message.
- I4. For any `token` run the two lines have as many fields as repositories; token `i` came from repository `i`'s POST; flag `i` is `1` exactly when repository `i`'s runner list had no matching entry.
- I5. For a converged state (image, proto, `CONFIG_REV`, label, policy, a Listener running, states good, flags `0`), a run makes no `docker run` other than the read-only probe, no `rm`, `stop`, `pull`, `volume create`, `iptables -I`, `swapon`, `mkswap`, `fallocate` or `dd`.
- I6. For any `docker run` argv of the runner container it holds every flag of FR-315, the layout fixture's flags, the label with the desired slugs, `/state` mounted `:ro`, and `run` followed by exactly those slugs in order, and no `--blkio-weight`.
- I7. For any supervisor trace, at most one listener exists at any instant, and a listener is stopped only after two consecutive checks found no Worker child of it.
- I8. For any listener exit that is not planned, the supervisor exits 1 when the listener ran at least `fast` seconds or saw a Worker, and otherwise never exits and the repository's next start is at least its delay away; the delay doubles and never exceeds the cap.
- I9. For any process tree with a supervisor, one Listener, one Worker, a hook, strays and orphans, `reap.sh` run from the hook keeps the hook's ancestors (including the supervisor and PID 1) and kills every other process of the uid.
- I10. For any `/state` content, `state_ok` passes only for a directory of three regular, non-symlink files, mode 400, owner 10001, whose `.runner` URL names the slug; `run` never starts a listener for a slug that fails it.
- I11. For any run, the entries removed from `/state` are only directories matching the slug class and not listed, and `.stage-*` and `.old-*` leftovers, after health; the three 002 files are never removed.
- I12. For any failure after the old container was stopped, the old container is running again at exit, and the 002 files exist.
- I13. For any firewall rule list in `runner.sh`, `boot.sh` holds the same list in the same order, and the jump insertions come after every rule.
- I14. For any test knob and any environment without `GH_TEST=1` (or, in the image, without `.test-mode`), the script behaves as with no knob.
- I15. For any `online` poll sequence in which a repository is online at poll `k` within the budget, the helper exits 0 at poll `k`; otherwise it exits 24 after at most the budget; pauses go through `read -t`.
- I16. For any run, once `SECONDS` passes 700, no optional step runs, and the final `ok` still prints when the required steps passed.
- I17. For any tracked file, no real repository name or identifier appears (`tests/public.sh`).

## feiyi-edge-cases checklist

- **Inputs**: Handled. Zero, one, two, three entries; duplicates in any case; leading and trailing space, double space, tab, CR, newline, comma; unicode; 101-character parts; parts starting with `.` or `-` (FR-301, AC-301). Empty token fields are refused (flags and tokens have the same count). A tar with a symlink, a fourth name, `..` or over 256 KiB is refused (AC-312).
- **State**: Handled. First run, converged run, the 002 layout (migrated, kept), a state with a symlink or the wrong URL (re-registered), a run killed during migration or the rename exchange (heals), a removed repository (pruned after health), a runner deleted in GitHub (flag `1`), a rollback (AC-322), a reboot mid-visit (random restart). Retry is idempotent; the `register` exchange leaves one of old, new or none.
- **Time and concurrency**: Handled. Only one listener and one Worker exist, so no lock. The stop race is analysed with its outcomes (R-B). Two `runner.sh` runs: the 002 `flock` and CI concurrency. `timeout` on every Docker call, 30 s stop wait, 120 s health poll, a `SECONDS` deadline in the helper and the script, the 20-minute job limit. Backoff uses `SECONDS`, not the wall clock, so clock changes do not matter.
- **Resources**: Handled with measurement pending. 384 MiB interim cap, oom-first, low CPU weight, 32m and 16m tmpfs, `_diag` emptied per visit, the local log driver capped at 30 MB, rotation CPU estimated (R-C), memory estimated (R-D), Q5 measures both.
- **Permissions and trust**: Handled and the main risk (R1). PAT only in CI memory, repo-scoped and listed; one-hour tokens over stdin and masked; state is root-owned and read-only to the runner; the migrate writer has only `CAP_CHOWN` and no network; test knobs are closed to the job environment (FR-321).
- **UI**: N/A. The surfaces are the job log, the GitHub runner list and the daily scheduled run's status.

## Devops infrastructure assessment and security assessment

Written in [devops-assessment.md](./devops-assessment.md) and [security-assessment.md](./security-assessment.md). Each lists the review findings against commit 4050c70 and the step or requirement that answers it. No separate reviewer produced them for this redesign; the planner wrote both from the three reviews the coordinator summarised. The required changes are folded into S1 to S8 above.

## Rollout and rollback

**Rollout.**
1. PR-A (S1 to S3): the image workflow runs the smoke cases, the gate first; merge; `publish` produces the digest.
2. PR-B (S4 to S8): merge to `main`. The owner re-pastes `boot.sh` into the startup-script key. The first `vm-setup` run replaces the container (CONFIG_REV 3), migrates the 002 state, and checks health.
3. The owner adds the second repository to `GH_RUNNER_REPO` and to the PAT's selected repositories (at most those two). The next run registers it.
4. Live proof Q1 to Q5; then set the memory cap from `memory.peak`.

**Rollback to 002** (in this order):
1. In Bitwarden restore `GH_RUNNER_REPO` to the single original value (the 002 helper and script do not accept a list).
2. Revert PR-B and pin `ghcr.io/sudtanj/gh-runner@sha256:bd41e87bc94edb93991d1bdf612530c629fbf393d0ce7696272d465f9604dd27` in `runner.sh`.
3. Run `vm-setup`. The 002 script replaces the container; the 002 files `/state/.runner*` are still there, so the runner comes back with no registration. If that runner was re-registered by 003 in the meantime, the 002 files hold dead credentials: the runner shows offline, 002 mints a token and registers once.
4. Remove the second repository's runner entry in GitHub by hand. `/state/<slug>/` directories are harmless and can stay.
5. `boot.sh` rev 5 is compatible with the 002 container (it only starts `gh-runner`); the rules stay.

Other rollbacks: remove the second repository from the list (the next run prunes its state after health; delete the runner entry in GitHub); revert PR-A alone (no VM effect until a digest changes). An interrupted run restores the previous container through the 002 `phase` logic.

## Unverified items that block implementation

- **U1** (blocks S2 onward): the real listener stops on SIGTERM within 30 s offline, with the shutdown trace. Settled by `graceful-stop` in S1.
- **U2**: `.NET` leaves an inherited-ignored SIGINT ignored. Settled by the recorded `graceful-stop` result; the plan does not depend on it.
- **U3**: the server-side outcome when an acquire is cancelled mid-flight (R-B row 2). Settled by Q3 if it happens.
- **U4**: GitHub keeps a job queued, not failed, when its repository's runner is offline. Settled by Q3.
- **U5**: memory and CPU figures. Q5.
- **U6**: `GET /user/repos` with a fine-grained PAT shows only the selected repositories. The helper only warns, so a wrong answer cannot block a run.
- **U7**: COS `ip6tables` and a v6 `DOCKER-USER` chain exist. If not, the v6 rule is skipped by design.
- **U8**: `memory.peak` exists in the container's cgroup on the VM's kernel; the report prints `n/a` otherwise.

## Open risks

- **R1 Shared uid and shared credentials.** Every listener visit and every job runs as uid 10001, and the credential files of every listed repository sit in `/state` readable by that uid. A job in repository A can read B's runner credentials and impersonate B's runner: it can register a session as B, receive B's jobs and the secrets those jobs carry, and run code on behalf of B. Removing B's state from the VM does not revoke the stolen credentials: they stay valid until the runner entry is deleted in GitHub. This is acceptable only when all of the following hold: every listed repository is private; all of them have the same writer set (the same people can push to every one); the actions they use are pinned by commit SHA; workflows triggered by pull requests from forks are off; and the listed repositories belong to the owner named by `GITHUB_REPOSITORY_OWNER`. A public repository, a repository with collaborators who are not trusted with the other, or a repository that runs fork-PR workflows must not be listed. **Compromise procedure**: in GitHub delete every runner entry of every listed repository; on the VM delete `/state` (the 002 files too) by removing the state volume after stopping the container; rotate the PAT; remove the runner container; run `vm-setup` so CI mints tokens, re-registers every repository and recreates the container.
- **R2 Memory and CPU.** Estimates in R-C and R-D; the cap is interim. If Q5 shows the Listener above 90 MiB, review the heap limit; if rotation costs more than 15 percent of the sustained allowance, raise the window.
- **R3 Starvation.** A continuous stream of jobs in repository A keeps the listener on A (the window resets after each job), so B's queued jobs wait, up to GitHub's 24 hours. Accepted. A lever is a cap on consecutive jobs per visit, not built.
- **R4 The stop race** (R-B): about 0.4 percent of online arrivals, partly lost. The owner re-runs.
- **R5 A listener exit restarts the container.** After a long healthy run or a job, a crash or a `kill-listener` restarts the container (about 20 s) and a job in flight is lost. 002 behaviour.
- **R6 `/tmp` wipe with a live .NET listener.** 002 did this with one listener, and so does this.
- **R7 Removed repositories linger in GitHub** until deleted by hand or 14 days offline.
- **R8 One PAT, two repositories.** A leaked PAT reaches both. It must be limited to exactly the listed repositories.
- **R9 More tokens exist.** One unused one-hour registration token per repository per run. Masked, stdin-only, expire in an hour (security-assessment.md).
- **R10 The idle window is a guess.** 120 s trades latency for CPU (R-C). One constant changes it.
- **R11 GitHub disables scheduled workflows in a public repository after 60 days without activity.** The daily and weekly runs then stop. A push re-arms them (002 R11).
- **R12 A scheduled run with a required reviewer on the `vm` environment would wait for approval.** Same as 002.
