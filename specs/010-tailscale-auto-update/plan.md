# Implementation Plan: Weekly Tailscale update on the GCP VM

**Branch**: `010-tailscale-auto-update` | **Spec**: [spec.md](./spec.md)

## Summary

Add `gcp-vm-tailscale-update.yml`, a caller with a weekly `schedule` and `workflow_dispatch`. It calls
`gcp-vm-run.yml` with only `tailscale` ticked. `gcp-vm-run.yml` gets `on: workflow_call` with the same three
inputs. No script changes. `tests/repo.sh` pins both files.

## Technical Context

- Workflows only. Tests: `tests/repo.sh` (bash 5.3 builtins, runs in dilu-runner in CI). The dev VM has 1 GB, so no test run here; CI reads the result.
- Called job unchanged: `ubuntu-24.04`, dilu-runner by digest, `environment: vm`, group `vm-setup`, 20 minute cap.

## Constitution Check

- **I (dilu-runner)**: the caller job has `uses:` and no `runs-on`, so it runs no steps. The only job that runs is the called one, in the pinned container. No amendment needed.
- **II (one secret)**: the caller passes the one secret by `secrets: inherit`. No new secret.
- **III (public logs)**: the called job's steps are unchanged.
- **IV (YAGNI)**: no new script, no input on the caller, no notification step.
- **V (tests)**: every AC maps to a rule in `tests/repo.sh` (spec table).

## What the GitHub docs say (checked 2026-12-29)

| Question | Answer | Source |
|---|---|---|
| Does `environment: vm` on the called job make the `vm` secret readable without the caller passing it? | **No.** "To use an environment secret in a reusable workflow, set `environment` on the job in the reusable workflow", and "The caller workflow must still pass the secret"; otherwise it "resolves to an empty string". The caller job cannot declare `environment` itself. The brief assumed yes, so the caller sets `secrets: inherit`. | docs.github.com, "Reuse workflows" (how-to), section on environment secrets |
| Caller `permissions`? | The called workflow can only downgrade the caller's `GITHUB_TOKEN` permissions; without them in the calling job it gets the default. The caller sets `contents: read`, which the called job (`contents: read`) needs for checkout. | "Reuse workflows" and the reusable-workflows reference |
| Does `if: github.ref == 'refs/heads/main'` still hold? | "The `github` context is always associated with the caller workflow", so `github.ref` and `github.event_name` are the caller's. A schedule run has `GITHUB_REF` of the default branch ("Scheduled workflows run on the latest commit on the default branch"), so the guard passes. A dispatch from another branch fails it and the job is skipped. | reusable-workflows reference; "Events that trigger workflows", `schedule` |
| Concurrency | A called job may set `concurrency`. The docs warn only about the same group in caller and called workflow with `cancel-in-progress: true`. The caller sets none, and the called one keeps `vm-setup` with `cancel-in-progress: false`. | reusable-workflows reference |
| Keys allowed on the calling job | `name`, `uses`, `with`, `secrets`, `strategy`, `needs`, `if`, `concurrency`, `permissions`. No `steps`, `env`, `runs-on`, `container`, `environment`. | reusable-workflows reference |
| 60-day disabling | "In a public repository, scheduled workflows are automatically disabled when no repository activity has occurred in 60 days." | "Events that trigger workflows", `schedule` |
| Failure alert | "Notifications for scheduled workflows are sent to the user who last modified the cron syntax in the workflow file." | same |

`secrets: inherit` is allowed because caller and called workflow are in one repository. The docs do not say
whether `inherit` also carries a secret that exists only in the environment; actions/runner#4453 reports it
does. R1 in the spec covers this, and the first test dispatch settles it.

## Gap check on `tailscale.sh`

`binary` (line 186 on) checks the latest version unless the `.last-check` stamp is under `check_minutes=720`
old; a weekly run always checks. On a newer version it stops `tailscaled`, moves the binaries to `.bak`,
downloads, verifies sha256, runs `tailscale version`, then removes the backups; the EXIT trap restores them on
any failure and on TERM, HUP and INT. A current node prints `binary unchanged`. The remote ceiling is 180 s
(`timeout -k 45 180` in `gcp-vm-run.yml`), enough for a 25 MB download. **No gap. `tailscale.sh` stays as is.**

## Project Structure

```text
.github/workflows/gcp-vm-tailscale-update.yml   new
.github/workflows/gcp-vm-run.yml                + on: workflow_call
tests/repo.sh                                   new rules tsu-*, vmrun-call, vmrun-trigger update, fixtures
README.md                                       docs
specs/010-tailscale-auto-update/                spec, plan, tasks, quickstart
```

## Interfaces

### `gcp-vm-tailscale-update.yml` (frozen text)

```yaml
name: gcp-vm-tailscale-update

on:
  schedule:
    - cron: '17 20 * * 6'
  workflow_dispatch:

permissions:
  contents: read

jobs:
  update:
    permissions:
      contents: read
    uses: ./.github/workflows/gcp-vm-run.yml
    with:
      tailscale: true
      feiyi: false
      runner: false
    secrets: inherit
```

### `gcp-vm-run.yml`

After `workflow_dispatch`, add:

```yaml
  workflow_call:
    inputs:
      tailscale:
        type: boolean
        default: false
      feiyi:
        type: boolean
        default: false
      runner:
        type: boolean
        default: false
```

The jobs, steps, `RUN_*` env lines and `DILU_KEYS` expression do not change: `inputs.<name>` resolves the same
way for both triggers. A tailscale-only call loads `GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME
TAILSCALE_OAUTH_CLIENT_SECRET TAILSCALE_TAGS`.

### `tests/repo.sh` changes

- `vr_parse` also reads the `workflow_call` inputs into `VR_CINPUTS`, `VR_CTYPE`, `VR_CDEF`.
- `vmrun-trigger`: the triggers must be exactly `workflow_dispatch workflow_call`, in that order.
- `vmrun-call` (new): the call inputs equal the dispatch inputs by name and order, each `type: boolean`, `default: false`.
- `check_tsu` (new, after the vm-run block), tags:
  - `tsu-shape`: top-level keys are `name`, `on`, `permissions`, `jobs`, in that order.
  - `tsu-trigger`: `on:` holds `schedule` and `workflow_dispatch` only, and nothing under `workflow_dispatch`.
  - `tsu-cron`: exactly one cron, equal to `17 20 * * 6`.
  - `tsu-call`: one job; `uses: ./.github/workflows/gcp-vm-run.yml`; `with` is exactly `tailscale: true`, `feiyi: false`, `runner: false`; `secrets: inherit`; no other job key but `permissions`.
  - `tsu-perms`: workflow and job `permissions` are `contents: read` only.
- Mutation fixtures, each changing the text: extra trigger, a `workflow_dispatch` input, second cron, cron changed (day, hour, minute), `feiyi: true`, `runner: true`, `tailscale: false`, extra `with` key, other `uses` target, `secrets` dropped, `secrets` mapped by name, `environment` added to the job, write permission at both levels, extra permission scope, second job, top-level `env`. For `vmrun-trigger` and `vmrun-call`: `workflow_call` removed, call input missing, call input default true, call input string, call input order changed.
- The existing `workflow_call trigger added` fixture leaves the loop (the real file now has one).

## Failure modes

| Failure | Result |
|---|---|
| Called job reads an empty token | `dilu-env` fails, run red, email to the cron editor. Fix: R1 fallback. |
| VM stopped or IAP down | SSH step fails, run red. |
| pkgs.tailscale.com unreachable | `binary` keeps the installed version and warns; red only if nothing is installed. |
| Update fails midway | EXIT trap restores `.bak`; run red. |
| Cron queued behind a long deploy | waits in `vm-setup`; GitHub keeps one pending run per group, so a push deploy can replace a pending scheduled run. The next week catches up. |
| Repo idle 60 days | schedule disabled; README says how to re-enable. |

## feiyi-edge-cases checklist

- **Inputs**: handled. No free-text input; the caller's `with` is pinned by `tsu-call`.
- **State**: handled. A current node prints `unchanged`; a repeat run is a no-op (AC-008, existing test in `tests/gcp-vm-init.sh`); a crash mid-update restores `.bak`.
- **Time and concurrency**: handled. Group `vm-setup` queues the run (`vmrun-concurrency`). Remote `timeout -k 45 180` and the 20 minute job cap bound it. WIB has no DST; the cron is fixed UTC.
- **Resources**: N/A. One 25 MB download, no growth, no new log or cache.
- **Permissions and trust**: handled. `contents: read` everywhere (`tsu-perms`); the repo holds one secret, so `inherit` carries nothing else; `main` only, through the called job's `if` and the `vm` environment branch rule.
- **UI**: N/A. No screen.

## Complexity Tracking

| Item | Why |
|---|---|
| `secrets: inherit` instead of `environment` alone | The docs require the caller to pass the secret. Passing by name would read a repository-level secret, which does not exist (README: the token lives in the `vm` environment). |
| A second parse path for `workflow_call` inputs in `tests/repo.sh` | GitHub makes the two input lists separate; one rule keeps them equal. |

## Rollout and rollback

Merge, then dispatch twice (quickstart). Rollback: revert the commit; the VM state is untouched by this feature.
