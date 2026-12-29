# Tasks: Weekly Tailscale run changes nothing when the VM is current

**Input**: [plan.md](./plan.md), [spec.md](./spec.md).

## Rules for every task

- No real project ID, VM name, zone, email, tailnet name or IP in any file, fixture, commit or PR text.
- 1 GB dev machine: no Docker, no builds, no `tests/repo.sh` run. Allowed: `bash -n`, `tests/public.sh`, `tests/gcp-vm-init.sh`.
- `tests/repo.sh` runs in dilu-runner on bash 5.3 builtins only.
- Never push to `main`; do not merge.

## Tasks

- [x] T001 [US1, US2] `tests/gcp-vm-init.sh`: stub knob `STUB_TS_VERSION`, test AC-030 (latest, fresh stamp, version unknown, older, none installed, no flag).
- [x] T002 [US1, US2] `scripts/gcp-vm/tailscale.sh`: update-only block and the `read_installed` and `check_latest` functions.
- [x] T003 [US3] `gcp-vm-run.yml`: `workflow_call` input, `RUN_TAILSCALE_UPDATE_ONLY`, header line. `DILU_KEYS` unchanged.
- [x] T004 [US1] `gcp-vm-tailscale-update.yml`: pass `tailscale_update_only: true`.
- [x] T005 `tests/repo.sh`: rules for the new input, env line and header line; `tsu_with`; mutations.
- [x] T006 README: one paragraph in "Weekly Tailscale update".
- [ ] T007 `bash -n` on the three scripts, `bash tests/public.sh`, `bash tests/gcp-vm-init.sh`. Push, read CI with `gh run list` and `gh run view` until green.
- [ ] T008 [OWNER] Merge after green CI and dispatch `gcp-vm-tailscale-update` once.

## Dependencies

T001 first (test-first), T002 to T006 in one push, T007 after, T008 last.
