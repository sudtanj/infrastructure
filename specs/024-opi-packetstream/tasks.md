# Tasks: PacketStream on the Orange Pi

**Input**: [spec.md](spec.md), [plan.md](plan.md) (research, data model and contracts live there)

Phases follow the pull requests in the plan (G1, P1, P2, P3, P3b, P4, P5), so US1 and US5 come before US2 and US3. `[P]` marks tasks in different files with no unfinished dependency. Read the brief, common constraints, contracts and accept criteria in plan.md before a phase.

Rules for every task: no contact with the Orange Pi, no dispatch of an `opi-*` workflow. On the planning VM run only `bash -n`, `tests/public.sh`, `git` and `grep`; CI runs the rest. Build private addresses in tests from fragments. Write tests first, then implement.

## Phase 1: Setup and gate G1

- [x] T001 Write departures D1 to D3 and D6 to D8 of plan.md into `specs/024-opi-packetstream/spec.md`, with NC-1 answered (a), and add AC-046 to AC-048
- [x] T002 Fold the devops and security assessments into `specs/024-opi-packetstream/plan.md` and this file
- [ ] T003 Run checks G1 to G5 from a temporary `.github/workflows/g1-packetstream.yml` on a draft "do not merge" pull request, under the workflow and sampling rules of the G1 brief; read the output, then write the evidence and the branch (A or F) under "G1 results" in `specs/024-opi-packetstream/plan.md`; close the pull request
- [ ] T004 Apply D4 and D5 to `specs/024-opi-packetstream/spec.md` (branch F), or the "Branch A deltas" to `specs/024-opi-packetstream/plan.md` and this file (branch A). If both branches fail, or G5 cannot verify the catalog signature, stop and escalate to the owner

## Phase 2: Foundational

- [ ] T005 Confirm 023 S3 and S2b are on `origin/main`, confirm feature number 024 is still free, check the constitution numbers, record the `test` job's duration in `specs/024-opi-packetstream/plan.md`, and confirm owner actions 1 to 3 are done
- [ ] T006 Amend `.specify/memory/constitution.md` to 2.8.0 (or the next free number) for all 024 CI additions and update `CLAUDE.md`; ships in P1

## Phase 3: P1, User Story 1 - A pinned image, published from here (P1)

**Goal**: `sudtanj/packetstream`, arm64 and amd64, distroless, uid 65532, hashes in labels.
**Independent test**: CI builds and inspects both platforms; after merge the manifest reads without login.

- [ ] T007 [P] [US1] Write `tests/packetstream-image.sh` with fixtures in `tests/fixtures/packetstream/`: altered blobs; unsigned, wrong-key and altered catalog; values off their form; missing or malformed `current` label; redirect; `hold`; size boundary (AC-001, AC-002, AC-005, AC-041)
- [ ] T008 [P] [US1] Add to `tests/image-workflow.sh`: three-job publish cases, artifact tags ignored, wrong hash, entrypoint, user or settings, upstream moved, lower `sequence` at tag time; add a packetstream row to `tests/detect-images.sh` (AC-009, AC-010, AC-047)
- [ ] T009 [P] [US1] Create `docker-images/packetstream/upstream.sh` (signature before parsing, value forms, no redirects) and `docker-images/packetstream/catalog-key`; add the generated files to `.gitignore`
- [ ] T010 [US1] Create `docker-images/packetstream/fetch.sh` (AC-001)
- [ ] T011 [P] [US1] Create `docker-images/packetstream/{Dockerfile,platforms,max-unpacked,README.md}` (AC-003, AC-004)
- [ ] T012 [US1] Create `docker-images/packetstream/smoke.sh` with the offline run, sampling while it runs, and the tmpfs probes (AC-003 to AC-008)
- [ ] T013 [US1] Change `.github/workflows/docker-images.yml`: job `build-packetstream`, `build` skips it, `publish` takes the third artifact, runs the resolver before its login, re-hashes `psclient` from both images without running them, and writes `packetstream-digest` (AC-047)
- [ ] T014 [US1] Generalise the closed-image job rules in `tests/repo.sh` to both closed jobs, with one mutation each, and require the 2.8.0 constitution text
- [ ] T015 [P] [US1] Describe the image in `README.md`
- [ ] T016 [US1] Push and read CI; set the compressed gate and `max-unpacked` to the measured size plus 5%; after merge, read the manifest without login and note the `packetstream-digest` record

## Phase 4: P2, User Story 5 - Updates are published on their own (P2)

**Goal**: the daily job starts a build when the catalog or base changes, writes nothing to git, and goes red when publishing is stuck.
**Independent test**: `tests/image-update.sh` with stubbed catalog, version, registry and run-history answers.

- [ ] T017 [US5] Add the packetstream rows to `tests/image-update.sh`, the failed-last-run, 47 h and 49 h cases included (AC-040 to AC-042, AC-046, invariant 8)
- [ ] T018 [US5] Create `.github/workflows/packetstream-versions.yml` and `docker-images/packetstream/stale-hours`, add the opt-in failure to `scripts/ci/image-update.sh`, add the rules to `tests/repo.sh`, and write the hold-back text in `docker-images/packetstream/README.md` and `README.md`
- [ ] T019 [US5] Push and read CI

## Phase 5: P3, shared deploy code (blocks US2 and US3)

**Goal**: both apps run the same change machinery; Honeygain behaves as before.
**Independent test**: 023's stub and integration suites pass with unchanged assertions.

- [ ] T020 Confirm 023 S4 is on `origin/main`, re-read `scripts/opi/{earn-net,honeygain,tailscale}.sh` and `.github/workflows/opi-honeygain.yml` there (its gate was not security-reviewed), and check the constitution numbers
- [ ] T021 Add the failing cases to `tests/opi-honeygain.sh` and `tests/opi-tailscale.sh`: the generated `run.sh` in an empty environment with `set -u`, busy while PacketStream is pending, the extra bridge, a newer lock kept at rollback, prune and removal isolation, `APP` and `old_name` rejection (AC-048, invariant 10)
- [ ] T022 Move the generic code from `scripts/opi/honeygain.sh` into `scripts/opi/earn-app.sh` with the hooks and root-code rules in plan.md; image listing and prune match `sudtanj/$APP` only
- [ ] T023 Add `EARN_VARS`, `EARN_LOCK_SEQ`, `packetstream`, `br-pstream` and `packetstream-net` to `scripts/opi/earn-net.sh`, make `restore_files` in `scripts/opi/earn-app.sh` skip an older lock, and add the subnet to the allow-list and self-tests of `tests/public.sh`
- [ ] T024 [P] Add the PacketStream pending check to `scripts/opi/tailscale.sh` and `scripts/opi/honeygain.sh`
- [ ] T025 Send `earn-app.sh` from `.github/workflows/opi-honeygain.yml` and `tests/integration/honeygain-apply.sh`; refresh every golden copy in `tests/golden/`; add `tests/golden/earn-app.sh`
- [ ] T026 Add the golden pair and name rules to `tests/repo.sh`, amend `.specify/memory/constitution.md` to 2.9.0, and note in `README.md` that Honeygain needs one `apply`
- [ ] T027 Push and read CI until green, `honeygain-apply` included

## Phase 6: P3b, split the CI test job (blocks P4)

**Goal**: `test` stays under 10 minutes. Skip if 023 has already split it.
**Independent test**: `tests/repo.sh` rejects a missing job or a suite that neither job runs.

- [ ] T043 Add job `test-opi` to `.github/workflows/ci.yml` for `tests/opi-*.sh`, have `test` run the rest, require both loops in `tests/repo.sh`, update `CLAUDE.md` and `README.md`, and ask the owner to make `test-opi` a required check

## Phase 7: P4, User Story 2 - Check the Pi without changing it (P1)

**Goal**: `check` reports preflight, change, versions, usage and health, and writes nothing.
**Independent test**: a stubbed run that records every command and finds no write.

- [ ] T028 [US2] Write the harness and `check` cases in `tests/opi-packetstream.sh`: inputs, every refusal with `lock-outdated` and `lock-newer`, boundaries (192 MiB), each classification, the `peak-mib` line (AC-011 to AC-018, AC-030, invariants 1, 5, 6)
- [ ] T029 [US2] Create `scripts/opi/packetstream.sh`: settings, `app_inputs`, `app_find_old`, `app_preflight` with the DNS query, memory and lock checks, `app_config_match`, `app_usage_extra`; create `tests/golden/packetstream.sh`

## Phase 8: P4, User Story 3 - Change the Pi and keep the way back (P1)

**Goal**: `apply` keeps a confirmed change and restores everything else.
**Independent test**: a stubbed failure at each step and a missed confirmation, then the real run in CI.

- [ ] T030 [US3] Add `apply`, confirm, rollback, boot and supervisor cases to `tests/opi-packetstream.sh`: both takeover kinds (the `psclient` one ends stopped), and a sentinel CID absent from `run.sh`, records, units, lock files and command lines (AC-019 to AC-029, AC-034, AC-038, AC-048, invariants 2 to 4, 7, 9)
- [ ] T031 [US3] Add `app_create`, `app_settle`, the old-deployment restore and retire to `scripts/opi/packetstream.sh`; refresh `tests/golden/packetstream.sh`
- [ ] T032 [US3] Create `tests/integration/packetstream-apply.sh` with the cases in the P4 brief and an overridden `confirm_secs` (AC-025, AC-026, AC-031 to AC-035, AC-043)
- [ ] T033 [US3] Add job `packetstream-apply` to `.github/workflows/ci.yml` and its rules and name restrictions to `tests/repo.sh`
- [ ] T034 [US3] Push and read CI until green; record the `test`, `test-opi` and `packetstream-apply` durations

## Phase 9: P5, User Story 4 - Deploy from the Actions tab (P2)

**Goal**: owner-only dispatch with `check` (default) and `apply`, and an optional `digest`.
**Independent test**: `tests/repo.sh` compares the golden copy and rejects altered fixtures.

- [ ] T035 [US4] Add workflow `run:` block and resolve cases to `tests/opi-packetstream.sh`, the `digest` input and unset-before-first-program included (AC-014, AC-038, AC-039)
- [ ] T036 [US4] Create `.github/workflows/opi-packetstream.yml` with inputs `mode` and `digest`, and its byte copy `tests/golden/opi-packetstream.yml`
- [ ] T037 [US4] Add the fourth joined workflow's shape, golden and script rules with mutations to `tests/repo.sh` (AC-036, AC-037)
- [ ] T038 [P] [US4] Update `README.md` (owner actions, `check` on days 1 and 7, Loki lines by run ID, rollback by digest, full removal, manual legacy restart, leftover cleanup), `CLAUDE.md` and `.specify/templates/plan-template.md`
- [ ] T039 [US4] Push and read CI until green; do not dispatch the workflow

## Phase 10: Polish and live checks

- [ ] T040 qa runs the test plan and invariants of `specs/024-opi-packetstream/plan.md` and reports gaps
- [ ] T041 Owner: the "Owner actions" table in `specs/024-opi-packetstream/plan.md`, required checks on `main` and the `infrastructure-tools` publisher included
- [ ] T042 Owner only: `check`, `apply`, dashboard within 30 minutes, `check` on days 1 and 7 (AC-044, AC-045); record results without device values

## Dependencies

- T003 and T004 block every build task.
- G1 can start now. Merge order: P1 and P2 after 023 S3 and S2b; P3 also after 023 S4; then P3b, P4, P5.
- P3 may be written while P1 and P2 are in review. P3b needs P3; P4 needs P3b. P5 needs P4 and an image published by P1.
- T042 needs P5 and the owner actions.

## Parallel examples

- P1: T007, T008, T009, T011 together.
- P1 and P3 by two engineers after T004; P3 rebases on P1 for `tests/repo.sh` and the constitution.
- P4: T028 and the fixtures of T032 together.

## Delivery

MVP is P1: an image published from here, with no device change. Each later pull request ships alone. Nothing reaches the Pi until the owner dispatches P5's workflow.
