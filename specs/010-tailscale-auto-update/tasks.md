# Tasks: Weekly Tailscale update on the GCP VM

**Input**: [plan.md](./plan.md), [spec.md](./spec.md), [quickstart.md](./quickstart.md). The workflow text in plan.md "Interfaces" is the frozen contract. If a task must change it, edit plan.md in the same commit.

**Tests**: constitution V. The rules and fixtures (T001) land with the workflows they pin, in one pull request.

## Rules for every task

- Principle VI: no real project ID, VM name, zone, email, tailnet name or IP in any file, fixture, commit or PR text.
- The dev machine has 1 GB: no Docker, no builds, no `tests/repo.sh` run. Check syntax with `bash -n`; push and read the `test` job in CI.
- `tests/repo.sh` runs in dilu-runner: bash 5.3 builtins only. No `grep`, `sed`, `awk`, `cat`, `compgen`, `mkdir`, `rm`.
- Do not edit `scripts/gcp-vm/tailscale.sh` (plan "Gap check"), the constitution, or `specs/` outside `specs/010-tailscale-auto-update/`.
- Prose: no em dashes, no filler. Commits end with the Co-Authored-By line. Never push to `main`; do not merge.

## Phase 1: Workflows and tests

- [ ] T001 [US1, US2, US3] Pin the new shape in `tests/repo.sh`.

  **Goal**: AC-001 to AC-007.

  **Build**: the `tests/repo.sh` changes of plan.md, with one mutation fixture per rule (`vr_mut`, `vr_fail`, `must_fail` style; each fixture must change the text).

  **Acceptance criteria**: the new rules fail on the old `gcp-vm-run.yml` (no `workflow_call`) and pass on the files of T002 and T003.

- [ ] T002 [US3] Add `on: workflow_call` to `.github/workflows/gcp-vm-run.yml`.

  **Build**: the block of plan.md "Interfaces". Nothing else in the file changes.

  **Acceptance criteria**: `git diff` of the file is the added block only; `vmrun-*` rules pass.

- [ ] T003 [US1, US2] Create `.github/workflows/gcp-vm-tailscale-update.yml` from the frozen text.

  **Acceptance criteria**: `tsu-*` rules pass; the generic workflow scan passes.

## Phase 2: Docs

- [ ] T004 [US1] Update `README.md`: the `gcp-vm-run` section (`workflow_call`, the new workflow), the Layout list, the schedule, the 60-day disabling and the email alert.

  **Acceptance criteria**: AC-009 by review; `tests/public.sh` passes.

## Phase 3: Verify and ship

- [ ] T005 `bash -n tests/repo.sh`; `bash tests/public.sh`; `bash tests/gcp-vm-init.sh` (unchanged script, about 3 minutes). Push the branch; read the CI run with `gh run list` and `gh run view` until green.

- [ ] T006 [OWNER] The lead merges and dispatches the new workflow twice (quickstart 1 to 3). An agent does not merge.

## Dependencies

T001, T002 and T003 land in one push. T004 is independent. T005 follows all three. T006 follows a green T005.
