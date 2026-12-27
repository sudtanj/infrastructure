# Tasks: A small GitHub Actions self-hosted runner on the free-tier GCP VM

**Input**: [plan.md](./plan.md), [spec.md](./spec.md), [research.md](./research.md), [quickstart.md](./quickstart.md)

**Tests**: Requested. Constitution Principle V maps every acceptance criterion (AC-xxx in spec.md) to a test. Test tasks come before the code they check.

**Organization**: grouped by user story. Plan steps S1 to S9 are the pull requests and owner sessions; each task names its step.

## Format: `[ID] [P?] [Story] [OWNER?] Description`

- **[P]**: can run in parallel (different files, no open dependency).
- **[Story]**: US1 to US7 from spec.md.
- **[OWNER]**: only the owner can do it by hand (GitHub settings, Bitwarden, the VM, live checks). An agent never marks these done; the owner reports the result and an agent writes it back into the docs.
- **Agent tasks** have no marker.

## Rules that apply to every task

- Principle VI: no secret, token, PAT, private IP, personal email or real identifier (project ID, VM name, zone, runner repository name) in any file, test, fixture, commit message or PR text. Use `<owner>/<repo>`-style placeholders.
- The dev machine has 1 GB: no Docker, builds or test runs there. Agents check with `bash -n`; the `test` job and the image workflow run the suites in CI.
- Tests use bash builtins only (dilu-runner has no `grep`, `sed`, `mktemp`, `rm`, `tee` or other coreutils). Stub external commands with exported shell functions, as `tests/bootstrap.sh` and `tests/vm-setup.sh` do.
- VM scripts follow `scripts/vm/setup.sh`: only comments, `main() { ... }` and a last line `main "$@"` at the top level; each step checks state and prints `changed` or `unchanged`.
- Prose: no em dashes, no filler. Commits end with the Co-Authored-By line the repository uses.

## Phase 1: Setup (owner)

- [ ] T001 [OWNER] Create the fine-grained PAT limited to the runner repository with Administration read and write only (quickstart step 1). Plan S6.
- [ ] T002 [OWNER] [P] Add `GH_RUNNER_PAT` and `GH_RUNNER_REPO` to Bitwarden and give the CI machine account read on them (quickstart step 2). Plan S6.
- [ ] T003 [OWNER] [P] Run the pre-checks on the VM: tools present, `DOCKER-USER` chain, `swapon`, journal location, Docker swap-limit support (quickstart step 3). An agent writes the answers into the "Unverified items" table of `research.md` (U1, U2, U3, U4). A missing `DOCKER-USER` chain stops the feature at the metadata design. Plan S6.
- [ ] T004 [OWNER] [P] Answer or accept the defaults of the six open questions in spec.md "Open questions for the owner". An agent records each answer in the Clarifications section.

## Phase 2: Foundational (blocks every story)

**Goal**: the rules exist and are enforced before any image workflow or script lands. Plan S1.

- [ ] T005 Amend `.specify/memory/constitution.md` to 1.3.0 per plan "Proposed amendment": the image-job exception in Principle I, the `GITHUB_TOKEN` sentence in Principle II, version and `Last Amended`. Covers: FR-019.
- [ ] T006 Extend `tests/repo.sh` (same pull request as T005): image jobs `build` and `publish` allowed without a container only in `.github/workflows/runner-image.yml`; rules from plan S1 (permissions, `github.token` only on the login `password:` line of `publish`, no `secrets.` context, SHA pins, no Bitwarden or `dilu-env` in image jobs); add fixtures that pass a good file and fail each violation by tag; keep every existing fixture passing and `vm_jobs` at one. Covers: AC-011 (partly), AC-014, invariants I1, I2.
- [ ] T007 [P] Update `CLAUDE.md` and `README.md` sentences that say "every CI job runs in dilu-runner" to name the exception. Covers: FR-019. Test: `tests/public.sh` green.
- [ ] T008 Open pull request PR1a for T005 to T007. Description restates Principle VI.

**Checkpoint**: `main` has constitution 1.3.0 and a `repo.sh` that knows the image jobs.

## Phase 3: User Story 6 - The image is built and published from this repository (P2, built first because the script needs a digest)

**Goal**: a tested image on ghcr.io, a digest to pin. **Independent test**: `tests/image.sh` plus the image workflow on a pull request and on `main`. Plan S2, S3, S7.

- [ ] T009 [P] [US6] Write `tests/image.sh`: text rules with mutation fixtures for the Dockerfile (base by `@sha256:`, `ADD --checksum=sha256:`, `--no-install-recommends`, numeric non-zero `USER`, the six `ENV` values, no `sudo` or Docker CLI package, setuid strip line, `ARG RUNNER_VERSION` adjacent to the checksum), the entrypoint (metadata probe before `exec ./run.sh`, token via `read -r`, no token in argv, `ACTIONS_RUNNER_INPUT_TOKEN` not echoed), the hooks (every `rm` target starts with a fixed absolute path, completion hook never fails the job), and the workflow (path filters, per-job permissions, SHA pins, `provenance: false`, smoke step, size ceilings, digest in the summary). Covers: AC-010 (text half), AC-014, AC-015, I12, I13.
- [ ] T010 [P] [US6] Write `images/gh-runner/Dockerfile` per the plan contract. Resolve the base image digest with `wget` against the registry API (the planning machine has no `curl`). Take the runner version and checksum from the release notes (v2.339.1 and `54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f` were checked on 2026-12-27; re-check if the version changed). Covers: FR-009, AC-015.
- [ ] T011 [P] [US6] Write `images/gh-runner/entrypoint.sh` (modes `register` and `run`) and `images/gh-runner/hooks/job-started.sh`, `job-completed.sh` per the plan contract. Covers: FR-007, FR-014, FR-016 (guard), AC-005 (image half), AC-010.
- [ ] T012 [US6] Write `.github/workflows/runner-image.yml` per the plan: `build` on pull requests, `publish` on `main`, smoke test, size ceilings, digest and sizes in `$GITHUB_STEP_SUMMARY`. Resolve each action's commit SHA from its release page. Depends on T009 to T011 for the smoke test paths. Covers: FR-010, AC-014, AC-016.
- [ ] T013 [US6] Open pull request PR1b for T009 to T012 (merge after PR1a). The `build` job on this PR is the first proof the image builds; fix U9, U10 and U13 findings here. Plan S2, S3.
- [ ] T014 [OWNER] [US6] After the first `publish` run on `main`, make the ghcr package public (quickstart step 5) and run Q0 from the VM. Plan S6, S7.
- [ ] T015 [US6] Write the digest, measured compressed and unpacked sizes into `research.md` (D1 and D7 tables), tighten the size ceilings in `images/gh-runner` workflow and `tests/image.sh` to the measured values plus 10 percent, and record the reason. Plan S7.

**Checkpoint**: a public image and its digest exist; a pull request that edits the image publishes nothing.

## Phase 4: User Story 5 - No credential reaches the VM's disk or a public log (P1)

**Goal**: CI asks GitHub whether the runner is online, fetches a token only when it is not, and never prints a value. **Independent test**: `tests/runner-api.sh` against a stub curl. Plan S4.

- [ ] T016 [P] [US5] Write `tests/runner-api.sh`: stub curl as an exported function through `GH_RUNNER_CURL`; cases for online (empty token, no POST), offline (POST, token on stdout), 401, 403, 404, 500 (exit 20, 21, 22), body without `token` (23), poll that never goes online (24, bounded polls, pause by `read -t`), bad inputs (space, newline, `..`, quote, 101 characters, empty) exit 2 before any call; the stub records that the PAT arrived only on the stdin config and never in argv; no case prints a response body. Covers: AC-012, AC-013, I10, I11.
- [ ] T017 [US5] Write `scripts/ci/gh-runner-api.sh` (`token` and `online` modes, exit codes, messages) per the plan interface. Bash builtins only; PAT through `-K -`; `--max-time 20 --retry 2`; body captured into a variable. Covers: FR-006, FR-008, FR-021, AC-012, AC-013.

**Checkpoint**: the helper passes its tests; it is not yet called by any workflow.

## Phase 5: User Story 1 - The runner takes jobs (P1)

**Goal**: a merge to `main` registers and starts the runner and the job proves it online. **Independent test**: `tests/vm-runner.sh` (structure and the first-run path), `tests/repo.sh` and `tests/vm-setup.sh` on the workflow text; live Q1. Plan S5, S8.

- [ ] T018 [US1] Write the first part of `tests/vm-runner.sh`, adapted from `tests/vm-setup.sh`: structure rules for `scripts/vm/runner.sh` (wrapper, top level, `umask 077`, lock and exit 75, fd 3 line for `/var/log/vm-runner.log`, `say()` prefix `vm-runner: `, ERR trap, `set -euo pipefail`, no `set -x`, no `env` or `printenv`, no `curl`, `wget`, `https://`), truncated copies fail `bash -n`, size under 64 KB; the image reference form (I9); Docker-first order (AC-001); first-run behaviour on stubs (each create issued once, in order). Covers: AC-001, AC-002, AC-004, I7, I9.
- [ ] T019 [US1] Write `scripts/vm/runner.sh` with EVERY step of the plan table (docker, input, swap, sysctl, metadata, journal, image, volumes, register, container, isolation, health, prune) and every container flag of research D11, so the first live run is never unprotected. Phases 6 to 8 add tests and fix gaps; they do not add missing protections. The image constant uses the digest from T015. Covers: FR-001 to FR-004.
- [ ] T020 [US1] Add the `.github/workflows/ci.yml` change: `DILU_KEYS` with the two new keys, the second `dilu-gcp-ssh` session with the stdin protocol, the mask line, the `online` poll. Update `tests/repo.sh` (`vm-setup` run-block rule: two steps, exact `DILU_KEYS`, mask line before the second session, quoted values, no `${{` in `run:`) and `tests/vm-setup.sh` (job-text checks accept the new run block; the first command text stays exact). Covers: FR-006, FR-021, AC-011.
- [ ] T021 [US1] Open pull request PR2 for T016 to T020 and T023 to T031 (the tests of phases 6 to 8 and the fixes they force). Do not merge PR2 before T027 (limits) and T030 (metadata and isolation) are green. Plan S5, S8.
- [ ] T022 [OWNER] [US1] Merge PR2 and run live check Q1 (runner `online`, job passes, log clean). An agent writes the result and measured durations into plan.md S8 "Constraints".

**Checkpoint**: a green `vm-setup` run on `main` leaves one runner online and a test job passes on it. This is the MVP.

## Phase 6: User Story 2 - Re-run, reboot and recover safely (P1)

**Goal**: a second run changes nothing; a reboot and a lost registration heal. **Independent test**: all-present stubs in `tests/vm-runner.sh`; live Q2, Q3, Q7. Plan S5, S9.

- [ ] T023 [P] [US2] Extend `tests/vm-runner.sh`: all-present stubs give `unchanged` for every changing step and no `docker run`, `rm`, `stop`, `pull`, `volume create`, `iptables -I`, `swapon`, `mkswap`, `dd`, `journalctl --vacuum` call (I5, I6); drifted digest and drifted `io.gh-runner.rev` label replace the container once; a running job delays replacement and then exits 75; stopped matching container is started; empty token with no registration fails with its message; a held lock exits 75 (I15). Covers: AC-003, I5, I6, I15.
- [ ] T024 [US2] In `scripts/vm/runner.sh`, fix whatever T023 shows: every step state-first and idempotent; confirm the idle wait (`docker top`, 240 s cap), the drift label and the `prune` step. Covers: FR-004, FR-005, AC-003.
- [ ] T025 [P] [US2] Write `scripts/vm/boot.sh` (wait for `DOCKER-USER`, add the rule, activate swap, write swappiness, always exit 0) and its tests in `tests/vm-runner.sh`: the rule text equals the one in `runner.sh`; no network calls; exit 0 when the chain never appears (stub clock). Covers: FR-005, AC-009.
- [ ] T026 [OWNER] [US2] Attach `startup-script` metadata (quickstart step 7), then run Q2 (two re-runs), Q3 (reboot, with and without the hook) and Q7 (forced re-registration). An agent writes results back. Covers: AC-018, AC-021, AC-022.

**Checkpoint**: re-runs are quiet and a reboot costs nothing.

## Phase 7: User Story 3 - It fits on an e2-micro (P1)

**Goal**: limits, swap, log and disk caps hold. **Independent test**: flag assertions on the stub `docker` argv; live Q4, Q5b. Plan S5, S9.

- [ ] T027 [P] [US3] Extend `tests/vm-runner.sh`: the container argv has every flag in plan D11 with the planned values and none of the forbidden ones (mutation fixtures for each forbidden flag, I8); swap step with a failing `swapon` prints `swap skipped` and the run ends `ok`; low-disk path skips swap; journal over the cap triggers a vacuum, under the cap does not. Covers: AC-007, AC-008, I8.
- [ ] T028 [US3] In `scripts/vm/runner.sh`, fix whatever T027 shows in the `swap`, `sysctl` and `journal` steps and the resource flags. Covers: FR-012, FR-013, FR-014.
- [ ] T029 [OWNER] [US3] Run Q4 (workspace and disk) and Q5b (idle memory, host reserve). An agent records the measured idle memory, host available memory, journal findings and refutes or confirms U3, U4, U7 in `research.md`; if a budget is missed, an agent proposes new limits and the owner decides. Covers: SC-003, SC-005, AC-019.

**Checkpoint**: the budgets in research D7 are measured, not assumed.

## Phase 8: User Story 4 - A hostile job stays in its box (P1)

**Goal**: no socket, non-root, metadata blocked, workspaces wiped. **Independent test**: stub tests for the rule; live Q5. Plan S5, S9.

- [ ] T030 [P] [US4] Extend `tests/vm-runner.sh`: `iptables -C` first, `-I` only when missing, exact rule text; a missing `iptables` or chain fails the run and does not start the container; the `isolation` step fails the run with the failing check named for each of: uid 0, socket present, metadata reachable (stub `docker exec`). Covers: AC-009, FR-015, FR-016.
- [ ] T031 [US4] In `scripts/vm/runner.sh`, fix whatever T030 shows in the `metadata` and `isolation` steps; confirm `entrypoint.sh` probe order and hooks (T011) match the tests. Covers: FR-015, FR-016, AC-010.
- [ ] T032 [OWNER] [US4] Run Q5 (id, socket, sudo, metadata connect, memory bomb) as a workflow in the runner repository. An agent writes the result back and keeps the workflow text out of this repository (it names the runner repository). Covers: AC-007, AC-020, SC-007.

**Checkpoint**: the live check proves the box.

## Phase 9: User Story 7 - Set up, rotate and tear down without guesswork (P2)

**Goal**: the runbooks work as written. **Independent test**: owner follows quickstart Q6 to Q8. Plan S9.

- [ ] T033 [OWNER] [US7] Run Q6 (PAT rotation, including a run with a revoked PAT that fails with the PAT message and leaves the runner working), then Q8 (removal) on a scratch runner name if the owner wants to keep the real one. An agent corrects `quickstart.md` where a step needed fixing. Covers: AC-022.
- [ ] T034 [US7] Update `README.md` (layout lines for every new file, how the runner works, the two Bitwarden keys, labels to use, the image bump, the one-time owner steps) and set GitHub's repository description if it lists features (owner). Covers: FR-019, FR-020.

## Phase 10: Polish and cross-cutting

- [ ] T035 Update `research.md` "Unverified items": mark each U1 to U14 as confirmed, refuted or still open, with the command and date. Update plan.md R-items if a risk changed.
- [ ] T036 [P] Run the security review skill over the final diff (PAT paths, token handling, flags, hooks, workflow permissions) and fix findings; confirm `tests/public.sh` is green and no commit or PR text contains the runner repository name.
- [ ] T037 [P] Decide open question 1 (version freshness). If the owner wants automation, add a task for a scheduled version-check workflow and its `repo.sh` rules; otherwise add the 45-day reminder to the owner's calendar and note it in README.
- [ ] T038 Final pass: `bash -n` on every `*.sh` in the diff, re-read each AC row against its test, and check that no unchecked box in `checklists/requirements.md` remains.

## Dependencies and order

- Phase 1 owner tasks run in parallel with Phase 2. T003 can stop the feature.
- Phase 2 blocks everything: T005 before T006. T006 stays green on the existing `ci.yml` throughout.
- Phase 3 (image) needs Phase 2. T009, T010, T011 run in parallel; T012 needs them. T014 needs a `publish` run (T013 merged). T015 needs T014.
- Phase 4 (helper) has no dependency on Phase 3: T016 and T017 can start at once and run in parallel with it.
- Phase 5 needs T015 (digest) for the pinned constant, T017 and T002. T018 (tests) before T019. T020 needs T017 and T019.
- Phases 6, 7 and 8 edit the same two files (`runner.sh`, `tests/vm-runner.sh`) and run in sequence on the PR2 branch: T023, T024, T025, then T027, T028, T030, T031. Their owner tasks (T026, T029, T032) run after PR2 merges and are independent of each other.
- Phase 9 and 10 last.

## Parallel examples

- Agent batch A, after T005: T009, T010, T011, T016, T017 (different files).
- Owner batch, at the start: T001 to T004 together.
- After PR2 is live: T026, T029, T032 are independent owner sessions.

## Test and acceptance map

| AC | Task that builds it | Test |
|----|--------------------|------|
| AC-001, AC-002, AC-004 | T019 | `tests/vm-runner.sh` (T018) |
| AC-003 | T024 | `tests/vm-runner.sh` (T023); T026 live (Q2) |
| AC-005 | T011, T019 | `tests/vm-runner.sh` (T018, T023), `tests/image.sh` (T009) |
| AC-006 | T019 | `tests/vm-runner.sh` (T018) |
| AC-007 | T028 | `tests/vm-runner.sh` (T027); T032 live (Q5) |
| AC-008 | T028 | `tests/vm-runner.sh` (T027) |
| AC-009 | T025, T031 | `tests/vm-runner.sh` (T025, T030) |
| AC-010 | T011, T031 | `tests/image.sh` (T009); T026 and T032 live (Q3, Q5) |
| AC-011 | T020 | `tests/repo.sh`, `tests/vm-setup.sh` |
| AC-012, AC-013 | T017 | `tests/runner-api.sh` (T016), `tests/repo.sh` |
| AC-014, AC-015 | T010, T011, T012 | `tests/image.sh` (T009), `tests/repo.sh` (T006) |
| AC-016 | T012 | image workflow smoke step (T013, T015) |
| AC-017 | all | `tests/public.sh` (existing) |
| AC-018, AC-021, AC-022 | T024, T025 | T026, T033 live (Q2, Q3, Q6 to Q8) |
| AC-019 | T011 | T029 live (Q4) |
| AC-020 | T031 | T032 live (Q5) |

## Implementation strategy

MVP is Phase 2 to Phase 5: the rules, the published image, the CI helper, then the script and the job with one working run (T022). Phases 6 to 8 add the tests and fixes for the protections T019 already builds; they land in PR2, before the first live run, and the owner tasks that follow prove them on the live runner. Phase 9 and 10 close the owner runbooks and the unverified list. Keep the pull requests small: PR1a (constitution and rules), PR1b (image and workflow), PR2 (helper, script, job, all tests), PR3 (docs and recorded measurements).
