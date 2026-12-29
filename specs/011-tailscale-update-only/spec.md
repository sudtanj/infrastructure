# Feature Specification: Weekly Tailscale run changes nothing when the VM is current

**Feature Branch**: `011-tailscale-update-only`

**Created**: 2026-12-29

**Status**: Draft. Builds on `010-tailscale-auto-update`.

**Input**: owner: "make sure it won't do any deploy if the version on the vm already latest"

## Who and why

The reader is the repository owner. The weekly workflow runs `tailscale.sh`, and that script converges the whole host on every run. On a current node it still repairs the bind mount, may restart `systemd-resolved` for DNS64, rewrites sysctl and the unit file when they drift, and runs `tailscale set --advertise-exit-node=true`. The owner wants the weekly run to do none of that when there is no new version. It should check the version, log, and stop.

## Clarifications

### Session 2026-12-29 (owner decision)

- A weekly run on a node that already has the latest version makes no change on the VM: no restart of `tailscaled` or `systemd-resolved`, no write to the unit file, sysctl or DNS config, no `tailscale set`, no `tailscale up`.

### Session 2026-12-29 (engineer calls)

- **Mode flag, not a key.** `tailscale_update_only` is a `workflow_call` input and reaches the script as the header `TAILSCALE_UPDATE_ONLY=1`. It is not a Bitwarden key, so `DILU_KEYS` does not change. The weekly caller sets it. A manual `gcp-vm-run` dispatch has no such input and keeps the full converge.
- **Version unknown means skip, exit 0.** If the latest version cannot be read (pkgs.tailscale.com down) on a node that has Tailscale, an update-only run logs a warning, says it skipped, and exits 0. The old behaviour is the same, except that the old run went on to converge. A red weekly run over a package-host outage is noise, and the next week retries.
- **Not installed means converge.** An update-only run on a node without a working binary runs the full converge, so it can still install.
- **One fetch.** The update-only check reads the version JSON once and the `binary` step reuses the result.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - A current node is left alone (Priority: P1)

**Acceptance Scenarios**:

1. **Given** the latest version installed, **When** the weekly run executes, **Then** the script says `update skipped: already latest`, exits 0 and makes no change listed above.
2. **Given** a version check under 720 minutes old, **When** an update-only run executes, **Then** it says `update skipped: checked recently` and makes no request.
3. **Given** pkgs.tailscale.com unreachable and Tailscale installed, **When** the weekly run executes, **Then** it says `update skipped: cannot determine the latest version` and exits 0.

### User Story 2 - A new version still installs (Priority: P1)

**Acceptance Scenarios**:

1. **Given** an older version installed, **When** the weekly run executes, **Then** the full converge runs as before, including the update with its `.bak` restore.
2. **Given** no binary, **When** an update-only run executes, **Then** the full converge runs.

### User Story 3 - The manual path is unchanged (Priority: P2)

A `gcp-vm-run` dispatch with `tailscale` ticked converges in full, whatever the version.

### Edge Cases

- `TAILSCALE_UPDATE_ONLY` holds anything but `1`: treated as off.
- The bind mount is not exec on a rebooted host: the version read fails, the binary looks absent, and the full converge runs (safe direction).
- The node is not logged in and the key is missing, with the latest version installed: the run skips and exits 0. The precheck error appears on the next full converge.
- A lost DNS64 config on an IPv6-only VM: the version fetch fails and the run skips. A manual full converge repairs it.

## Requirements *(mandatory)*

- **FR-001**: `tailscale.sh` reads `GCPVM_IN_TAILSCALE_UPDATE_ONLY`, copies it out and unsets it with the other headers.
- **FR-002**: With the flag on and a working binary installed, it decides the version before the precheck, the bind mount, DNS64, sysctl, unit and auth steps. Latest or fresh stamp: one literal `say` line, exit 0. Unknown: the same, exit 0.
- **FR-003**: Not installed, or an update available: the converge runs as before and does not fetch the JSON a second time.
- **FR-004**: `gcp-vm-run.yml` gets a `workflow_call` boolean `tailscale_update_only`, default false. When it is true and `RUN_TAILSCALE` is true, the tailscale block adds `TAILSCALE_UPDATE_ONLY=1` to the header. `DILU_KEYS` is unchanged.
- **FR-005**: `gcp-vm-tailscale-update.yml` passes `tailscale_update_only: true`.
- **FR-006**: No real project ID, VM name, zone, email, tailnet name or IP appears in any file.

## Acceptance Criteria

| ID | Criterion | Test |
|---|---|---|
| AC-001 | Latest installed, flag on: skip line, exit 0, no restart, no `tailscale set` or `up`, no unit or sysctl write, one JSON fetch | `tests/gcp-vm-init.sh` AC-030 |
| AC-002 | Fresh stamp, flag on: skip line, no request | AC-030 |
| AC-003 | Version unreadable, installed, flag on: skip line, exit 0, no change | AC-030 |
| AC-004 | Older version, flag on: the update runs, one JSON fetch, converge follows | AC-030 |
| AC-005 | Not installed, flag on: full converge | AC-030 |
| AC-006 | No flag, latest installed: full converge as before | AC-030 |
| AC-007 | Workflow input, env line and header line are pinned; `DILU_KEYS` unchanged | `tests/repo.sh` `vmrun-call`, `vmrun-block`, `vmrun-runblock`, `vmrun-keys` |
| AC-008 | The weekly caller passes `tailscale_update_only: true` | `tests/repo.sh` `tsu-call` |
| AC-009 | README says the weekly run changes nothing on a current VM | review |

## Non-Goals

- A change to the schedule, the manual dispatch, feiyi or the runner.
- A new exit code or alert for a skipped run.
- Dropping the `.last-check` stamp.

## Risks

- **R1**: the skip path hides a node that is logged out or lost its DNS64 setup until a manual converge. The weekly run was never the repair path for the first; for the second the owner ticks `tailscale` by hand.
