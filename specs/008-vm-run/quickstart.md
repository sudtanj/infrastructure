# Quickstart: check that vm-run works

Placeholders only. `<repo>` is this repository. Every live check runs after the pull request merges, because GitHub shows a `workflow_dispatch` workflow only once its file is on the default branch.

## Before merge (CI, no VM)

The `test` job runs `tests/repo.sh` and `tests/vm-run.sh` in dilu-runner. Both must print their `ok` line. Also check:

- `git diff <base> -- .github/workflows/ci.yml` prints nothing.
- `tests/public.sh` is green.

Do not run these on the 1 GB VM.

## 1. Read back the settings (owner)

In the repository settings:

- Environments, `vm`: deployment branches are limited to `main`, and `BWS_ACCESS_TOKEN` is the only secret.
- Secrets and variables, Actions: no repository secret.

The job `if:` is the first layer; this limit is the second, and it is the only one that stops a branch author who edits the workflow file on their own branch.

## 2. Run `runner.sh` from `main` (AC-020)

1. Actions, `vm-run`, Run workflow, branch `main`.
2. Tick `scripts/vm/runner.sh`. Run.
3. Expect: green. The log shows `vm-run: selected scripts/vm/runner.sh`, `vm-run: running scripts/vm/runner.sh`, `vm-runner:` lines reading `unchanged`, and no token request while the runner is online.
4. In the repository's runner list the runner shows online.
5. Wall time under 5 minutes (SC-001).

Optional, when the runner is offline or deleted: the same run requests one token, `runner.sh` registers it, the online check passes.

## 3. Run from another branch (AC-021)

1. Push a throwaway branch.
2. Run workflow, pick that branch, tick the script. Run.
3. Expect: the `vm-run` job is skipped, no step runs, no secret loads.
4. Repeat while a push run waits in the group, and check that the waiting run still starts. If it does not, a skipped job claims the group; record it as a risk.

## 4. Run with nothing ticked

1. Run workflow on `main`, tick nothing. Run.
2. Expect: red in the `Select scripts` step with `tick at least one script`. The `Run the VM scripts` step does not start. No Bitwarden or SSH call appears in the log.

## 5. Record the dispatch input limit

Read GitHub's current documentation for `workflow_dispatch` inputs and record the maximum input count. The plan and `tests/repo.sh` assume 25. If it differs, change the constant in `tests/repo.sh` and the plan in one commit.

## 6. Read the first runs

Read the logs of the first run by hand for any secret value or token fragment (SC-003). After 30 days, count dispatches (SC-002); zero means remove the workflow.

## Drift check (any time)

In a scratch branch, change one word in one of the shared lines of `vm-run.yml` (for example the `exit "$vrc"` line). `tests/repo.sh` must fail with `vmrun-drift` and name the line. Discard the branch.
