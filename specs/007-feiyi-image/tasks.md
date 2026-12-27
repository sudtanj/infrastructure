# Tasks: The feiyi image, built from pinned versions and bumped daily

**Input**: [spec.md](./spec.md), [plan.md](./plan.md), [quickstart.md](./quickstart.md)

**Prerequisite**: PR 15 (006) merged, this branch rebased onto `main`.

**Order**: tests come before the code they check. A test task fails until its code task lands; that is expected.

**Format**: `- [ ] T### [P?] [US?] Description with file path`. `[P]` means a different file with no dependency on an unfinished task.

Every task: the repo is public (no secret, real GCP identifier, VM name, zone or email in any file or commit message); tests use bash builtins only (dilu-runner has no coreutils, `curl`, `git` or `base64`); no Docker on the engineer's machine; commit messages end with `Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>`; look up action SHAs at implementation time and pin by SHA with a version comment.

## Phase 1: Image folder

- [ ] T001 [US1] Create `docker-images/feiyi/` from `/home/paseo/workspace/infrastructure-tools/builder-tools/feiyi/`: copy `entrypoint.sh` and `configure-codex-provider.sh` unchanged, `README.md` trimmed per the plan, and add `.dockerignore`. Do not copy `.platforms`, compose files, `.env.example` or `scripts/`. Run `tests/public.sh` on the result. Do not edit `infrastructure-tools`.
- [ ] T002 [US1] Write `docker-images/feiyi/Dockerfile` to the plan's Files row and D3, D4: no default on any version `ARG`, `${X:?}` checks, direct downloads with `sha256sum -c` for claude, codex, gh, jadx and feiyi, no installer pipe, no `ADD`, no `INSTALL_*`, amd64 guard. Everything after stage 1 stays as in the source.
- [ ] T003 [P] [US1] Create `docker-images/feiyi/versions.env` (nine keys, plan data contract) with values resolved on the day of implementation from the plan's source table, and `docker-images/feiyi/tags` (`latest`, `claude-${CLAUDE_CODE_VERSION}-codex-${CODEX_VERSION}`).
- [ ] T004 [US1] Write `docker-images/feiyi/smoke.sh` to D5. First read lines 90 to 110 of `src/main.rs` in the feiyi repository (`gh api repos/sudtanj/feiyi/contents/src/main.rs`) and confirm `--help` exits before the daemon starts; if not, drop that check and keep the hash check (R6).

## Phase 2: Tests first

- [ ] T005 [P] [US1] Create `tests/image-meta.sh` with every row of the plan's table; it sources `scripts/ci/image-meta.sh`.
- [ ] T006 [P] [US2] Create `tests/feiyi-resolve.sh` with every row of the plan's table; it sources `scripts/ci/feiyi-resolve.sh` and `scripts/ci/feiyi-pins.sh` and replaces `fetch_text`, `fetch_redirect`, `fetch_hash`.
- [ ] T007 [P] [US3] Create `tests/bot-pr-guard.sh` with every row of the plan's table; it replaces `pr_files` and `file_at`.
- [ ] T008 [US1] Extend `tests/repo.sh` to the plan's list: guard-workflow carve-out, `feiyi-versions.yml` rules, image workflow rules (no `paths:` on `pull_request`, `image-meta.sh`, `tags.txt`, no literal `latest` in publish, extra-tag loop order), feiyi folder text rules. Each rule gets a passing fixture and a mutation. Update the 006 fixtures that hard-code the `pull_request` paths.

## Phase 3: Foundational scripts

- [ ] T009 [US1] Create `scripts/ci/image-meta.sh` (755) to D6 until `tests/image-meta.sh` passes.
- [ ] T010 [P] [US2] Create `scripts/ci/feiyi-pins.sh` (the grammar, sourced) and `scripts/ci/feiyi-resolve.sh` (755) to D3, D4 until `tests/feiyi-resolve.sh` passes. Writes the candidate and `changed` only after every value validated.
- [ ] T011 [P] [US3] Create `scripts/ci/bot-pr-guard.sh` (755) to D2 until `tests/bot-pr-guard.sh` passes. Pagination through `gh api --paginate`; rename sources checked; names printed with `%q` behind a fixed prefix.
- [ ] T012 [P] [US2] Create `scripts/ci/github-app-token.sh` (755) to D1, modelled on `scripts/ci/dockerhub-login.sh`. Exactly two entries with the expected keys; mask before use; key by process substitution; token request scoped to this repository and two permissions; `--max-time 20` on every call; no `set -x`.
- [ ] T013 [US2] Create `scripts/ci/open-bump-pr.sh` (755): validate the candidate against `feiyi-pins.sh`; reuse the open pull request or recreate a stale branch; update `versions.env` by API only when content differs; create the pull request; enable squash auto-merge on it only. Add stub-`gh` rows to `tests/feiyi-resolve.sh` or a new `tests/open-bump-pr.sh`.

## Phase 4: Workflows

- [ ] T014 [US1] Edit `.github/workflows/docker-images.yml` per "Changes to `docker-images.yml`": drop `paths:` on `pull_request`; call `image-meta.sh`; write `tags.txt` on `main`; extra-tag push and anonymous inspect in `publish`. Until `tests/repo.sh` passes.
- [ ] T015 [US2] Create `.github/workflows/feiyi-versions.yml` per the contract. Reuse the checkout and artifact action SHAs from `docker-images.yml`; the dilu-runner digest from `ci.yml`.
- [ ] T016 [US3] Create `.github/workflows/bot-pr-guard.yml` per the contract.
- [ ] T017 [US1] Confirm `tests/repo.sh` mutations in both directions for the new workflows (a secret in `resolve`, `ref:` in the guard checkout, `${{` in a `run:`, a pull request trigger in `feiyi-versions.yml`, a `latest` literal in `publish`). Fix workflow or rule until both hold.

## Phase 5: Docs and constitution

- [ ] T018 Amend `.specify/memory/constitution.md` to 1.5.0 with the two paragraphs of the plan; update the version line and amended date.
- [ ] T019 Update `README.md` (feiyi image, pin and tag model, checker, guard, environments, runbook) and `CLAUDE.md` (the new container-less jobs). Touch no other doc.

## Phase 6: Verify

- [ ] T020 `bash -n` on `scripts/ci/*.sh`, `tests/*.sh` and `docker-images/feiyi/*.sh`; run `tests/public.sh`, `repo.sh`, `image.sh`, `detect-images.sh`, `image-meta.sh`, `feiyi-resolve.sh`, `bot-pr-guard.sh`, `vm-runner.sh`; confirm mode 100755 on every new script; confirm the diff touches no `scripts/vm/`, no `docker-images/gh-runner/` and nothing in `infrastructure-tools`. Report each result.
- [ ] T021 Owner, not engineer: quickstart part one, merge 007, confirm the first feiyi publish and the three tags (AC-003).
- [ ] T022 Owner: quickstart part two, then the live loop test of the quickstart (AC-007, 012, 017; R2, R3). Record the outcome of R2 and R3 in the pull request.

## Dependencies

- T001 and T002 first. T003, T005, T006, T007 in parallel after that; T004 needs T003.
- T008 needs T002, T003, T004. T009 needs T005. T010 needs T006. T011 needs T007. T012 independent. T013 needs T010.
- T014 needs T008, T009. T015 needs T008, T010, T012, T013. T016 needs T008, T011. T017 needs T014 to T016.
- T018 and T019 need T017. T020 needs all before it. T021 needs T020. T022 needs T021.

## Parallel example

After T002: T003, T005, T006 and T007 touch different files. After T008: T009, T010, T011, T012 touch different files.

## Implementation strategy

One pull request for T001 to T020: the workflows and their `repo.sh` rules must land together. MVP is T001 to T004, T009, T014 (feiyi publishes from pinned versions; the checker follows). T021 and T022 are the owner's, in that order, because the required checks cannot exist before `guard` is on `main`.

## Task summary

22 tasks: image folder 4, tests 4, scripts 5, workflows 4, docs 2, verify 3.
