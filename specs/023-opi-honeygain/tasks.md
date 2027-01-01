# Tasks: Honeygain on the Orange Pi

**Input**: [spec.md](spec.md), [plan.md](plan.md) (research, data model and contracts live there)

Phases follow the four pull requests in the plan (S1 to S4), so US5 comes before US2 to US4. `[P]` marks tasks in different files with no unfinished dependency. Each phase's brief, constraints and acceptance criteria are in plan.md under "Ordered steps and engineer briefs"; read them first.

Rules for every task: no contact with the Orange Pi, no workflow dispatch, no `gh workflow run`. On the planning VM run only `bash -n`, `tests/public.sh`, `git` and `grep`; CI runs the rest. Write tests first and see them fail in CI or by reading, then implement.

## Phase 1: Setup (before any code)

- [ ] T001 Record the lead's or owner's answers to R1 and D1 to D4 in `specs/023-opi-honeygain/plan.md`; if D1 is accepted, update FR-012 and AC-022 in `specs/023-opi-honeygain/spec.md`
- [ ] T002 Fold the devops and security findings into `specs/023-opi-honeygain/plan.md` under new headings "Devops assessment" and "Security assessment", and amend the affected steps and tasks
- [ ] T003 Confirm with `git ls-tree origin/main specs/` that feature number 023 is still free before each merge of `specs/023-opi-honeygain/`

## Phase 2: Foundational

None. S1 and S3 share no file that blocks the other.

## Phase 3: S1, User Story 1 - A smaller image, published from here (P1)

**Goal**: `sudtanj/honeygain`, arm64 and amd64, distroless, non-root, with a digest record.
**Independent test**: CI builds and inspects both platforms; after merge the manifest reads without login.

- [ ] T004 [P] [US1] Write `tests/honeygain-image.sh`: no literal version or digest in the Dockerfile, `tags` equals `HONEYGAIN_VERSION`, the smoke `RUN` has `--network=none`, 18500000 passes and 18500001 fails the sourced size function (AC-001, AC-004)
- [ ] T005 [P] [US1] Add `max-unpacked` rows (present, absent, empty, non-number, leading zero, CRLF, no final newline) to `tests/image-inputs.sh`
- [ ] T006 [US1] Add `check_size_text` to `scripts/ci/feiyi-pins.sh` and the `maxsize N` line to `scripts/ci/image-inputs.sh`
- [ ] T007 [P] [US1] Create `docker-images/honeygain/versions.env`, `tags`, `platforms`, `max-unpacked` (start at 28000000) and `README.md`; resolve the three digests with `wget` from the registries
- [ ] T008 [US1] Create `docker-images/honeygain/Dockerfile` per plan.md Contracts "Image" and S1 work item 1
- [ ] T009 [US1] Create `docker-images/honeygain/smoke.sh`: both platforms, no shell, package manager or setuid file, non-root user, version label, compressed and unpacked gates, amd64 run with no network (AC-001 to AC-004)
- [ ] T010 [P] [US1] Add honeygain cases to `tests/image-workflow.sh`: per-image cap and its reset for the next image, two-platform manifest, `honeygain-digest` record, one platform failing gives neither (AC-005, AC-006)
- [ ] T011 [US1] Change `.github/workflows/docker-images.yml`: SHA-pinned `docker/setup-qemu-action` with a digest-pinned binfmt image in `build`, cap from `maxsize`, `honeygain-digest` record and upload in `publish`
- [ ] T012 [US1] Add the `honeygain-digest` rule and mutation fixtures to `tests/repo.sh`
- [ ] T013 [P] [US1] Describe the image in `README.md`
- [ ] T014 [US1] Push, read CI; lower `max-unpacked` and the compressed gate to measured plus 5% in `docker-images/honeygain/`; try once that removing a copied library fails the build, then revert; put measured sizes in the pull request body
- [ ] T015 [US1] Hold the merge until R1 is answered and `infrastructure-tools` no longer publishes; after merge, read the manifest without login and note the record

**Checkpoint**: image published; nothing deploys it yet.

## Phase 4: S2, User Story 5 - Updates arrive as pull requests (P2)

**Goal**: one pull request for pins, a second for the Pi pin; constitution 2.5.0.
**Independent test**: `tests/honeygain-bump.sh` against stubbed registry answers.

- [ ] T016 [P] [US5] Write `tests/honeygain-bump.sh` with every `io_*` stubbed, cases listed in plan.md S2 (AC-033 to AC-035)
- [ ] T017 [US5] Add the `image_name` parameter to `scripts/ci/tailscale-bump.sh` (`bump_propose`, `bump_pin`, record artifact name, pin line) and keep `tests/tailscale-bump.sh` green
- [ ] T018 [US5] Add the Docker Hub tag and distroless digest wrappers to `scripts/ci/feiyi-io.sh`, and create `scripts/ci/honeygain-bump.sh` (mode 755) with its version step and the terms sentence in the pull request body
- [ ] T019 [US5] Create `.github/workflows/honeygain-versions.yml` per plan.md Contracts "Bump job"
- [ ] T020 [US5] Add the two `bot/honeygain-*` branches to the `scope` job in `.github/workflows/ci.yml`
- [ ] T021 [US5] In `tests/repo.sh`, generalise `tv_wf_rules` for both checkers, extend `scope_rules`, allow job `check` of the new workflow, require version 2.5.0, with one mutation per rule
- [ ] T022 [US5] Amend `.specify/memory/constitution.md` to 2.5.0 (third joined workflow and golden pair, bump job, CI job `honeygain-apply`, Honeygain password in Principle II) and update `CLAUDE.md` and `README.md`

**Checkpoint**: version pull requests work; the pin step stays idle without a pin file.

## Phase 5: S3, User Story 2 - Check the Pi without changing it (P1)

**Goal**: `check` reports preflight, the change, versions and resource use, and writes nothing.
**Independent test**: stubbed run that records every `io_*` call and finds no write.

- [ ] T023 [US2] Write `tests/opi-honeygain.sh` harness and `check` cases: every preflight code, 199 and 200 MB, each change kind, takeover report, usage numbers, grammar under hostile command output, no write (AC-007 to AC-012)
- [ ] T024 [US2] Create `scripts/opi/honeygain.sh` with `io_*` wrappers, `say`, input validation, preflight, classification and `check`, `status` (plan.md Contracts)
- [ ] T025 [US2] Add the second allow-list for `scripts/opi/honeygain.sh` and `tests/golden/honeygain.sh` with self-test rows to `tests/public.sh` (D3), and create the golden copy `tests/golden/honeygain.sh`

## Phase 6: S3, User Story 3 - Change the Pi and keep the way back (P1)

**Goal**: `apply` keeps a confirmed change and restores everything else.
**Independent test**: stubbed failure at each step and a missed confirmation, then the real run in CI.

- [ ] T026 [US3] Add `apply`, `change`, `confirm`, `rollback` and boot cases to `tests/opi-honeygain.sh` (AC-013 to AC-021, AC-031, AC-032, invariants 1 to 6 and 9)
- [ ] T027 [US3] Add the ruleset, `lock`, `supervise` and unit generation to `scripts/opi/honeygain.sh` (plan.md "Network lock" and "Units", AC-022 to AC-027)
- [ ] T028 [US3] Add the record, `apply`, change unit, confirm and rollback to `scripts/opi/honeygain.sh` (plan.md "Change flow"), and refresh `tests/golden/honeygain.sh`
- [ ] T029 [P] [US3] Add the honeygain pending check to `scripts/opi/tailscale.sh`, refresh `tests/golden/tailscale.sh`, add the busy case to `tests/opi-tailscale.sh` (AC-021)
- [ ] T030 [US3] Create `tests/integration/honeygain-apply.sh`: stand-in image, local registry, network namespace targets, probe container, the lock rows and the apply scenarios from the plan's test plan (AC-022 to AC-027, AC-036)
- [ ] T031 [US3] Add job `honeygain-apply` to `.github/workflows/ci.yml` and its rules, plus "only the opi workflow and this job name `scripts/opi/honeygain.sh`", to `tests/repo.sh` with fixtures
- [ ] T032 [US3] Push, read CI until green; check the `test` job stays under its 10 minute limit

**Checkpoint**: the script is proven on a runner. The Pi is untouched.

## Phase 7: S4, User Story 4 - Deploy from the Actions tab (P2)

**Goal**: owner-only dispatch with `check` (default) and `apply`.
**Independent test**: `tests/repo.sh` compares the golden copy and rejects altered fixtures.

- [ ] T033 [P] [US4] Add workflow `run:` block cases to `tests/opi-honeygain.sh`: guard, input validation before any connection, no Honeygain value in `check`, four bad device lookups, follow loop, sentinel values (AC-011, AC-028, AC-030, AC-031)
- [ ] T034 [P] [US4] Create `scripts/opi/honeygain.image` from the `honeygain-digest` record of the S1 publish run
- [ ] T035 [US4] Create `.github/workflows/opi-honeygain.yml` per plan.md Contracts, and its byte copy `tests/golden/opi-honeygain.yml`
- [ ] T036 [US4] Add the third joined workflow, its shape, golden, script, pin and old-digest rules with mutation fixtures to `tests/repo.sh` (AC-028, AC-029)
- [ ] T037 [US4] Update `README.md` (owner actions, dashboard check, console or LAN restore, removal, the weaker `infrastructure-tools` rules), `CLAUDE.md` and `.specify/templates/plan-template.md`
- [ ] T038 [US4] Push, read CI until green; do not dispatch the workflow

## Phase 8: Polish and live checks

- [ ] T039 qa runs the plan's test plan and invariants against `specs/023-opi-honeygain/plan.md` and reports gaps
- [ ] T040 Owner only: `check`, then `apply`, dashboard within 30 minutes, `check` after 10 minutes (AC-037, AC-038); record results in `specs/023-opi-honeygain/plan.md` without device values

## Dependencies

- Phase 1 blocks the merge of S1 (T001) and the code of S3 where D1 matters.
- S1 (T004 to T015) blocks S2 (reuses the record) and T034.
- S3 (T023 to T032) can run beside S1 and S2. Both S2 and S3 edit `tests/repo.sh` and `ci.yml`, so merge S2 first and rebase S3.
- S4 needs S1 published, S2 and S3 merged.

## Parallel examples

- S1: T004, T005, T007 together; then T006, T008, T009; T010 beside T011.
- S2: T016 first, alone; the rest in order.
- S3: T029 beside T027 and T028.
- S4: T033 and T034 together.

## Delivery

MVP is S1: an image published from here, with no device change. Then S2, S3, S4, each shippable alone. Nothing reaches the Pi until the owner dispatches S4's workflow.
