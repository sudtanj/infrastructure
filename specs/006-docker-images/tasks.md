# Tasks: One folder per Docker image, published to Docker Hub on change

**Input**: [spec.md](./spec.md), [plan.md](./plan.md), [research.md](./research.md), [contracts/detect-images.md](./contracts/detect-images.md), [quickstart.md](./quickstart.md)

**Tests**: required by constitution Principle V. Each test task names the acceptance criteria it covers.

**Format**: `- [ ] T### [P?] [US?] Description with file path`. `[P]` means a different file with no dependency on an unfinished task.

Constraint for every task: the repo is public. No secret, real GCP identifier, VM name or email in any file or commit message. Tests use bash builtins only (dilu-runner has no coreutils). Nothing here needs Docker on the engineer's machine; the planning machine has 1 GB RAM.

## Phase 1: Setup

- [ ] T001 Run `git mv images docker-images`; change the default `GH_RUNNER_DOCKERFILE` in `scripts/ci/gh-runner-api.sh` (line 139) to `docker-images/gh-runner/Dockerfile`. No content change inside `docker-images/gh-runner/`.
- [ ] T002 Replace every `images/gh-runner` with `docker-images/gh-runner` in `tests/image.sh` (the Dockerfile, entrypoint and script paths). Leave the Dependabot checker for T016. Run `bash tests/image.sh` and expect only Dependabot failures.

## Phase 2: Foundational (blocks the user stories)

- [ ] T003 Amend `.specify/memory/constitution.md` to 1.4.0 as listed in plan.md "Constitution amendment" (Principles I, II, VII; version line and Last Amended date; no other edits).
- [ ] T004 Create `scripts/ci/detect-images.sh` (mode 755) per [contracts/detect-images.md](./contracts/detect-images.md): `valid_name`, `has_dockerfile`, `base_mode`, `select_images`, `to_json`, and a `main` guarded by `[[ ${BASH_SOURCE[0]} == "$0" ]]`. Validate `BASE` against `^[0-9a-f]{40}$` or empty. Quote every expansion. The all-rule fires for `.github/workflows/docker-images.yml` and `scripts/ci/detect-images.sh`.

## Phase 3: User Story 1 - a merged change publishes only the images it touched (P1)

**Goal**: a push to `main` builds, smoke-tests and pushes only the changed images to Docker Hub.
**Independent test**: `bash tests/detect-images.sh` and `bash tests/repo.sh` pass; the first live run lists only changed images.

- [ ] T005 [P] [US1] Create `tests/detect-images.sh`: source the script, redefine `has_dockerfile` from a test-owned list, and cover AC-001, AC-002, AC-004, AC-017 (zeros, empty, failed fetch), AC-018, AC-019, AC-020, AC-021, AC-022, AC-023. Add property loops P1 to P6 from plan.md (200 iterations, `$RANDOM`). Print `FAIL <case>` and exit non-zero on a failure.
- [ ] T006 [P] [US1] Create `scripts/ci/dockerhub-login.sh` (mode 755) per the plan's login contract, adapted from the sibling repo's `.github/dockerhub-login.sh`: user constant `sudtanj`, keys `DOCKERHUB_TOKEN` then `DOCKER_HUB_KEY`, mask before use, `--password-stdin`, no `set -x`.
- [ ] T007 [US1] Create `.github/workflows/docker-images.yml` with jobs `detect`, `build`, `publish` exactly as in plan.md "Workflow shape": SHA-pinned actions (reuse the SHAs already in `runner-image.yml`), `persist-credentials: false`, `paths:` triggers, concurrency per SHA on `main`, `environment: docker-hub`, login after smoke, `docker logout` with `if: always()`, `DILU_RUNNER` set to the digest from `ci.yml`. Delete `.github/workflows/runner-image.yml`.
- [ ] T008 [US1] Rewrite the image-workflow block of `tests/repo.sh` (variable `image_workflow`, the `want_publish_if` string, the image-job rules, fixtures `img_base` and the `imutate` cases) to rules 1 to 11 in plan.md. Fold the `DILU_RUNNER:` digest into `dilu_digests`. Each rule gets a passing fixture and a mutation that fails with its tag. Covers AC-003, AC-004, AC-005, AC-016, AC-025.
- [ ] T009 [US1] Add the login-script text checks (`--password-stdin`, `::add-mask::`, no `set -x`, no token printed, `BWS_ACCESS_TOKEN` guard, exit 1 when both keys fail) to `tests/repo.sh`. Covers AC-026.

## Phase 4: User Story 2 - a pull request checks only what it changes, with no secrets (P1)

**Goal**: PR runs build and smoke the changed images and hold no credential.
**Independent test**: `bash tests/repo.sh` mutation cases for rules 3 to 6 fail as expected.

- [ ] T010 [P] [US2] In `tests/detect-images.sh` add the `pull_request` mode case: one changed folder selects only that image (AC-006).
- [ ] T011 [US2] In `tests/repo.sh` add mutations proving `build` fails the check when it gains `environment:`, any `secrets.` reference, a `docker login` or a `docker push`, and when a `${{` appears in a `run:` block (AC-007, AC-008). Check that the smoke step runs `smoke.sh` only when present and has no `|| true`.

## Phase 5: User Story 3 - the owner rebuilds an image by hand (P2)

**Goal**: `workflow_dispatch` with an empty or named `image` input.
**Independent test**: `bash tests/detect-images.sh`.

- [ ] T012 [US3] In `tests/detect-images.sh` cover AC-009, AC-010, AC-011: named image, empty input, unknown folder, folder without Dockerfile, invalid name. Fix `scripts/ci/detect-images.sh` until they pass.

## Phase 6: User Story 4 - adding an image is adding a folder (P2)

**Goal**: no workflow, script or test edit for a new image.
**Independent test**: a name that exists only in the test's Dockerfile list is selected; Dependabot's glob covers it.

- [ ] T013 [P] [US4] In `tests/detect-images.sh` cover AC-012, AC-013, AC-024: names with a space, newline, uppercase, leading dash or underscore, `..`, one character and 64 characters each exit 1 and print the name.
- [ ] T014 [P] [US4] Change the docker entry of `.github/dependabot.yml` to `directories: ['/docker-images/*']` (FR-015).
- [ ] T015 [US4] Update `check_dependabot` and its fixtures in `tests/image.sh` to accept the `directories` glob form; add failing fixtures for a missing glob, `/` and a stale `/images/...` path.

## Phase 7: User Story 5 - gh-runner moves to Docker Hub, the VM follows in PR 2 (P1)

**Goal**: first publish in PR 1, VM re-pin in PR 2.
**Independent test**: PR 1 leaves `tests/vm-runner.sh` green unchanged; PR 2 turns it to docker.io.

- [ ] T016 [US5] Update `README.md` (layout, workflow name, `docker-hub` environment, two-step pin bump, no ghcr statement for the image) and `CLAUDE.md` (image jobs now in `docker-images.yml`). Add the one-line pointer to `specs/006-docker-images` under the title of `specs/002-vm-gh-runner/spec.md`. Do not touch specs 001 or the rest of 002.
- [ ] T017 [US5] Verify PR 1: `bash -n` on `scripts/ci/*.sh` and `tests/*.sh`; run `bash tests/public.sh`, `bash tests/repo.sh`, `bash tests/image.sh`, `bash tests/detect-images.sh`, `bash tests/vm-runner.sh`. Confirm the exec bits (`git ls-files -s` shows 100755 for both new scripts). Report each result.
- [ ] T018 [US5] Owner prerequisites, then merge PR 1 and read the digest from the `publish` summary (AC-014); check the Docker Hub repository is public. Not engineer work; blocks T019. See [quickstart.md](./quickstart.md).
- [ ] T019 [US5] PR 2, from a new branch off `main`: pin `docker.io/sudtanj/gh-runner@sha256:<digest>` at `scripts/vm/runner.sh` line 60; change the message at line 272 to `image pull refused (the Docker Hub repository must be public)`; change the ghcr regexes, stub reference and strings in `tests/vm-runner.sh` (lines 277 to 308, 463) to docker.io; replace the remaining ghcr text in `README.md`; rewrite the "make the package public" step in `specs/002-vm-gh-runner/quickstart.md`. Add a test that no workflow, script, test or README line names `ghcr.io` (AC-015). Do not bump `CONFIG_REV`; check on the first VM run that the container is recreated (plan risk U4).

## Phase 8: Polish

- [ ] T020 Walk the plan's edge-case section and failure-mode table against the final files; fix any row without a test or text check. Run the full test list from T017 once more.

## Dependencies

- T001 then T002. T003 and T004 can run after T001.
- US1: T005 and T006 are parallel and need T004; T007 needs T006; T008 and T009 need T007 and T003.
- US2: T010 needs T004; T011 needs T008.
- US3: T012 needs T004 and T005.
- US4: T013 needs T005; T014 is independent; T015 needs T014 and T002.
- US5: T016 needs T007; T017 needs everything above; T018 needs the PR 1 merge; T019 needs T018. T020 is last for PR 1.

## Parallel example

After T004: T005, T006, T010, T013 and T014 touch different files and can run together.

## Implementation strategy

MVP is Phase 1, Phase 2 and User Story 1 (T001 to T009), which already publishes selectively. Stories 2 to 4 add tests and the Dependabot glob on top. Ship PR 1 as one pull request, because the workflow and its repo tests must change together. PR 2 waits for a real digest.

## Task summary

20 tasks. Setup 2, Foundational 2, US1 5, US2 2, US3 1, US4 3, US5 4, Polish 1.
