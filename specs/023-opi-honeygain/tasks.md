# Tasks: Honeygain on the Orange Pi

**Input**: [spec.md](spec.md), [plan.md](plan.md) (research, data model and contracts live there)

Phases follow the pull requests in the plan (S1, S2a, S2b, S3, S4), so US5 comes before US2 to US4. `[P]` marks tasks in different files with no unfinished dependency. Read the brief, constraints, contracts and acceptance criteria in plan.md before a phase.

Rules for every task: no contact with the Orange Pi, no workflow dispatch, no `gh workflow run`. On the planning VM run only `bash -n`, `tests/public.sh`, `git` and `grep`; CI runs the rest. Build private addresses in tests from fragments. Write tests first, then implement.

## Phase 1: Setup

- [x] T001 Record the answers to R1 and D1 in `specs/023-opi-honeygain/plan.md` and correct FR-012 and AC-022 in `specs/023-opi-honeygain/spec.md`
- [x] T002 Fold the security, devops and critic findings into `specs/023-opi-honeygain/plan.md`, and bring `spec.md` up to date
- [ ] T003 Confirm with `git ls-tree origin/main specs/` that feature number 023 is still free before merging `specs/023-opi-honeygain/`

## Phase 2: Foundational

- [ ] T004 Amend `.specify/memory/constitution.md` to 2.5.0 (S1 work item 1) and update `CLAUDE.md`; ships in S1 and blocks S2a to S4

## Phase 3: S1, User Story 1 - A smaller image, published from here (P1)

**Goal**: `sudtanj/honeygain`, arm64 and amd64, distroless, non-root, with a digest record.
**Independent test**: CI builds and inspects both platforms; after merge the manifest reads without login.

- [ ] T005 [P] [US1] Write `tests/honeygain-image.sh` (AC-001, AC-004)
- [ ] T006 [P] [US1] Add `max-unpacked` rows to `tests/image-inputs.sh` and the `feiyi-pins.sh` build-all row to `tests/detect-images.sh`
- [ ] T007 [US1] Add `check_size_text` to `scripts/ci/feiyi-pins.sh`, `maxsize N` to `scripts/ci/image-inputs.sh`, and `scripts/ci/feiyi-pins.sh` to the build-all list of `scripts/ci/detect-images.sh`
- [ ] T008 [P] [US1] Create `docker-images/honeygain/{versions.env,tags,platforms,max-unpacked,README.md}`; `max-unpacked` starts at 28000000 (S2b later deletes `versions.env` and `tags`)
- [ ] T009 [US1] Create `docker-images/honeygain/Dockerfile` with real usrmerged loader paths (AC-003, AC-004)
- [ ] T010 [US1] Create `docker-images/honeygain/smoke.sh` (AC-001 to AC-004)
- [ ] T011 [P] [US1] Add to `tests/image-workflow.sh`: the honeygain job, per-image cap, `publish` with honeygain only, Tailscale only, both and one job failed, crossed artifact rejected both ways, record, one platform failing (AC-005, AC-006)
- [ ] T012 [US1] Change `.github/workflows/docker-images.yml`: job `build-honeygain` with pinned QEMU before buildx, outputs `passed` and `failed` and its own artifact; `build` skips honeygain; `publish` accepts either job, downloads each artifact only when produced and into its own directory, checks names, then merges `ids.txt`, `arm64.txt` and `tags.txt`, and writes `honeygain-digest`
- [ ] T013 [US1] Add the S1 rules and one mutation each to `tests/repo.sh` (S1 work item 6)
- [ ] T014 [P] [US1] Describe the image and the three image jobs in `README.md`
- [ ] T015 [US1] Push, read CI; lower `max-unpacked` and the compressed gate to the measured numbers plus 5%; try once that removing a copied library fails the build, then revert; report `docker save` sizes and registry layer sums in the pull request body
- [ ] T016 [US1] After merge, read the manifest without login and note the `honeygain-digest` record

## Phase 4: S2a, User Story 5 - Tailscale without bump pull requests (P2)

**Goal**: the daily job publishes `current`; `opi-tailscale` deploys it by digest; no pin, no pull request.
**Independent test**: `tests/image-update.sh` and the resolve cases of `tests/opi-tailscale.sh`.

- [ ] T017 [US5] Write `tests/image-update.sh` and the resolve, annotation and `current` cases in `tests/opi-tailscale.sh` and `tests/image-workflow.sh` (AC-033 to AC-035)
- [ ] T018 [US5] Create `scripts/ci/upstream-lib.sh`, `scripts/ci/image-update.sh` and `docker-images/tailscale/upstream.sh`; gitignore the generated files
- [ ] T019 [US5] Add the resolve step, upstream label, version annotation, `current` and the `x.y.z` record to `.github/workflows/docker-images.yml`; change `tailscale-versions.yml` to call `image-update.sh` with `contents: read` and `actions: write`
- [ ] T020 [US5] Add the resolve step to `.github/workflows/opi-tailscale.yml` and its golden copy; `tailscale.sh` stays untouched
- [ ] T021 [US5] Delete `scripts/ci/tailscale-bump.sh`, `tests/tailscale-bump.sh`, `scripts/opi/tailscale.image`, `docker-images/tailscale/{versions.env,tags,go.mod,go.sum}` and the `bot/tailscale-*` branches of `scope`
- [ ] T022 [US5] Update `tests/{repo,tailscale-image,scope-job,detect-images}.sh`, `tests/integration/opi-apply.sh` (annotation on a local registry), constitution 2.6.0, spec 022, `README.md` and `docker-images/tailscale/README.md`
- [ ] T043 [US5] Push, read CI until green; after merge, check that the publish created `tailscale:current` with its annotation

## Phase 4b: S2b, User Story 5 - Honeygain updates (P2)

- [ ] T044 [US5] Add Honeygain cases to `tests/image-update.sh`, `tests/honeygain-image.sh` and `tests/image-workflow.sh` (AC-005, AC-033, AC-035)
- [ ] T045 [US5] Create `docker-images/honeygain/upstream.sh` and `.github/workflows/honeygain-versions.yml`; delete the committed `versions.env` and `tags`; resolve in `build-honeygain`; `tests/repo.sh` and `README.md`

## Phase 5: S3, User Story 2 - Check the Pi without changing it (P1)

**Goal**: `check` reports preflight, change, versions, usage and health, and writes nothing.
**Independent test**: stubbed run that records every `io_*` call and finds no write.

- [ ] T023 [US2] Write the `tests/opi-honeygain.sh` harness and `check`, `status` and `health` cases, including the CPU arithmetic, the `nft -c` probe names and the route through `tailscale0` (AC-007 to AC-012)
- [ ] T024 [US2] Create `scripts/opi/honeygain.sh`: `io_*` wrappers, `say`, fd redirect and `export -n`, input validation, preflight with the route check and feature probes, CPU from `cpu.stat`, classification by `.Args`, `check`, `status`, `health` line
- [ ] T025 [US2] Add the allow-list for exactly the two scripts and their golden copies, with self-test rows, to `tests/public.sh`, and create `tests/golden/{earn-net,honeygain}.sh`; no test file gets an entry

## Phase 6: S3, User Story 3 - Change the Pi and keep the way back (P1)

**Goal**: `apply` keeps a confirmed change and restores everything else.
**Independent test**: stubbed failure at each step and a missed confirmation, then the real run in CI.

- [ ] T026 [US3] Add `apply`, `change`, `confirm`, `rollback`, boot and supervisor cases to `tests/opi-honeygain.sh`, including the restored old container under the supervisor, the rollback order, and `Before=docker.service`, `WantedBy` and `systemctl enable`, unknown members, network and lock removal, takeover to `earn-net` and rollback to `honeygain-net` (AC-013 to AC-021, AC-031, AC-032, AC-039 to AC-042, invariants 1 to 6, 9)
- [ ] T027 [US3] Create `scripts/opi/earn-net.sh`: ruleset (set `bridges`, prerouting, input, forward with the same-bridge drops, shared `destinations`), `br_netfilter`, network, member check, `lock.sh`, lock unit (plan.md "Shared network" and "Network lock"; AC-022 to AC-025, AC-027, AC-039, AC-040)
- [ ] T028 [US3] Add `supervise`, configuration verification with the `mode` file, the health record and the unit files, supervisor enabled, to `scripts/opi/honeygain.sh` (plan.md "Units"; AC-026)
- [ ] T029 [US3] Add the record, `apply`, change unit, confirm and rollback to `scripts/opi/honeygain.sh`; the volume is never read, copied or restored (plan.md "Change flow"; AC-015 to AC-020); refresh `tests/golden/honeygain.sh`; move to `earn-net` and back (AC-041, AC-042)
- [ ] T030 [P] [US3] Add the honeygain pending check to `scripts/opi/tailscale.sh`, refresh `tests/golden/tailscale.sh`, add the busy case to `tests/opi-tailscale.sh` (AC-021)
- [ ] T031 [US3] Create `tests/integration/honeygain-apply.sh` with the rows and harness rules of the test plan: second interface, veth named `tailscale0`, forwarding from another namespace, planted DNAT, two containers that cannot reach each other, counter on `br-earn`, failing lock, `is-enabled`, `systemd-analyze verify`, flush last (AC-019, AC-022 to AC-027, AC-036)
- [ ] T032 [US3] Add job `honeygain-apply` to `.github/workflows/ci.yml` and its rules, the `earn-net.sh` golden pair and the two-script name rule to `tests/repo.sh` with fixtures; amend the constitution to 2.7.0
- [ ] T033 [US3] Push, read CI until green; check the `test` job stays under 10 minutes

## Phase 7: S4, User Story 4 - Deploy from the Actions tab (P2)

**Goal**: owner-only dispatch with `check` (default) and `apply`.
**Independent test**: `tests/repo.sh` compares the golden copy and rejects altered fixtures.

- [ ] T034 [P] [US4] Add workflow `run:` block cases to `tests/opi-honeygain.sh`, including unexported secrets, no Honeygain value in `check`, no client address on the connect command, and `note`, `usage` and `health` lines passing the filter (AC-011, AC-028, AC-030, AC-031)
- [ ] T035 [P] [US4] Add resolve cases for `honeygain:current` to `tests/opi-honeygain.sh` (AC-034)
- [ ] T036 [US4] Create `.github/workflows/opi-honeygain.yml` and its byte copy `tests/golden/opi-honeygain.yml` (it sends `earn-net.sh` then `honeygain.sh`)
- [ ] T037 [US4] Add the third joined workflow's shape, golden, script and old-digest rules, and the resolve step, with mutations to `tests/repo.sh` (AC-028, AC-029)
- [ ] T038 [US4] Update `README.md` (owner actions, `check` at day 1, day 7 and after each apply, dashboard, console or LAN restore, removal steps, no way back after confirm), `CLAUDE.md` and `.specify/templates/plan-template.md`
- [ ] T039 [US4] Push, read CI until green; do not dispatch the workflow

## Phase 8: Polish and live checks

- [ ] T040 qa runs the test plan and invariants of `specs/023-opi-honeygain/plan.md` and reports gaps
- [ ] T041 Owner: the "Owner actions" table in `specs/023-opi-honeygain/plan.md`
- [ ] T042 Owner only: `check`, then `apply`, dashboard within 30 minutes, `check` after 10 minutes (AC-037, AC-038); record results without device values

## Dependencies

- S1 (T004 to T016) merges first. It carries the amendment.
- Merge order S1, S2a, S2b, S3, S4. S3 may be built beside the others; S2a merges before it.
- S4 needs S2b published and S3 merged.
- T042 needs S4 and the owner actions.

## Parallel examples

- S1: T005, T006, T008 together; T011 beside T012.
- S2a and S2b: tests first, then in order.
- S3: T030 beside T027 to T029.
- S4: T034 and T035 together.

## Delivery

MVP is S1: an image published from here, with no device change. S2a to S4 each ship alone. Nothing reaches the Pi until the owner dispatches S4's workflow.
