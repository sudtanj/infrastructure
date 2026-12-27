# Tasks: One folder per Docker image, published to Docker Hub on change

**Input**: [spec.md](./spec.md), [plan.md](./plan.md), [quickstart.md](./quickstart.md)

**Order**: tests come before the code they check. A test task fails until its code task lands; that is expected.

**Format**: `- [ ] T### [P?] [US?] Description with file path`. `[P]` means a different file with no dependency on an unfinished task.

Every task: the repo is public (no secret, real GCP identifier, VM name or email in any file or commit message); tests use bash builtins only (dilu-runner has no coreutils); no Docker on the engineer's machine; commit messages end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Phase 1: Setup

- [ ] T001 Run `git mv images docker-images`. Change the default `GH_RUNNER_DOCKERFILE` at `scripts/ci/gh-runner-api.sh` line 139 to `docker-images/gh-runner/Dockerfile`. Do not edit anything inside `docker-images/gh-runner/`.
- [ ] T002 [P] Substitute `images/gh-runner` with `docker-images/gh-runner` in `tests/image.sh` with one `sed`-style pass, and make the Dependabot checker accept `directories: ['/docker-images/*']` (one-line change to its directory rule). Add no fixtures. Expect `bash tests/image.sh` to fail only on the Dependabot file until T011.

## Phase 2: Tests first

- [ ] T003 [P] [US1] Create `tests/detect-images.sh`: source `scripts/ci/detect-images.sh`, replace `git`, `has_dockerfile` and `all_images` with functions driven by a table, and add every row of the plan's table (PR and push folder change, zeros/empty/malformed/failed-fetch base, workflow and script edit on PR and push, dispatch named/empty/invalid/unknown, deleted and Dockerfile-less folder, loose file and outside path, nested path, invalid names, newline or space in a name or path, hostile `::error::` name only after the fixed prefix, new valid folder, empty result). Covers AC-001, 002, 004, 008, 012 to 016, 020 to 025. No property loops.
- [ ] T004 [US1] Update `tests/repo.sh` to the new design, changing only what it needs: workflow file name and paths, `want_publish_if`, drop the ghcr, `packages: write` and `github.token` rules, then add rules 1 to 8 from the plan, each with one passing fixture and one mutation, plus the login-script text checks and the step-order checks. Covers AC-003, 005, 006, 007, 009, 010, 011, 019, 026 to 028.

## Phase 3: Foundational

- [ ] T005 Amend `.specify/memory/constitution.md` to 1.4.0 with the one paragraph from the plan across Principles I and II. Drop the `packages: write` and `github.token` text. Leave Principle VII. Update the version line and the amended date.
- [ ] T006 [US1] Create `scripts/ci/detect-images.sh` (mode 755), about 30 lines, to the plan's detection section, until `bash tests/detect-images.sh` passes.

## Phase 4: User Story 1 and 2 - publish changed images; pull requests hold no secret (P1)

**Goal**: a push to `main` publishes only changed images; PR runs build and test them with no credential.
**Independent test**: `bash tests/repo.sh` and `bash tests/detect-images.sh` pass.

- [ ] T007 [P] [US1] Create `scripts/ci/dockerhub-login.sh` (mode 755) to the plan's login section: `bws` at `/usr/local/bin/bws` in the pinned dilu-runner with `--cap-drop ALL --security-opt no-new-privileges`, mask every value, exactly one secret keyed `DOCKERHUB_TOKEN`, `umask 077`, `DOCKER_CONFIG=$RUNNER_TEMP/docker-cfg` appended to `GITHUB_ENV`, `docker login ... --password-stdin` as `sudtanj`.
- [ ] T008 [US1] Create `.github/workflows/docker-images.yml` with the `build` and `publish` jobs exactly as in the plan's workflow section. Reuse the checkout and buildx SHAs from `runner-image.yml`; look up and pin `actions/upload-artifact` and `actions/download-artifact` by SHA with a version comment; use the dilu-runner digest from `ci.yml` for `DILU_RUNNER`. Delete `.github/workflows/runner-image.yml`. Until `bash tests/repo.sh` passes.
- [ ] T009 [US2] Confirm by `bash tests/repo.sh` mutations that `build` fails the check when it gains `environment:`, any `secrets.`, a login or a push, and that `publish` fails when it gains a `docker build`, `smoke.sh` or another `scripts/` call. Fix the workflow or the rules until both directions hold.

## Phase 5: User Stories 3 and 4 - dispatch and adding an image (P2)

- [ ] T010 [US3] Check the dispatch rows pass and that the workflow's `image` input reaches the script only through `env:`.
- [ ] T011 [P] [US4] Change the docker entry of `.github/dependabot.yml` to `directories: ['/docker-images/*']` (FR-015). `bash tests/image.sh` passes.

## Phase 6: User Story 5 - gh-runner on Docker Hub (P1)

- [ ] T012 [US5] Update `README.md` (layout, workflow name, `docker-hub` environment, publish flow, runbook) and `CLAUDE.md` (the image jobs are in `docker-images.yml`). Touch no other doc.
- [ ] T013 [US5] Verify: `bash -n` on `scripts/ci/*.sh` and `tests/*.sh`; run `bash tests/public.sh`, `bash tests/repo.sh`, `bash tests/image.sh`, `bash tests/detect-images.sh`, `bash tests/vm-runner.sh`; confirm mode 100755 for both new scripts; confirm `git diff main` touches no `scripts/vm/` file. Report each result.
- [ ] T014 [US5] Owner step, not engineer work: complete every item in [quickstart.md](./quickstart.md), merge PR 1, and confirm the first `gh-runner` publish, including the anonymous inspect (AC-017). PR 1 is done at this point.

## Follow-up (outside PR 1's acceptance)

- [ ] T015 PR 2 after T014: pin `docker.io/sudtanj/gh-runner@sha256:<digest>` at `scripts/vm/runner.sh` line 60, update the line 272 message and the `ghcr` expectations in `tests/vm-runner.sh`, remove README ghcr text. The PR description states the current ghcr digest for rollback (`sha256:bd41e87bc94edb93991d1bdf612530c629fbf393d0ce7696272d465f9604dd27`) and says to keep the ghcr package until the Docker Hub pin has run stable.

## Dependencies

- T001 first. T002, T003, T005, T007, T011 can then run in parallel.
- T004 needs T001. T006 needs T003. T008 needs T004, T006, T007. T009 and T010 need T008. T012 needs T008. T013 needs all of T001 to T012. T014 needs T013. T015 needs T014.

## Parallel example

After T001: T002, T003, T005, T007 and T011 touch different files.

## Implementation strategy

One pull request for T001 to T013, because the workflow and its repo tests must land together. MVP is T001 to T008. T015 waits for a real digest.

## Task summary

15 tasks: setup 2, tests 2, foundational 2, US1 and US2 3, US3 and US4 2, US5 3, follow-up 1.
