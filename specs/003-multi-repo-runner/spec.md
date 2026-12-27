# Feature Specification: One runner process that rotates between private repositories

**Feature Branch**: `003-multi-repo-runner`

**Created**: 2026-12-27, redesigned the same day after three reviews of the first plan (commit 4050c70)

**Status**: Draft (planning only: no Dockerfile, script or workflow is written by this work)

**Input**: Feature 002 ([specs/002-vm-gh-runner](../002-vm-gh-runner/spec.md)) runs one self-hosted runner for one private repository. The owner has a second private repository and wants the same VM, container and runner process to serve both.

## Who and why

The owner has two private repositories (placeholders: `owner/repo-a`, `owner/repo-b`) and one e2-micro with 1 GB of RAM and a 0.25 vCPU sustained allowance. The VM also runs the feiyi daemon, which has top priority, and tailscale. The runner is the lowest priority tenant and must stay small.

A repository-level registration serves one repository, and the owner declined an organisation-level runner. So the container holds one registration per repository and runs **one `Runner.Listener` at a time**. The listener serves repository A for an idle window, stops, then serves B, and so on. A job queued for the repository whose runner is offline waits in GitHub's queue (GitHub keeps a queued job up to 24 hours) until the rotation comes back to it. Only one job runs at a time, because only one listener runs at a time.

## Decisions fixed by the owner (not open)

- One container, one runner process at a time, queueing across repositories. Not one container per repository, not an organisation-level runner.
- Design for 1 or 2 repositories (N at most 2).
- Every listed repository is private and has the same owner.
- Pickup latency of up to about N times the idle window plus the start time is accepted.

## What the redesign removed

The first plan ran one listener per repository at once. That needed a runner root per listener (hard-linked `bin` slots), a lock shared by Workers, a `reap.sh` that protects other Workers, per-slot work directories and 100 MiB for every waiting Worker. One listener at a time needs none of it. Only one Worker can exist, so the 002 `reap.sh` and `clean.sh` stay almost unchanged.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Two repositories, one runner (Priority: P1)

The owner lists `owner/repo-a owner/repo-b` in `GH_RUNNER_REPO`. After the next `vm-setup` run, a job queued in either repository starts within about 4.5 minutes and runs on the VM.

**Independent test**: AC-301, AC-305, AC-317, AC-323.

1. Given two registered runners, when a job is queued in the repository whose runner is offline, then the next rotation starts that listener and the job runs.
2. Given jobs queued in both, when one job finishes, then the other runs after it.

### User Story 2 - The single-repository setup keeps working (Priority: P1)

The current setup has one repository in `GH_RUNNER_REPO` and a runner registered in the 002 layout. After this feature ships, that runner keeps working with no new registration. With one repository the listener never rotates.

**Independent test**: AC-301, AC-312, AC-322.

### User Story 3 - A broken repository does not take the runner down (Priority: P1)

The runner entry for repository B is deleted in GitHub. The listener for B fails at start. The container keeps serving A, logs the failure by position, backs off, and CI's next run re-registers B.

**Independent test**: AC-307, AC-311.

### User Story 4 - The runner stays out of feiyi's way (Priority: P1)

The runner container has a hard memory cap, the first place the kernel looks to kill, the lowest CPU weight, and small tmpfs mounts. Rotation costs a measured amount of CPU.

**Independent test**: AC-315, AC-324.

### User Story 5 - Roll back to 002 (Priority: P1)

The owner restores the single-value `GH_RUNNER_REPO`, pins the previous digest, and the 002 script takes over with the 002 runner's files, which 003 never deleted.

**Independent test**: AC-322.

### User Story 6 - Removing a repository (Priority: P2)

The owner deletes `owner/repo-b` from the list. The VM drops its state after the new container is healthy. The runner entry in GitHub is deleted by hand, or by GitHub after 14 days offline.

**Independent test**: AC-313, AC-321.

### Edge Cases

- One repository, two, zero, three. Zero and three are refused.
- A list with a double space, a tab, a CR, a newline, a comma, a trailing space. Refused.
- Duplicates in any case. Refused. A name part starting with `.` or `-`. Refused.
- Two repositories whose slugs would collide under a naive replacement. The slug uses `+`, outside the repository character class.
- A repository owned by another account, a fork, a public repository, the infra repository. Refused.
- A job assigned between the "no Worker" check and the stop signal (the stop race, plan.md).
- The listener exits on its own seconds after start (bad credentials, session conflict). Backoff, not a crash loop.
- The listener exits after a long healthy run or a job. The container exits and restarts (002 behaviour).
- State directory present but incomplete, a symlink, or naming a different repository.
- Migration killed half way. The next run heals.
- Every listed repository failing. The container stays up and retries with backoff.
- The VM reboots mid-rotation. The container restarts at a random repository.
- A tailscale address reachable from the container if the firewall rule is missing.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-301** (list): `GH_RUNNER_REPO` MUST match `^R( R)?$`, where `R` is `[A-Za-z0-9][A-Za-z0-9_.-]{0,99}/[A-Za-z0-9][A-Za-z0-9_.-]{0,99}`. No other whitespace, CR or separator is allowed. Names are lower-cased, duplicates after lower-casing are refused, and one or two entries are accepted. CI and `runner.sh` MUST both check.
- **FR-302** (repository checks): For every listed repository CI MUST check that it is private, is not a fork, has an `owner.login` equal to `GITHUB_REPOSITORY_OWNER` (case-insensitive) and is not the infra repository.
- **FR-303** (order and slug): The list is ordered by slug, ascending in the `C` locale, in the helper, in `runner.sh` and in the entrypoint, so position equals rotation order. The slug is the lower-cased repository with `/` replaced by `+`, and no log shows one.
- **FR-304** (state): Credentials live in `/state/<slug>/` (`.runner`, `.credentials`, `.credentials_rsaparams`): a root-owned directory (0755) holding three regular files, mode 0400, owner 10001, none a symlink. After `register`, and again in `run` for each slug before its listener starts, the `.runner` `gitHubUrl` MUST name the slug's repository. The container mounts `/state` read-only.
- **FR-305** (one root): There is one install root. `/home/runner/.runner`, `.credentials` and `.credentials_rsaparams` are symlinks to `/run/gh/<name>`, and the entrypoint repoints `/run/gh/<name>` to the current repository's files before each listener starts.
- **FR-306** (rotation): With two repositories the supervisor stops the listener after an idle window of 120 s (a constant) with no `Runner.Worker` child, then starts the next repository's listener. A child counts only when its parent is the listener and its executable is `/home/runner/bin/Runner.Worker`. With one repository there is no rotation. The first repository is chosen with `$RANDOM`. A job running or just finished resets the window.
- **FR-307** (stop): The supervisor checks twice, one second apart, that no Worker child exists, sends SIGTERM, waits up to 30 s, then SIGKILL. The stop race, its outcomes and what the owner does are in plan.md and the quickstart.
- **FR-308** (listener exit): If a listener exits by itself after running at least 60 s or after a Worker was seen, the container MUST exit 1 so Docker restarts it with a fresh tmpfs (002 behaviour, including `reap.sh kill-listener`). If it exits sooner without a Worker, the supervisor MUST mark that repository failing, log its position and the exit code, skip it with a backoff that starts at 60 s and doubles to 30 minutes, and go on with the other. When every repository is backing off, the supervisor waits and retries. It never exits for a start failure.
- **FR-309** (hooks): The 002 hooks, `probe.sh`, `reap.sh` and `clean.sh` keep their behaviour. `reap.sh` MUST keep the supervisor in its ancestor chain. The supervisor empties `_diag` before every listener start.
- **FR-310** (CI tokens): CI MUST mint a registration token for every listed repository on each `vm-setup` run and send them over SSH stdin. For each repository it also sends a flag: `1` when GitHub shows no runner entry with the runner's name (registration is stale or gone), else `0`.
- **FR-311** (registration): `runner.sh` MUST register a repository only when its state is missing, incomplete or inconsistent, or its flag is `1`. It MUST discard the other tokens unused. Tokens never appear in argv, a child environment, a file, fd 3 or a log.
- **FR-312** (migration): A 002 state (`/state/.runner` and its two siblings) MUST be copied into `/state/<slug>/` for the listed repository it names, through a tar pipe between a `--user 10001 --network none` reader and a `--user 0 --cap-drop ALL --cap-add CHOWN --network none` writer. The writer refuses anything but three regular files and removes its staging directory with `rm -rf --`. The 002 files stay in place permanently. An interrupted migration heals on the next run.
- **FR-313** (unlisted state): After health, `/state` directories matching the slug class that are not listed, and leftover staging directories, MUST be removed. The 002 files are never removed.
- **FR-314** (image protocol): The image carries `LABEL io.gh-runner.proto=3`. `runner.sh` MUST check it right after the pull and stop before any change when it differs. `tests/vm-runner.sh` and `smoke.sh` share one fixture of the container's layout flags.
- **FR-315** (footprint): The container runs with `--memory 384m --memory-swap 384m` until Q5 measures `memory.peak` (final cap is peak times 1.2, rounded up to a multiple of 64 MiB), `--oom-score-adj 1000`, `--cpu-shares 128`, `--cpus 1`, `/tmp` tmpfs 32m, `_diag` tmpfs 16m, no `--blkio-weight`. `CONFIG_REV` is 3. The listener's `runtimeconfig.json` (not the environment) sets `System.GC.HeapHardLimit` to 96 MiB.
- **FR-316** (tailscale): `GHR_FW` MUST reject `-i docker0 -d 100.64.0.0/10`, and its IPv6 counterpart `fd7a:115c:a1e0::/48` where ip6tables has a `DOCKER-USER` chain, in both `boot.sh` and `runner.sh`. `BOOT_REV` and `BOOT_REV_EXPECTED` are bumped, and the isolation check tries the tailscale resolver address.
- **FR-317** (health): After a start or replace, `runner.sh` MUST poll up to 120 s, never a fixed sleep, until `docker top` lists a `Runner.Listener`. It MUST print RestartCount, OOMKilled, the cgroup `oom_kill` count and the current and peak memory. CI MUST then poll until at least one listed runner is online, within `N x 120 + 60` s.
- **FR-318** (deadlines): The helper and `runner.sh` MUST keep a `SECONDS` deadline. `runner.sh` skips its optional steps (image prune, journal vacuum, state cleanup, `df`, the memory report) after about 700 s. The 840 s and 900 s command timeouts stay.
- **FR-319** (daily check): A second cron runs the same `vm-setup` job in an online-only mode (no SSH, no token), so a repository whose runner never comes online turns a daily run red.
- **FR-320** (no leaks): No message on fd 3, no helper output other than the wire lines, no CI log line names a repository. CI masks the normalised repositories, each original-case entry of `GH_RUNNER_REPO` and each token before use. Nothing is written to `GITHUB_ENV`, `GITHUB_OUTPUT` or the job summary.
- **FR-321** (test knobs): Scripts read test overrides (`GH_PROC_DIR`, `GH_REAP_SELF`, `GH_CLEAN_WORK`, `GH_CLEAN_TMP`, the rotation constants, `GH_RUNNER_CURL`, `GH_RUNNER_NOW`, `GH_RUNNER_DOCKERFILE`) only when `GH_TEST=1`. Image scripts also need the file `.test-mode` beside them, which the image never contains. Nothing security-relevant comes from the job environment.
- **FR-322** (rollback): Rolling back needs no manual file step: the 002 files exist, the 002 script runs against the state, and the docs give the order: restore a single-value `GH_RUNNER_REPO`, then pin digest `sha256:bd41e87bc94edb93991d1bdf612530c629fbf393d0ce7696272d465f9604dd27`.
- **FR-323** (docs): README and the quickstart state the shared-uid trade-off (R1), the same-writers rule, the PAT setup ("Only select repositories", the listed ones only, at most 90 days), the compromise procedure, manual runner removal and the 14-day removal, and that the owner re-pastes `boot.sh`.
- **FR-324** (host priority): The container flags above are pinned by a test, and the live proof records `memory.peak`, the rotation CPU cost and that a memory-pressure test kills the runner container first.

### Key Entities

- **Slug**: `owner+name`, lower case. Names the state directory.
- **Visit**: one listener run for one repository, ending after the idle window.
- **Backoff table**: in the supervisor, per slug: next allowed start and current delay.

## Acceptance Criteria

"Static" tests are bash scripts in `tests/`. "Smoke" cases run in `images/gh-runner/smoke.sh` in the image workflow (Docker, coreutils). A `tests/image.sh` check proves each smoke case title exists. "Live" checks run after merge (quickstart).

| ID | Covers | Criterion | Test |
|----|--------|-----------|------|
| AC-301 | FR-301 | A single value works as in 002; two work; zero, three, a double space, tab, CR, newline, comma, trailing space, a duplicate in any case, a part starting with `.` or `-` exit 2 with no API call and no stub call after `docker version` | `tests/runner-api.sh`, `tests/vm-runner.sh`: table and a generated-list property |
| AC-302 | FR-302 | Each repository must be private, not a fork, owned by `GITHUB_REPOSITORY_OWNER` (any case), not the infra repository; exit 25, 29, 28, 26 before any token request | `tests/runner-api.sh` |
| AC-303 | FR-303 | `repos` output, `runner.sh` and the entrypoint order agree (sorted by slug, not by repository text); slugs are unique, filename-safe and never printed | `tests/runner-api.sh`, `tests/vm-runner.sh`, `tests/image.sh`: table where text order and slug order differ, property |
| AC-304 | FR-304 | `run` refuses a state with a symlink, a missing file, a wrong mode or owner, or a `gitHubUrl` that names another repository; `register` checks the URL; `/state` is mounted `:ro` in the argv | `smoke.sh` `state-checks`, `tests/vm-runner.sh` argv |
| AC-305 | FR-305, FR-306 | The credential chain works with the real binary (`--version` through `/home/runner/.runner`, `/run/gh`, `/state/<slug>`); a second repointing switches repositories | `smoke.sh` `credential-chain` |
| AC-306 | FR-306 | The supervisor rotates after the idle window with a stub listener, keeps a listener that has a real Worker child, ignores a process named `Runner.Worker` that is not the listener's child, resets the window after a job, never rotates with one repository, starts at a random repository | `smoke.sh` `rotation`, `tests/image.sh` (window logic with fake `/proc`) |
| AC-307 | FR-308 | A fast failure backs off and skips; the other repository is served; all failing means wait, not exit; the delay doubles to a cap; a slow exit or one after a Worker exits the container with 1 | `smoke.sh` `fast-failure`, `slow-exit` |
| AC-308 | FR-307 | The real `Runner.Listener` offline, started as the supervisor starts it, stops on SIGTERM within 30 s with the shutdown trace; the result for SIGINT is recorded | `smoke.sh` `graceful-stop` |
| AC-309 | FR-309 | `reap.sh` run from a hook keeps the supervisor, the Listener and PID 1 and kills strays, with the supervisor in the chain | `tests/image.sh` fake tree; `smoke.sh` |
| AC-310 | FR-309 | `_diag` is empty at every listener start; it never fills over many rotations | `smoke.sh` `diag-wipe` |
| AC-311 | FR-310, FR-311 | `token` prints exactly two lines (tokens, flags), field `i` of each belongs to repository `i`; `runner.sh` registers exactly the repositories with missing or inconsistent state or flag 1, one stdin per container, none otherwise | `tests/runner-api.sh`, `tests/vm-runner.sh`, I3 and I4 properties |
| AC-312 | FR-312 | A 002 state is copied into the slug directory by the tar pipe, the 002 files stay, a second run changes nothing, a half-done migration heals, a symlink or extra file in the tar is refused | `smoke.sh` `migrate`, `tests/vm-runner.sh` step order |
| AC-313 | FR-313 | After health only unlisted slug-class directories and staging leftovers are removed, never the 002 files; nothing is removed when an earlier step failed | `tests/vm-runner.sh` |
| AC-314 | FR-314 | `runner.sh` checks the proto label right after the pull and exits before volumes when it differs; the layout fixture is read by both suites and equals `runner.sh`'s argv | `tests/vm-runner.sh`, `smoke.sh` |
| AC-315 | FR-315, FR-324 | The `docker run` argv holds `--memory 384m --memory-swap 384m --oom-score-adj 1000 --cpu-shares 128 --cpus 1`, the 32m and 16m tmpfs, `/run/gh`, the repos label and `run <slugs>`, `CONFIG_REV` 3, no `--blkio-weight`; the listener runtimeconfig holds the heap limit and the Worker's does not | `tests/vm-runner.sh` I8, `smoke.sh` `heap-limit` |
| AC-316 | FR-316 | Both scripts hold the same rules, in order, including the tailscale reject and the conditional IPv6 rule; revs bumped; the isolation script tries the tailscale resolver address | `tests/vm-runner.sh` |
| AC-317 | FR-317 | The health step polls and returns as soon as a Listener shows; fails and rolls back after 120 s; prints RestartCount, OOMKilled, oom_kill, memory; `online` passes on the first online repository within the budget and exits 24 after it | `tests/vm-runner.sh`, `tests/runner-api.sh` |
| AC-318 | FR-318 | Helper deadline; `runner.sh` skips each optional step after 700 s and still prints `ok` | `tests/vm-runner.sh`, `tests/runner-api.sh` with a stubbed clock |
| AC-319 | FR-319 | `ci.yml` has two crons (weekly, daily), `vm-setup` runs the daily one online-only with no SSH and no token, the weekly one in full; the guard text is exact | `tests/vm-setup.sh`, `tests/repo.sh` |
| AC-320 | FR-320 | No output channel holds a name or a token; masks cover normalised, original-case and token values before first use; no `GITHUB_ENV`, `GITHUB_OUTPUT` or summary write | `tests/vm-runner.sh`, `tests/runner-api.sh`, `tests/vm-setup.sh` |
| AC-321 | FR-323 | README and quickstart carry the required statements | `tests/repo.sh` text check |
| AC-322 | FR-322, FR-312 | The frozen 002 script, run against the 003 state with stubs, replaces the container, finds `/state/.runner` and registers nothing when the runner is online; the docs name the digest and the order | `tests/vm-runner.sh` `rollback-002`, `tests/repo.sh` |
| AC-323 | FR-306 | Live: two repositories, a job in each, both run; a queued job in the offline repository starts within about 4.5 minutes | Live Q1 to Q4 |
| AC-324 | FR-315, FR-324 | Live: `memory.peak`, rotation CPU, the oom-first behaviour recorded | Live Q5 |
| AC-325 | FR-321 | Test knobs are ignored without `GH_TEST=1`, and in the image without `.test-mode`; no workflow sets `GH_TEST`; the Dockerfile does not copy `.test-mode` | `tests/image.sh`, `tests/repo.sh`, `smoke.sh` |
| AC-326 | all | Every 002 behaviour test still passes | `tests/vm-runner.sh` existing cases |

## Success Criteria

- With two repositories listed, a `vm-setup` run ends with at least one runner online and a queued job in the other repository runs within about 4.5 minutes.
- A second run on a converged VM prints `unchanged` for every step.
- Container memory peak is below the cap with room (Q5), and the runner container is the first thing the kernel kills.

## Out of Scope

- One container per repository, an organisation-level runner, ephemeral runners, parallel jobs across repositories.
- More than two repositories.
- Isolating the repositories from each other (R1).
- Deregistering a removed repository through the API.
- A process manager, per-repository fair queueing, a scheduler.
- Changing the base image, the swap file or the boot-hook mechanism (only its rules and rev).
