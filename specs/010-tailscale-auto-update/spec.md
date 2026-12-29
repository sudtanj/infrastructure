# Feature Specification: Weekly Tailscale update on the GCP VM

**Feature Branch**: `010-tailscale-auto-update`

**Created**: 2026-12-29

**Status**: Draft. Builds on `008-vm-run` and `009-gcp-vm-init`.

**Input**: User description: "keep Tailscale up to date on the GCP free-tier VM: run the tailscale script on a schedule"

## Who and why

The reader is the repository owner, who runs one free-tier GCP VM with Tailscale installed as a host binary. Nothing updates that binary today. The owner has to remember to tick `tailscale` in `gcp-vm-run` by hand.

`scripts/gcp-vm/tailscale.sh` already does the work. Its `binary` step asks pkgs.tailscale.com for the latest version (gated by `check_minutes=720`), verifies the sha256, swaps the binary and restores the `.bak` files if the new one fails. A node that is already current prints `unchanged` and does not restart `tailscaled`. So the feature is only a trigger: run that script once a week.

## Clarifications

### Session 2026-12-29 (owner decisions, not open for debate)

- **Schedule**: weekly, Sunday 03:17 WIB, which is `cron: '17 20 * * 6'` in UTC (Saturday 20:17).
- **Shape**: a new workflow `.github/workflows/gcp-vm-tailscale-update.yml` with `schedule` and `workflow_dispatch`. It calls `gcp-vm-run.yml` as a reusable workflow with `tailscale: true`, `feiyi: false`, `runner: false`. `gcp-vm-run.yml` gains `on: workflow_call` with the same three boolean inputs and keeps `workflow_dispatch`. The SSH and secret steps are not copied.
- **Alert**: a failed scheduled run emails the person who last changed the cron line. Nothing else is added.
- **Release**: after review and green CI the lead merges and test-dispatches the new workflow.

### Session 2026-12-29 (engineer calls)

- **The caller passes the secret.** GitHub's reusable-workflow docs say that for an environment secret "the caller workflow must still pass the secret", even when the called job declares `environment`. The caller therefore sets `secrets: inherit`. The repository holds one secret, `BWS_ACCESS_TOKEN` (constitution II), so nothing else can travel. The brief assumed the environment alone was enough; plan.md records why it is not.
- `tailscale.sh` is not changed (no gap found; plan.md "Gap check").

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Tailscale updates itself every week (Priority: P1)

Once a week the workflow runs `tailscale.sh` on the VM. A newer Tailscale is installed and verified. A current one is left alone.

**Independent Test**: dispatch `gcp-vm-tailscale-update` on `main` and read the step lines in Loki.

**Acceptance Scenarios**:

1. **Given** the workflow on `main`, **When** the Saturday 20:17 UTC cron fires, **Then** one run of `gcp-vm-run` starts with only the tailscale script ticked.
2. **Given** a node on the latest version, **When** the run ends, **Then** the `binary` step reports `unchanged` and `tailscaled` is not restarted.
3. **Given** a failed run, **When** it ends red, **Then** GitHub emails the person who last changed the cron line.

### User Story 2 - Updates never collide with a deploy (Priority: P1)

A scheduled run waits in the `vm-setup` concurrency group behind a push deploy or a hand-run script and is never cancelled by one.

**Acceptance Scenarios**:

1. **Given** `vm-setup` running, **When** the cron fires, **Then** the update queues and starts after it.

### User Story 3 - The manual path is unchanged (Priority: P2)

`gcp-vm-run` still dispatches by hand with its three checkboxes, only from `main`.

### Edge Cases

- Dispatch of the new workflow from a branch other than `main`: the called job's `if:` skips it and no secret loads.
- No push or other activity for 60 days: GitHub disables scheduled workflows in a public repository. The README says to re-enable it (any commit or the Actions tab).
- The cron fires late under GitHub load: harmless, the script is idempotent.
- pkgs.tailscale.com is down: the `binary` step reports and leaves the running binary alone; the run is red and the owner is emailed.
- A person adds `feiyi: true` to the caller: `tests/repo.sh` fails.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: `gcp-vm-tailscale-update.yml` triggers on `schedule` (one cron, `17 20 * * 6`) and `workflow_dispatch` (no inputs), nothing else.
- **FR-002**: It has one job, which calls `./.github/workflows/gcp-vm-run.yml` with exactly `tailscale: true`, `feiyi: false`, `runner: false` and `secrets: inherit`.
- **FR-003**: Workflow and job `permissions` are `contents: read` and nothing else.
- **FR-004**: `gcp-vm-run.yml` triggers are exactly `workflow_dispatch` and `workflow_call`. The `workflow_call` inputs are the same three booleans, default false, in the same order.
- **FR-005**: The called job keeps `if: github.ref == 'refs/heads/main'`, `environment: vm`, the `vm-setup` concurrency group with `cancel-in-progress: false`, and its `DILU_KEYS` expression. A tailscale-only run loads six keys: `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`, `TAILSCALE_OAUTH_CLIENT_SECRET`, `TAILSCALE_TAGS`.
- **FR-006**: README documents the schedule, the 60-day disabling, and the email alert.
- **FR-007**: No real project ID, VM name, zone, email, tailnet name or IP appears in any file.

## Acceptance Criteria

| ID | Criterion | Test (`tests/repo.sh`) |
|---|---|---|
| AC-001 | New workflow has only `schedule` and `workflow_dispatch`, no inputs | `tsu-trigger` |
| AC-002 | The cron is `17 20 * * 6` and only one | `tsu-cron` |
| AC-003 | The job calls `gcp-vm-run.yml` with tailscale true, feiyi false, runner false | `tsu-call` |
| AC-004 | The caller passes the secret with `secrets: inherit`, and holds no other key | `tsu-call` |
| AC-005 | Permissions are `contents: read` at workflow and job level | `tsu-perms` |
| AC-006 | `gcp-vm-run.yml` triggers are `workflow_dispatch` and `workflow_call`; call inputs match the dispatch inputs | `vmrun-trigger`, `vmrun-call` |
| AC-007 | The called job keeps its `main` guard, environment, concurrency group and exact key list | `vmrun-if`, `vmrun-env`, `vmrun-concurrency`, `vmrun-keys` |
| AC-008 | `tailscale.sh` is unchanged and still idempotent | `tests/gcp-vm-init.sh` (existing) |
| AC-009 | README names the schedule, the 60-day rule and the email alert | review (text, no automated test) |
| AC-010 | The scheduled run reaches the VM and ends green | live: the lead's test dispatch (Principle V, last clause) |

### Gaps against Principle V

AC-009 is review only. AC-010 needs the live VM and `BWS_ACCESS_TOKEN`; `tests/repo.sh` pins the workflow text that guards it.

## Success Criteria *(mandatory)*

- **SC-001**: One test dispatch on `main` ends green and a second ends green with `binary ... unchanged`.
- **SC-002**: Over the first four weekly runs the owner runs no Tailscale update by hand.

## Non-Goals

- Updating feiyi or the runner on a schedule.
- Notifications beyond the GitHub email.
- A schedule for any other script, or a configurable cron.
- Any change to `tailscale.sh`.

## Assumptions

- The VM is up at Sunday 03:17 WIB; a stopped VM makes the run red.
- Anyone who edits the cron line accepts the failure emails.

## Risks

- **R1**: `secrets: inherit` may not resolve environment-only secrets. The docs require the caller to pass the secret, and issue actions/runner#4453 reports a case that depends on `inherit`. A wrong guess shows as an empty token and a red run at the first test dispatch. Fallback: a repository-level copy of `BWS_ACCESS_TOKEN`, which the owner decides.
- **R2**: A scheduled run restarts `tailscaled` when it updates the binary, which drops the tailnet for a few seconds, once.

## Owner steps

1. Merge after green CI.
2. Dispatch `gcp-vm-tailscale-update` on `main` twice (quickstart.md).
