# Tasks: A small GitHub Actions self-hosted runner on the free-tier GCP VM

**Input**: [plan.md](./plan.md), [spec.md](./spec.md), [research.md](./research.md), [quickstart.md](./quickstart.md), and the two reviews [devops-assessment.md](./devops-assessment.md) and [security-assessment.md](./security-assessment.md), whose blockers plan.md "Assessments from the lead" maps to the steps below.

**Tests**: Requested. Constitution Principle V maps every acceptance criterion (AC-xxx in spec.md) to a test. Inside every phase the test task comes before the code task it checks (critic M6). Plan steps S1 to S9 are the pull requests and owner sessions; each task names its step. PR1a is T006 and T007, PR1b is T008 to T011 (T012 is the owner step after it merges), PR2 is T013 to T023 (opened only when all of them are done), PR3 is T029.

## Format: `[ID] [P?] [Story] [OWNER?] Description`

- **[P]**: can run in parallel (different files, no open dependency).
- **[Story]**: US1 to US7 from spec.md.
- **[OWNER]**: only the owner can do it by hand (GitHub settings, Bitwarden, the VM, live checks). An agent never marks these done; the owner reports the result and an agent writes it back into the docs.
- **Agent tasks** have no marker.

## Rules that apply to every task

- Principle VI: no secret, token, PAT, private IP, personal email or real identifier (project ID, VM name, zone, runner repository name) in any file, test, fixture, commit message or PR text. Use `<owner>/<repo>`-style placeholders. The three RFC 1918 block literals are allow-listed only in the two VM scripts (T007).
- The dev machine has 1 GB: no Docker, builds or test runs there. Agents check with `bash -n`; the `test` job and the image workflow run the suites in CI.
- Tests use bash builtins only (dilu-runner has no `grep`, `sed`, `mktemp`, `rm`, `tee` or other coreutils). Stub external commands with exported shell functions, as `tests/bootstrap.sh` and `tests/vm-setup.sh` do.
- VM scripts follow `scripts/vm/setup.sh`: only comments, `main() { ... }` and a last line `main "$@"` at the top level; each step checks state and prints `changed` or `unchanged`.
- Prose: no em dashes, no filler. Commits end with the Co-Authored-By line the repository uses.

## Phase 1: Setup and decisions (owner)

- [ ] T001 [OWNER] Create the fine-grained PAT limited to the runner repository with Administration read and write only, valid 90 days, expiry noted in Bitwarden and a calendar (quickstart step 1). Plan S6.
- [ ] T002 [OWNER] [P] Add `GH_RUNNER_PAT` and `GH_RUNNER_REPO` to Bitwarden and give the CI machine account read on them (quickstart step 2). Plan S6.
- [ ] T003 [OWNER] [P] Run the VM checks and the CI curl check (quickstart steps 3 and 4): tools including `fallocate`; `DOCKER-USER` and its survival of a Docker restart; the U15 command (the seven rules, then `getent hosts` from a container); the U6 command (dilu-runner's private curl as uid 1001 reaching the GitHub API); a `fallocate` swap file; journal location; cgroup version; the `unless-stopped` restart behaviour at `dockerd` start (U-L); startup-script ordering; IPv4-only; disk speed; the VM's service account and the CI deploy account's metadata rights. An agent writes the answers into the "Unverified items" table of `research.md` (U1, U2, U2b, U3, U4, U6, U15, U-H, U-I, U-J, U-L) and the service-account result into `specs/001-ci-vm-iap/research.md` with placeholders. A missing `DOCKER-USER` chain stops the feature at the firewall design. Plan S6.
- [ ] T004 [OWNER] Early decision task, merged from the old T004 and T037: answer or accept the defaults of the open questions in spec.md (2 boot hook, 3 curl path, 4 package visibility, 7 required reviewer on `vm`, 8 reminder channel; 1, 5, 6 and 9 are settled). An agent records each answer in the Clarifications section before T006 starts.
- [ ] T005 [OWNER] [P] Move `BWS_ACCESS_TOKEN` into the `vm` environment (deployment branches `main`), delete the repository-level secret, confirm the repository secret list is empty (quickstart step 9), and set fork approval here and the settings in the runner repository (steps 10 and 11). Must be done before the first live run (T024). Covers: FR-027, AC-028, security B1, devops B4.

## Phase 2: Foundational (blocks every story)

**Goal**: the rules exist and are enforced before any image workflow or script lands. Plan S1.

- [x] T006 Amend `.specify/memory/constitution.md` to 1.3.0 per plan "Proposed amendment": the image-job exception in Principle I (SHA pins, `persist-credentials: false`, no cache, publish from `main` only), the `GITHUB_TOKEN` sentence in Principle II, version and `Last Amended`; update the `CLAUDE.md` and `README.md` sentences that say "every CI job runs in dilu-runner" to name the exception. Covers: FR-019. Test: `tests/public.sh` green.
- [x] T007 Extend `tests/repo.sh` and `tests/public.sh` (same pull request as T006; tests first, no production file changes): image jobs `build` and `publish` allowed without a container only in `.github/workflows/runner-image.yml`, with the publish guard (`if` and `push: branches: [main]`), `persist-credentials: false`, `github.token` only on the login `password:` line of `publish`, no `secrets.` context, no cache key; every `self-hosted` job has `timeout-minutes` of 20 or less and no `pull_request` trigger in its workflow; `public.sh` allows the three RFC 1918 block literals only in `scripts/vm/runner.sh` and `scripts/vm/boot.sh`. Add fixtures that pass a good file and fail each violation by tag, a host address in those ranges and the blocks in another file; keep every existing fixture passing and `vm_jobs` at one. Covers: AC-014, AC-025, FR-026, FR-029 (timeout rule), invariants I1, I2, I14, I19.

**Checkpoint**: `main` has constitution 1.3.0 and a `repo.sh` and `public.sh` that know the image jobs and the firewall literals.

## Phase 3: User Story 6 - The image is built and published from this repository (P2, built first because the script needs a digest)

**Goal**: a tested image on ghcr.io, a digest to pin. **Independent test**: `tests/image.sh` plus the image workflow's smoke step on a pull request and on `main`. Plan S2, S3, S7.

- [x] T008 [P] [US6] Write `tests/image.sh` with fixtures: both `FROM` lines carry `@sha256:` and 64 hex digits, the tarball `ADD` carries `--checksum=sha256:` and 64 hex digits, the final `USER` is numeric and not 0, and `.github/dependabot.yml` names the `github-actions` ecosystem at `/` and no `docker` ecosystem. Nothing else about the image is text-tested (critic M11b). Covers: AC-015, AC-029, I12.
- [x] T009 [P] [US6] Write `images/gh-runner/Dockerfile`, `entrypoint.sh`, `probe.sh`, `clean.sh`, `hooks/job-started.sh` and `hooks/job-completed.sh` per the plan contract. First settle U-B with one scratch registration (symlinks removed, real files written, three files copied to a volume, run layout started with `:ro`) and record it in `research.md`. Resolve the base image digest with `wget` against the registry API (the planning machine has no `curl`). Take the runner version and checksum from the release notes (v2.339.1 and `54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f` were cross-checked against a streamed download on 2026-12-27; re-check if the version changed and write both in the PR). Covers: FR-007, FR-009, FR-014, FR-016 (probe), FR-025, AC-005 (image half), AC-010, AC-027.
- [x] T010 [US6] Write `.github/workflows/runner-image.yml` per the plan: `build` on pull requests, `publish` from `main` only, one build that is smoke-tested and then pushed, the full smoke step (tree and files, fail-closed `run` mode, bad modes, read-only layout, both hooks against a fake `_work` tree and a stray process), size ceilings, digest and sizes in `$GITHUB_STEP_SUMMARY`, no cache. Resolve each action's commit SHA from its release page. Depends on T009. Covers: FR-010, FR-026, AC-014, AC-016, AC-025, AC-027 (smoke half).
- [x] T011 [P] [US6] Write `.github/dependabot.yml` (three lines, flow style, `github-actions` at `/`, weekly). Covers: FR-029, AC-029.
- [ ] T012 [OWNER] [US6] After the first `publish` run on `main`, make the ghcr package public, limit its Actions access to this repository, confirm no `write:packages` personal token exists, and run Q0 from the VM (quickstart step 6). An agent then writes the digest, the measured compressed and unpacked sizes and the tightened size ceilings (measured plus 10 percent, with the reason) into `research.md`, the workflow and the plan budgets. Plan S6, S7. Covers: AC-016.

**Checkpoint**: a public image and its digest exist; a pull request that edits the image publishes nothing; only `main` publishes; the smoke test has run the hooks.

## Phase 4: User Story 5 - No credential reaches the VM's disk or a public log (P1)

**Goal**: CI checks the repository, asks GitHub whether the runner is online, fetches a token only when it is not, and never prints a value. **Independent test**: `tests/runner-api.sh` against a stub curl. Plan S4.

- [x] T013 [P] [US5] Write `tests/runner-api.sh`: stub curl as an exported function through `GH_RUNNER_CURL`; cases for online (empty token, no POST), offline (POST, token on stdout), 401, 403, 404, 500 (exit 20, 21, 22), body without `token` (23), a public repository (25) and the infra repository (26) before any list or token call, a poll that never goes online (24, bounded polls, pause by `read -t`), the version check on a scheduled event with the stub clock (`GH_RUNNER_NOW`): the oldest release newer than the pin at 46 days exits 27 after the token line, at exactly 45 days exits 0, the pin newest exits 0, the pin missing from the 10 listed uses the oldest listed, drafts and prereleases skipped, no version check on a `push` event; whitespace variations in the JSON; bad inputs (space, newline, `..`, quote, 101 characters, empty; a PAT with a quote or newline, outside the charset, 256 characters) exit 2 before any call; the stub records that the PAT arrived only on the stdin config, never in argv, never on the releases call, and that the curl flags include `--proto =https` and `--noproxy` and exclude `-L`, `-v`, `--trace`; no case prints a response body or header; a stub that echoes the PAT in a header proves nothing leaves on stdout or stderr. Covers: AC-012, AC-013, AC-023 (helper half), AC-024, I10, I11, I13, I16.
- [x] T014 [US5] Write `scripts/ci/gh-runner-api.sh` (`token` and `online` modes, the version check, exit codes, messages) per the plan interface. Bash builtins only (no `cat`, `date`, `sleep`); PAT through `-K -` after the charset check; `--max-time 20 --retry 2`; body captured into a variable; whitespace-tolerant regexes; timestamps parsed with bash arithmetic. Covers: FR-006, FR-008, FR-021, FR-023, FR-024, AC-012, AC-013, AC-023, AC-024.

**Checkpoint**: the helper passes its tests; it is not yet called by any workflow.

## Phase 5: Runner script, boot hook and job wiring (US1 to US4, one PR)

**Goal**: everything a live run needs, tests first. **Independent test**: `tests/vm-runner.sh` with the full stub list, `tests/repo.sh` and `tests/vm-setup.sh` on the workflow text. Plan S5, S8.

- [x] T015 [US1] Write the harness and the first part of `tests/vm-runner.sh`, adapted from `tests/vm-setup.sh`: copy the script text with the lock, log, swap, state and swappiness paths replaced by scratch paths; exported stubs for `docker`, `iptables`, `swapon`, `mkswap`, `fallocate`, `dd`, `journalctl`, `flock`, `timeout`, `sleep`, `df`, `chmod`, `mkdir`, `mv`, `getent` that log argv (and stdin for `docker`); an injectable clock; structure rules (wrapper, top level, `umask 077`, lock and exit 75 through a `flock` stub that returns 1, log truncation, fd 3 line, `vm-runner:` prefix, ERR trap, `set -euo pipefail`, no `set -x`, no `printenv`, no `curl`, `wget`, `https://`), truncated copies fail `bash -n`, size under 64 KB; the image reference form (I9); Docker-first order; input validation (I4); the first run (each create once, in order); the token only on stdin (I3). Real kernel locking is not tested here (Q2 proves it). Covers: FR-018 (builtins and stubs only), AC-001, AC-002, AC-004, AC-005, AC-006, I3, I4, I7, I9, I15.
- [x] T016 [US2] Extend `tests/vm-runner.sh`: an all-present run prints `unchanged` for every changing step and issues no create or replace call (I5, I6); a drifted digest, a drifted `io.gh-runner.rev` label and a drifted restart policy (from `docker inspect`) each replace the container once with the stop-rename-run-remove order (I20); a matching stopped container is only started; a replacement that fails after the old container stopped restores it (rename back, start) and prints the failure; a running job delays replacement and then exits 75; an empty token with no registration fails with its message; `vm-runner.log` over 1 MiB is truncated; the `boot` step warns on a rev mismatch and never fails; `boot.sh` from a copy with scratch paths and a small wait limit prints `vm-boot: rev <n>` first, installs the rules before any `docker start`, never starts the container and exits 0 when the chain never appears, and makes no network call (I18). Covers: AC-003, AC-009, AC-021, I5, I6, I18, I20.
- [x] T017 [US3] Extend `tests/vm-runner.sh`: the runner container argv has every flag in plan "Container flags" with the planned values (`--memory 256m --memory-swap 512m`, `--cpus 1`, `--restart unless-stopped`, `--read-only`, the two tmpfs mounts, `HOME` under `_work`, `:ro` state) and none of the forbidden ones (mutation fixtures for each, including any `--network` flag and another restart policy, I8); swap uses `fallocate` and retries once with `dd` when `swapon` rejects the file; a failing `swapon` prints `swap skipped` and the run ends `ok`; the low-disk path skips swap; the journal vacuum runs every time and prints `unchanged` on `freed 0B`; the pull runs under `timeout 420`. Covers: AC-007, AC-008, I8.
- [x] T018 [US4] Extend `tests/vm-runner.sh`: the seven rules are checked with `iptables -C` and inserted whole, in order, only when one is missing, with the exact text; the rule text in `runner.sh` equals the one in `boot.sh`; a missing `iptables` or chain fails the run and does not start the container; the `isolation` step fails the run with the failing check named for each of: uid 0, socket present, metadata connect not refused at once, DNS not resolving, a global IPv6 address, the IPv6 metadata address connecting (stub `docker exec`); registration uses `--user 0`, `RUNNER_ALLOW_RUNASROOT`, `--cap-drop ALL --cap-add CHOWN` and the stdin protocol in the one-shot container only, and the run container's state mount is `:ro`. Covers: AC-009, AC-026, AC-027 (argv half), FR-015, FR-016, FR-025, FR-028.
- [x] T019 [US1] Write `scripts/vm/runner.sh` with EVERY step of the plan table (docker, input, swap, sysctl, firewall, boot, journal, image, volumes, register, container with the stop-rename-run-remove replacement, the restart-policy comparison and the restoring ERR trap, isolation, health, prune, df), the seven firewall rules, the registration container, `CONFIG_REV` and `BOOT_REV_EXPECTED`, and every container flag of plan "Container flags", so the first live run is never unprotected. Make T015 to T018 pass. The image constant uses the digest from T012. Covers: FR-001, FR-002, FR-003, FR-004, FR-005, FR-011 (non-ephemeral registration), FR-012, FR-013, FR-015, FR-016, FR-017 (VM tools only), FR-028.
- [x] T020 [US2] Write `scripts/vm/boot.sh` (`BOOT_REV`, `vm-boot: rev` first, wait for Docker and `DOCKER-USER`, install the seven rules whole, activate swap, write swappiness, `docker start gh-runner` only after the rules are confirmed, one output line per outcome, always exit 0, path and wait constants as plain variables for the test seam). Make T016 pass. Covers: FR-005, AC-009, AC-021, AC-026.
- [x] T021 [US1] Write the workflow-text rules first in `tests/repo.sh` and `tests/vm-setup.sh` (`vm-setup` guard exactly `(github.event_name == 'push' || github.event_name == 'schedule') && github.ref == 'refs/heads/main'`; exactly one weekly cron under `schedule:`; no `workflow_dispatch`; two steps; exact `DILU_KEYS`; the PAT unset before the first `dilu-gcp-ssh`; mask line before any `dilu-gcp-ssh`; no `tok`, `pat` or `GH_RUNNER_PAT` inside a `--command` string; quoted values; no `${{` in `run:`; the job-text checks accept the new run block and keep the first command exact), with fixtures that fail each. Covers: AC-011, AC-012, AC-023 (workflow half), I17, I21.
- [x] T022 [US1] Change `.github/workflows/ci.yml` to match T021: weekly `schedule:`, the new `if`, `DILU_KEYS`, the run block of plan "CI step" (PAT copied and unset, `token` call first with the deferred exit 27, both sessions, the `online` poll, the final `exit`). Update `README.md` (layout lines for every new file, how the runner works, the two Bitwarden keys, the labels to use, the image bump, the weekly schedule and the 60-day auto-disable note, the one-time owner steps, "the runner is not a sandbox"). Covers: FR-006, FR-019, FR-020, FR-021, FR-023, AC-011.
- [ ] T023 Final pass before PR2 opens: `bash -n` on every `*.sh` in the diff, each AC row against its test (tasks map below), and every blocker row in plan "Assessments from the lead" against its step. Open PR2 only if T013 to T022 are all done.

**Checkpoint**: a green PR2 holds the helper, the script, the boot hook, the job wiring and all their tests.

## Phase 6: Live proof (owner, after PR2 merges)

- [ ] T024 [OWNER] [US1] After T005, merge PR2 and run live check Q1 (runner `online`, job passes, log clean, repository secret list empty). An agent writes the result and measured durations into plan.md S8 "Constraints". This is the MVP.
- [ ] T025 [OWNER] [US2] Paste `boot.sh` into the `startup-script` key (quickstart step 8), then run Q2 (two re-runs, and two overlapping runs to prove the kernel lock), Q3 (reboot with and without the hook; compare `BOOT_REV`), Q7 (forced re-registration), Q9 (the scheduled run heals and reminds) and Q11 (kill the listener: it comes back and the rules are unchanged). An agent writes results back and refutes or confirms U-L and U-M. Covers: AC-003, AC-018, AC-021, AC-022, AC-023, AC-030.
- [ ] T026 [OWNER] [US3] Run Q4 (workspace and disk) and Q5b (idle and in-job memory, host reserve). An agent records the measured numbers, applies the limit rule of research D7, and refutes or confirms U3, U4, U7, U-I in `research.md`; if a budget is missed, an agent proposes new limits and the owner decides. Covers: SC-003, SC-005, AC-019.
- [ ] T027 [OWNER] [US4] Run Q5 (id, socket, sudo, metadata and host connects, DNS, install-tree write, memory bomb) as a workflow in the runner repository, and Q10 from a throwaway container. An agent writes the result back and keeps the workflow text out of this repository (it names the runner repository). Covers: AC-007, AC-020, AC-026, AC-027, SC-007.
- [ ] T028 [OWNER] [US7] Run Q6 (PAT rotation, including a run with a revoked PAT that fails with the PAT message and leaves the runner working), then Q8 (removal) on a scratch runner name if the owner wants to keep the real one. An agent corrects `quickstart.md` where a step needed fixing. Covers: FR-020, AC-022.

## Phase 7: Polish and cross-cutting

- [ ] T029 Update `research.md` "Unverified items": mark each U-number as confirmed, refuted or still open, with the command and date; update plan.md risks R10 to R12 if a check changed them; record the confirmed measurements. Merge as PR3.
- [ ] T030 [P] Run the security review skill over the final diff (PAT paths, token handling, flags, hooks, workflow permissions, firewall rules, the scheduled trigger) and fix findings; confirm `tests/public.sh` is green, no commit or PR text contains the runner repository name, no unchecked box remains in `checklists/requirements.md`, and FR-022 holds (no real identifier in any tracked file).

## Dependencies and order

- Phase 1 owner tasks run in parallel with Phase 2, except T004 (before T006) and T005 (before T024). T003 can stop the feature.
- Phase 2: T006 and T007 are one pull request (PR1a); T007 is tests only.
- Phase 3 needs Phase 2. T008, T009, T011 run in parallel; T010 needs T009. T012 needs a `publish` run (PR1b merged).
- Phase 4 has no dependency on Phase 3: T013 and T014 can start at once.
- Phase 5 needs T012 (digest) for the pinned constant, T014 and T002. Order inside it: tests T015 to T018, code T019 and T020, workflow rules T021, workflow T022, pass T023. T016 needs the `boot.sh` text of T020 only for the second half; write the test first, then the code. PR2 opens after T023.
- Phase 6 owner tasks need PR2 merged; T025 to T028 are independent sessions after T024.
- Phase 7 last.

## Parallel examples

- Agent batch A, after T006: T008, T009, T011, T013 (different files).
- Owner batch, at the start: T001 to T003, T005 together; T004 before T006.
- After PR2 is live: T025 to T028 are independent owner sessions.

## Test and acceptance map

| AC | Task that builds it | Test |
|----|--------------------|------|
| AC-001, AC-002, AC-004, AC-006 | T019 | `tests/vm-runner.sh` (T015) |
| AC-003 | T019 | `tests/vm-runner.sh` (T016); T025 live (Q2) |
| AC-005 | T009, T019 | `tests/vm-runner.sh` (T015), image smoke step (T010) |
| AC-007 | T019 | `tests/vm-runner.sh` (T017); T027 live (Q5) |
| AC-008 | T019 | `tests/vm-runner.sh` (T017) |
| AC-009, AC-026 | T019, T020 | `tests/vm-runner.sh` (T016, T018); T025, T027 live (Q3, Q10) |
| AC-010 | T009 | image smoke step (T010); T025 and T027 live (Q3, Q5) |
| AC-011 | T022 | `tests/repo.sh`, `tests/vm-setup.sh` (T021) |
| AC-012, AC-013 | T014, T022 | `tests/runner-api.sh` (T013), `tests/repo.sh` (T021) |
| AC-014, AC-025 | T010 | `tests/repo.sh` (T007) |
| AC-015 | T009 | `tests/image.sh` (T008) |
| AC-016 | T010 | image workflow smoke and size steps (T012 records) |
| AC-017 | all | `tests/public.sh` (existing, T007) |
| AC-018, AC-021, AC-022 | T019, T020 | T025, T028 live (Q2, Q3, Q6 to Q8) |
| AC-019 | T009 | T026 live (Q4) |
| AC-020 | T019 | T027 live (Q5, Q10) |
| AC-023 | T014, T022 | `tests/runner-api.sh` (T013), `tests/repo.sh` (T021); T025 live (Q9) |
| AC-024 | T014 | `tests/runner-api.sh` (T013) |
| AC-027 | T009, T019 | `tests/vm-runner.sh` (T018), image smoke step (T010); T027 live (Q5) |
| AC-028 | T005 | Owner check (quickstart step 9, Q1) |
| AC-029 | T011 | `tests/image.sh` (T008) |
| AC-030 | T019 | T025 live (Q11) |

## Implementation strategy

MVP is Phase 2 to Phase 5 plus the first live run (T024): the rules, the published image, the CI helper, then the script, the boot hook and the job with one working run. Everything a live run needs, including the limits, the firewall rules, the isolation check and the restart policy, is built in T019 and tested before the first live run; Phase 6 only proves it. Tests come before code in every phase. The owner moves `BWS_ACCESS_TOKEN` (T005) before the first live run. Merge each PR only on green CI. Keep the pull requests small: PR1a (T006, T007), PR1b (T008 to T011), PR2 (T013 to T023), PR3 (T029).

## Test-first map (written before any code; each test names its AC in the case title)

Tests fail now because the code is missing or lacks the behaviour. The engineer makes them pass task by task; none is skipped or marked, so a red `test` job is the to-do list.

| AC | File | Case titles carry the tag | Needs live or CI smoke |
|----|------|---------------------------|------------------------|
| AC-001, AC-002, AC-004 | `tests/vm-runner.sh` | structure, truncation, image form, docker first, flock 75, log truncation | no |
| AC-003, AC-009 | `tests/vm-runner.sh` | first run order, converged run, drift, restore, busy, firewall, boot step | Q2 for the kernel lock |
| AC-005, AC-006 | `tests/vm-runner.sh` | token on stdin only, bad input | no |
| AC-007, AC-008, AC-026, AC-027 (argv) | `tests/vm-runner.sh` | argv checker and mutations, swap, sysctl, rules, isolation text | isolation per-check naming needs Q5, Q10 |
| AC-021 | `tests/vm-runner.sh` | `boot.sh` order, chain wait, swap, no network | Q3 (reboot) |
| AC-012, AC-013, AC-024 | `tests/runner-api.sh` | status map, flags, PAT on stdin, input, poll, private and infra checks | no |
| AC-023 (helper) | `tests/runner-api.sh` | version check, 45-day boundary, property | Q9 |
| AC-011, AC-012, AC-023 (workflow) | `tests/repo.sh`, `tests/vm-setup.sh` | guard, cron, dispatch, run block, `DILU_KEYS` | no |
| AC-014, AC-025 | `tests/repo.sh` | image jobs, publish guard, `persist-credentials`, cache, `github.token` | smoke step |
| AC-015, AC-029 | `tests/image.sh` | pins, `USER`, `RUNNER_VERSION`, Dependabot, entrypoint refusals | smoke step |
| AC-017 | `tests/public.sh` | firewall block allow-list fixtures | no |
| AC-010, AC-016, AC-018 to AC-022, AC-028, AC-030 | none | live or image smoke only | yes |
