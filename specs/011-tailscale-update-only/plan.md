# Implementation Plan: Weekly Tailscale run changes nothing when the VM is current

**Branch**: `011-tailscale-update-only` | **Spec**: [spec.md](./spec.md)

## Summary

Add an update-only mode to `tailscale.sh`, driven by the header `TAILSCALE_UPDATE_ONLY=1`. The mode reads the
installed and latest version right after the bin dir is known and exits 0 when nothing is due. `gcp-vm-run.yml`
forwards the flag from a new `workflow_call` input. The weekly caller sets it.

## Constitution Check

- **II (one secret)**: the flag is a plain header, not a secret and not a Bitwarden key. `DILU_KEYS` stays.
- **IV (YAGNI)**: no new script. The version logic moves into two functions the update-only block and the `binary` step share.
- **V (tests)**: see the spec table.

## Design

### `scripts/gcp-vm/tailscale.sh`

- `update_only` is copied from `GCPVM_IN_TAILSCALE_UPDATE_ONLY` with the other headers and is empty unless it is `1`.
- The `binary` step's two blocks become functions. `read_installed` sets `installed` and `fresh`. `check_latest` fetches the JSON once and sets `checked`, `action`, `latest` and `tgz_name`. Their text is the old text.
- `stamp` is set once after the bin dir is chosen.
- A block after `PATH=$bindir:$PATH`, guarded by `update_only`, runs `read_installed`. With a working binary it skips on a fresh stamp, calls `check_latest`, and skips when the version is unknown or equal. An unequal version sets `prechecked=1` and falls through.
- The `binary` step calls `read_installed`, and `check_latest` only when neither the stamp is fresh nor `prechecked`. That keeps a normal run as it was: the version is read after the DNS64 step, which an IPv6-only VM needs before it can reach pkgs.tailscale.com.
- Everything the flag skips is read-only up to that block (`systemctl show`, `tailscale version`, the stamp read) and the one JSON fetch.

### `gcp-vm-run.yml`

```yaml
  workflow_call:
    inputs:
      ...
      tailscale_update_only:
        type: boolean
        default: false
# job env
      RUN_TAILSCALE_UPDATE_ONLY: ${{ inputs.tailscale_update_only }}
# tailscale block, after the for loop
            [[ $RUN_TAILSCALE_UPDATE_ONLY != true ]] || hdr+=$'TAILSCALE_UPDATE_ONLY=1\n'
```

The input is not on `workflow_dispatch`: a hand dispatch keeps the full converge, and `inputs.tailscale_update_only` is empty there.

### `gcp-vm-tailscale-update.yml`

`with:` gains `tailscale_update_only: true` after `runner: false`.

### Tests

- `tests/gcp-vm-init.sh`: stub `tailscale version` reads `STUB_TS_VERSION`. New test AC-030 covers the cases in the spec table.
- `tests/repo.sh`: the `vmrun` rules treat `tailscale_update_only` as a `workflow_call`-only mode flag (type, default, one `RUN_` env line, the header line in the run-block template) and skip it in the input-list rules; `vmrun-keys` does not count `TAILSCALE_UPDATE_ONLY` as an unforwarded key; `tsu_with` gains the new line. Eight `vr_mut` and two `tsu_mut` mutations.

## Project Structure

```text
scripts/gcp-vm/tailscale.sh                     update-only block, two functions
.github/workflows/gcp-vm-run.yml                input, env line, header line
.github/workflows/gcp-vm-tailscale-update.yml   passes the input
tests/gcp-vm-init.sh, tests/repo.sh             AC-030, rules and mutations
README.md                                       one paragraph
specs/011-tailscale-update-only/                spec, plan, tasks
```
