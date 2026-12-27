# Quickstart: check that vm-run works

Placeholders only. Every live check runs after the pull request merges, because GitHub shows a `workflow_dispatch` workflow only once its file is on the default branch.

## Before merge (CI, no VM)

The `test` job runs `tests/repo.sh` in dilu-runner and must print its `ok` line. Also check:

- `git diff <base> -- .github/workflows/ci.yml` prints nothing.
- `tests/public.sh` is green.
- Security L6, one time: `scripts/vm/runner.sh` passes the registration token to the registration command unchanged (no base64, no splitting) and never prints it, so GitHub's exact-value masking holds.

Do not run suites on the 1 GB VM.

## 1. Read back the owner settings

In the repository settings:

- Environments, `vm`: deployment branches set to "Selected branches", exactly `main`, with no wildcard and no tag pattern. A required reviewer is optional. `BWS_ACCESS_TOKEN` is the only secret.
- Secrets and variables, Actions: no repository-level secret.
- Rulesets, for `main`: pull request required, force push and deletion blocked, the `test` check required, no bypass for write or admin roles. This ruleset is the real control against someone editing `vm-run.yml` and `tests/repo.sh` together; the drift test catches accidental drift only.
- Least privilege: `GH_RUNNER_PAT` is scoped to the runner repository only, with Administration only; the VM's service account for IAP SSH has IAP-SSH rights only.

## 2. Branch with the guard removed is refused (security H1, AC-022)

1. Push a throwaway branch from `main` that deletes the `if:` line of the `vm-run` job.
2. Actions, `vm-run`, Run workflow, choose that branch, tick `runner`. Run.
3. Expect GitHub to refuse the deployment ("branch not allowed to deploy to vm") before any step runs, and no secret loads.
4. Delete the branch.

If a step runs, stop: the `vm` environment's branch limit is wrong. Fix the setting before any further check.

## 3. Run `runner.sh` from `main` (AC-020)

1. Actions, `vm-run`, Run workflow, branch `main`.
2. Tick `runner`. Run.
3. Expect green. The log shows the `vm-runner:` lines reading `unchanged` and no token request while the runner is online.
4. The runner shows online in the runner repository's list.
5. Wall time under 5 minutes (SC-001).

Optional, when the runner is offline or deleted: the same run requests one token, `runner.sh` registers it, the online check passes. Optional, with an expired PAT: the step fails with the helper's code (20) and makes no SSH call.

## 4. Another branch, and the pending-run gate (AC-021, security M4)

1. Push a throwaway branch (the `if:` intact).
2. Run workflow on that branch with `runner` ticked. Expect the job skipped, no step run, no secret loaded.
3. Gate: push a commit to `main` (or have a push run queued behind a running one), and while a `vm-setup` run is pending, dispatch from the throwaway branch. Expect the pending push run to still start. If it does not, the skipped job takes the group. Then move `vm-run` to its own group `vm-run`: change `concurrency.group`, the `vmrun-concurrency` rule and the README note in one change.
4. Delete the branch.

After any dispatch, check in the Actions list that `vm-setup` has run since the last push to `main`.

## 5. Nothing ticked

1. Run workflow on `main`, tick nothing. Run.
2. Expect red in the `Select scripts` step with `vm-run: tick at least one script`. The `Run the VM scripts` step does not start; no Bitwarden or SSH call appears.

## 6. Read the first runs

Read the logs of the first run by hand for any secret value or token fragment (SC-003). After 30 days, count dispatches (SC-002); zero means remove the workflow.

## When a second script is added

Tick both and check the order in the log; make the first fail and check the second never starts (AC-004, 006, 007). These have no earlier check.

## Drift check (any time)

On a scratch branch, change one word in a shared line of the `Run the VM scripts` step. `tests/repo.sh` must fail with `vmrun-drift` and name the line. Discard the branch.
