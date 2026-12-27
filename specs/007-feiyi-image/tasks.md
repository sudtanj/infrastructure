# Tasks: The feiyi image, built from pinned versions and bumped daily

**Input**: [spec.md](./spec.md), [plan.md](./plan.md), [quickstart.md](./quickstart.md)

**Prerequisite**: 006 merged, this branch rebased onto `main` (T002 onward).

**Order**: T001 gates the workflow tasks. Tests come before the code they check; a test task fails until its code task lands.

**Format**: `- [ ] T### [P?] [US?] Description with file path`. `[P]` means a different file with no dependency on an unfinished task.

Every task: the repo is public (no secret, real GCP identifier, VM name, zone or email in any file or commit message); tests use bash builtins only (dilu-runner has no coreutils, `curl`, `git`, `gpg`); no Docker on the engineer's machine; commit messages end with `Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>`; look up action SHAs at implementation time and pin by SHA with a version comment.

## Phase 1: Prove the mechanism

- [ ] T001 [US3] Live throwaway test, in a scratch public repository (not this one; the owner creates and deletes it). Set up: a workflow with jobs `test` and `build`, triggers `pull_request` and `workflow_dispatch`; a ruleset on the default branch requiring PRs (0 approvals) and checks `test` and `build`; "Allow auto-merge"; Actions allowed to create PRs. Run from a workflow using only `GITHUB_TOKEN` (`contents`, `pull-requests`, `actions` write): push a branch, open a PR, `gh pr merge --auto --squash`, dispatch the workflow on the branch. Pass: the PR shows both checks green from the dispatched run and merges by itself; also record whether the merge starts any `push` run (expected: none). Fail: record what happened, stop, and use the plan's fallback appendix. Write the outcome in the PR description; commit nothing from the scratch repository.

## Phase 2: Image folder

- [ ] T002 [US1] Create `docker-images/feiyi/` from `/home/paseo/workspace/infrastructure-tools/builder-tools/feiyi/`: copy `entrypoint.sh` and `configure-codex-provider.sh` unchanged, `README.md` trimmed (what it is, env vars, pins, tags, amd64 only), add `.dockerignore`. Not `.platforms`, compose files, `.env.example`, `scripts/`. Do not edit `infrastructure-tools`. Run `tests/public.sh`.
- [ ] T003 [US1] Write `docker-images/feiyi/Dockerfile` to plan D6. Hand-pin gh and jadx with a hash (gh's `checksums.txt`, jadx's current hash from the source Dockerfile) and keep their current versions. Check the apk package names against Alpine 3.23 with `wget` if unsure.
- [ ] T004 [P] [US1] Create `docker-images/feiyi/versions.env` and `tags` (plan data contracts). Resolve the seed on the day with the 72-hour rule, by hand until T009 exists, then confirm with `feiyi-resolve.sh` output.
- [ ] T005 [US1] Write `docker-images/feiyi/smoke.sh` to plan D7.

## Phase 3: Tests first

- [ ] T006 [P] [US1] Create `tests/image-inputs.sh` with every row of the plan; it sources `scripts/ci/image-inputs.sh`.
- [ ] T007 [P] [US2] Create `tests/feiyi-resolve.sh` with every row of the plan; it sources `scripts/ci/feiyi-resolve.sh` and `feiyi-pins.sh` and replaces `now`, `fetch_text`, `fetch_json`, `fetch_hash`.
- [ ] T008 [P] [US2] Create `tests/feiyi-propose.sh` with the propose and backstop rows; stub `gh` and `git` as functions.

## Phase 4: Scripts

- [ ] T009 [US2] Create `scripts/ci/feiyi-pins.sh` (sourced) and `scripts/ci/feiyi-resolve.sh` (755) to D3 until `tests/feiyi-resolve.sh` passes. Verify the key fingerprint and signature flow once on a runner with `gpg` and report it (R6).
- [ ] T010 [P] [US1] Create `scripts/ci/image-inputs.sh` (755) to D5 until `tests/image-inputs.sh` passes. Add it to the select-all list in `scripts/ci/detect-images.sh` and a row in `tests/detect-images.sh`.
- [ ] T011 [US2] Create `scripts/ci/feiyi-propose.sh` (755) to D4 and `scripts/ci/feiyi-backstop.sh` (755) to D2 until `tests/feiyi-propose.sh` passes. Every `curl` has `--proto '=https' --max-redirs 5 --fail --max-time`. Errors print upstream values only after validation and with `%q`.

## Phase 5: Workflows

- [ ] T012 [US1] Extend `tests/repo.sh` to the plan's rules, each with a passing fixture and a mutation; update the 006 fixtures that hard-code the `pull_request` paths.
- [ ] T013 [US1] Edit `.github/workflows/docker-images.yml` per the plan Files row: `pull_request` without `paths:`, push paths gain `scripts/ci/image-inputs.sh`, `image-inputs.sh` call, `tags.txt` on `main`, extra-tag loop behind the `ls-remote` check, anonymous inspect of the extra tags, `df -h` summary line. Add `workflow_dispatch:` to `.github/workflows/ci.yml`.
- [ ] T014 [US2] Create `.github/workflows/feiyi-versions.yml` to D1. Reuse the checkout action SHA from `docker-images.yml`. Skip until T001 passes.
- [ ] T015 [US1] Mutate each `repo.sh` rule against the new workflows (a `secrets.` reference, a `pull_request` trigger, `${{` in `run:`, a `latest` literal in `publish`, `paths:` back on `pull_request`) and confirm each fails.

## Phase 6: Docs and constitution

- [ ] T016 Amend `.specify/memory/constitution.md` to 1.5.0 with the two paragraphs of the plan; update the version and amended date.
- [ ] T017 Update `README.md` (image, pins, tags, checker, owner steps, runbook) and `CLAUDE.md` (the container-less `check` job). Touch no other doc.

## Phase 7: Verify and owner steps

- [ ] T018 `bash -n` on `scripts/ci/*.sh`, `tests/*.sh`, `docker-images/feiyi/*.sh`; run every `tests/*.sh`; confirm mode 100755 on new scripts; confirm the diff touches no `scripts/vm/`, no `docker-images/gh-runner/`, nothing in `infrastructure-tools`. Report each result.
- [ ] T019 Owner: merge 007, confirm the first feiyi publish and its tags (AC-003), then quickstart part two in order, then the first live bump (AC-008, 015, 018). Record the outcome in the pull request.

## Dependencies

- T001 first for T014 only; T002 to T013 may proceed in parallel with it.
- T002, T003 first; T004, T006, T007, T008 in parallel after; T005 needs T004.
- T009 needs T007. T010 needs T006. T011 needs T008, T009. T012 needs T003, T004, T005.
- T013 needs T010, T012. T014 needs T001, T011, T012. T015 needs T013, T014.
- T016, T017 need T015. T018 needs all before it. T019 needs T018.

## Implementation strategy

One pull request for T002 to T018. MVP is T002 to T006, T010, T013 (feiyi publishes from pinned versions); the checker follows once T001 passes. T019 is the owner's, in that order, because required checks cannot exist before `test` and `build` have each reported once.

## Task summary

19 tasks: proof 1, image folder 4, tests 3, scripts 3, workflows 4, docs 2, verify 2.
