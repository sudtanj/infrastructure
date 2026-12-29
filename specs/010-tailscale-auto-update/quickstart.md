# Quickstart: check the weekly Tailscale update

Run these after merge. Read step lines in Loki by run id (step output does not reach the Actions page).

## Before merge (CI, no VM)

CI is green: `test` runs `tests/repo.sh`, which pins both workflows (spec acceptance table).

## 1. First dispatch (AC-010, SC-001)

1. Actions, `gcp-vm-tailscale-update`, Run workflow, ref `main`.
2. The run shows one job `update` that calls `gcp-vm-run`, and the `Run the VM scripts` step ends green.
3. If the step fails at `dilu-env` with an empty token, R1 happened: `secrets: inherit` did not carry the environment secret. Tell the owner; do not work around it in the workflow.

## 2. Second dispatch (SC-001)

The Loki lines for `tailscale` show `binary unchanged` and no `tailscaled` restart.

## 3. Other branch (FR-005)

Dispatch from a branch other than `main`: the called job is skipped and no secret loads.

## 4. Schedule

The next Saturday 20:17 UTC (Sunday 03:17 WIB) run appears under the `schedule` event. If it does not, check the 60 day rule in README.
