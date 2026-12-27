# Tasks: The feiyi image, built from pinned versions and bumped daily

**Input**: [spec.md](./spec.md), [plan.md](./plan.md), [quickstart.md](./quickstart.md)

**Prerequisite**: 006 merged, this branch rebased onto `main` (T003 onward).

**Order**: T001 gates the checker workflow (T015). T002 comes before any checker task. Tests come before the code they check; a test task fails until its code task lands.

**Format**: `- [ ] T### [P?] [US?] Description with file path`. `[P]` means a different file with no dependency on an unfinished task.

Every task: the repo is public (no secret, real GCP identifier, VM name, zone or email in any file or commit message); script and test code uses bash builtins only, with every external tool (`curl`, `gh`, `git`, `gpg`, `jq`, `sha256sum`) inside a wrapper in `scripts/ci/feiyi-io.sh` that tests stub (dilu-runner has none of them); no Docker on the engineer's machine; commit messages end with `Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>`; look up action SHAs at implementation time and pin by SHA with a version comment.

## Phase 1: Prove the mechanism

- [ ] T001 [US3] Live throwaway test, in a scratch public repository (not this one; the owner creates and deletes it). Set up: a workflow with jobs `test` and `build`, triggers `pull_request` and `workflow_dispatch`; a ruleset on the default branch requiring PRs (0 approvals) and checks `test` and `build`; "Allow auto-merge"; Actions allowed to create PRs. Run from a workflow using only `GITHUB_TOKEN` (`contents`, `pull-requests`, `actions` write): push a branch, open a PR, `gh pr merge --auto --squash --match-head-commit <sha>`, dispatch the workflow on the branch. Pass: the PR shows both checks green from the dispatched run and merges by itself; also record whether the merge starts any `push` run (expected: none). Red-then-green on one SHA: make `build` fail on the first dispatch, dispatch again on the same SHA with it passing, and confirm the PR merges (the later green run replaces the earlier red one). Fail: record what happened, stop, and use the plan's fallback appendix. Armed-PR push: enable auto-merge on a PR, then push a second commit to its branch, and record whether it still merges (R12 cites this result). Write the outcome in the PR description; commit nothing from the scratch repository.
- [ ] T002 [US1] Early check of `ADD --checksum` in the real `build` job, before any checker work. On a throwaway branch add `docker-images/addcheck/Dockerfile`: `FROM alpine:3.23`, `ADD --checksum=sha256:<hash> --chmod=755 <immutable Claude Code binary URL>` (hash from the signed manifest, fetched by hand), `RUN test -x` on it and run it with `--version`. Open a draft pull request; the 006 `build` job runs. Pass: `build` is green. Fail: switch plan D6 to the `curl` plus `sha256sum -c` fallback before T004. Never merge; delete the branch and close the pull request.

## Phase 2: Image folder

- [ ] T003 [US1] Create `docker-images/feiyi/` from `/home/paseo/workspace/infrastructure-tools/builder-tools/feiyi/`: copy `entrypoint.sh` and `configure-codex-provider.sh` unchanged, `README.md` trimmed (what it is, env vars, pins, tags, amd64 only), add `.dockerignore`. Not `.platforms`, compose files, `.env.example`, `scripts/`. Do not edit `infrastructure-tools`. Run `tests/public.sh`.
- [ ] T004 [US1] Write `docker-images/feiyi/Dockerfile` to plan D6, including `--chmod=755` on both `ADD` lines and `ENV DISABLE_UPDATES=1`. Hand-pin gh and jadx with a hash (gh's `checksums.txt`, jadx's current hash from the source Dockerfile) and keep their current versions. Check the apk package names against Alpine 3.23 with `wget` if unsure.
- [ ] T005 [P] [US1] Create `docker-images/feiyi/versions.env` and `tags` (plan data contracts). Resolve the seed on the day with the 72-hour rule, by hand until T010 exists, then confirm with `feiyi-resolve.sh` output.
- [ ] T006 [US1] Write `docker-images/feiyi/smoke.sh` to plan D7 (including `test -x` on `claude`).

## Phase 3: Tests first

- [ ] T007 [P] [US1] Create `tests/image-inputs.sh` with every row of the plan; it sources `scripts/ci/image-inputs.sh`.
- [ ] T008 [P] [US2] Create `tests/feiyi-resolve.sh` with every row of the plan; it sources `scripts/ci/feiyi-resolve.sh`, `feiyi-pins.sh` and `feiyi-io.sh` and replaces `io_now` and the `io_*` wrappers with stubs that print canned lines.
- [ ] T009 [P] [US2] Create `tests/feiyi-propose.sh` with the propose and backstop rows, including the PR identity rows (cross-repository PR with the same head name ignored, other author, other head SHA, bad number, three-path file list), the ruleset rows, the dispatch-decision rows with red-then-green on one SHA, the rerun-with-an-unmerged-bump row (tree equals the remote branch, existing PR accepted, not red), the ruleset integration-id rows, the 404 versus 500 registry rows and the `Accept` list check. Stub `io_gh_*` and `io_git_*`.

## Phase 4: Scripts

- [ ] T010 [US2] Create `scripts/ci/feiyi-pins.sh` (sourced, with bash-arithmetic version compare), `scripts/ci/feiyi-io.sh` (sourced, every wrapper of the plan, every `curl` fully hardened) and `scripts/ci/feiyi-resolve.sh` (755) to D3 until `tests/feiyi-resolve.sh` passes. The wrappers cannot run here: say so in the report; the first live run proves them (R6).
- [ ] T011 [P] [US1] Create `scripts/ci/image-inputs.sh` (755) to D5 until `tests/image-inputs.sh` passes. Add it to the select-all list in `scripts/ci/detect-images.sh` and a row in `tests/detect-images.sh`.
- [ ] T012 [US2] Create `scripts/ci/feiyi-propose.sh` (755) to D4 and `scripts/ci/feiyi-backstop.sh` (755) to D2 until `tests/feiyi-propose.sh` passes. Add the `io_gh_*`, `io_git_*` and `io_registry_status` wrappers to `feiyi-io.sh`. Errors print upstream values only after validation and with `%q`.

## Phase 5: Workflows

- [ ] T013 [US1] Extend `tests/repo.sh` to the plan's rules, each with a passing fixture and a mutation, including the `curl` flag rule over `scripts/ci/*.sh`, the `scope` job, the job `if:` and the `GH_TOKEN` placement. Apply the plan's D10 amendments as explicit, commented amendments of 002 FR-021 and of the one-digest rules, not silent edits: (1) the `workflow_dispatch` rule near `tests/repo.sh:572` becomes "allowed in a workflow holding `vm-setup` only if the `vm-setup` job's `if:` excludes dispatch events" (the guard rules near `:828-834` already pin that `if:`); update the mutation rows near `:838-854` (the "workflow_dispatch next to vm-setup" row now passes with the guard intact; add a row where the guard admits dispatch and it fails). (2) Exempt the job named `scope` in `ci.yml`, and only it, from the dilu-runner container and digest rules near `:455`, `:539` and `:616`, with mutation rows (another job without a container fails; `scope` in another workflow fails). Update the 006 fixtures that hard-code the `pull_request` paths.
- [ ] T014 [US1] Edit `.github/workflows/docker-images.yml` per the plan Files row: `pull_request` without `paths:`, push paths gain `scripts/ci/image-inputs.sh`, `image-inputs.sh` call, `tags.txt` on `main`, extra-tag loop behind the `ls-remote` check (failure counts as different), anonymous inspect of the extra tags, `df -h` summary line. Edit `.github/workflows/ci.yml`: add `workflow_dispatch:` (leave the `vm-setup` `if:` untouched so it still excludes dispatch) and the inline `scope` job of D9 (`runs-on: ubuntu-24.04`, no container, `permissions: contents: read`).
- [ ] T015 [US2] Create `.github/workflows/feiyi-versions.yml` to D1. Reuse the checkout action SHA from `docker-images.yml`. Skip until T001 passes.
- [ ] T016 [US1] Mutate each `repo.sh` rule against the new workflows and scripts (a `secrets.` reference, a `pull_request` trigger, `${{` in `run:`, a `latest` literal in `publish`, `paths:` back on `pull_request`, a `curl` without `--max-filesize`, the job `if:` removed, `GH_TOKEN` on a non-`gh` step) and confirm each fails.

## Phase 6: Docs and constitution

- [ ] T017 Amend `.specify/memory/constitution.md` to 1.5.0 with the two paragraphs of the plan, including the Principle I exception that names job `scope` of `ci.yml` (bare `ubuntu-24.04`, `contents: read`, no secret) next to job `check`, and a note that the 002 FR-021 dispatch rule is amended (D10); update the version and amended date.
- [ ] T018 Update `README.md` (image, pins, tags, checker, owner steps, runbook including the daily-red note) and `CLAUDE.md` (the container-less `check` job). Touch no other doc.

## Phase 7: Verify and owner steps

- [ ] T019 `bash -n` on `scripts/ci/*.sh`, `tests/*.sh`, `docker-images/feiyi/*.sh`; run every `tests/*.sh`; confirm mode 100755 on new scripts; confirm the diff touches no `scripts/vm/`, no `docker-images/gh-runner/`, nothing in `infrastructure-tools`. Report each result.
- [ ] T020 Owner: quickstart steps 8 to 13 in order: merge 007 and confirm the first feiyi publish and its tags (AC-003); the manual run on `main` that proves the wrappers; the throwaway downgrade bump with `FEIYI_AUTOMERGE` unset, which proves `io_gh_pr_list` (real author string), `io_gh_check_runs` and `io_gh_required_checks` live; required checks, the rerun, auto-merge setting and `FEIYI_AUTOMERGE`; then watch the first auto-merged bump (AC-008, 014, 017, 020). Record the outcome in the pull request.

## Dependencies

- T001 first for T015 only; T002 first for T004; T003 to T014 may proceed in parallel with T001.
- T003, T004 first; T005, T007, T008, T009 in parallel after; T006 needs T005.
- T010 needs T008. T011 needs T007 and T010 (the tags grammar lives in `feiyi-pins.sh`). T012 needs T009, T010. T013 needs T004, T005, T006.
- T014 needs T011, T013. T015 needs T001, T012, T013. T016 needs T014, T015.
- T017, T018 need T016. T019 needs all before it. T020 needs T019.

## Implementation strategy

One pull request for T003 to T019. MVP is T003 to T007, T010, T011, T014 (feiyi publishes from pinned versions); the checker follows once T001 passes. T020 is the owner's, in that order, because required checks cannot exist before `test`, `build` and `scope` have each reported once.

## Task summary

20 tasks: proof 2, image folder 4, tests 3, scripts 3, workflows 4, docs 2, verify 2.
