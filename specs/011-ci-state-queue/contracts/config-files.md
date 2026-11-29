# Contract: files and command lines

## Workflow shape

Only `.github/workflows/factory-ci-tick.yml` changes, by one step in the `run` job (0.8.0), placed after `install bws` and shaped like it:

```yaml
      - name: install bw
        env:
          HAVE_BWS: ${{ secrets.BWS_ACCESS_TOKEN != '' }}
        run: |
          set -eu
          [ "$HAVE_BWS" = true ] || exit 0
          base=https://github.com/bitwarden/clients/releases/download/cli-v<version>
          asset=bw-oss-linux-<version>.zip
          pin=<sha256 of the zip, 64 hex>
          dir=$RUNNER_TEMP/bw-install
          mkdir -p "$dir" "$RUNNER_TEMP/bin"
          cd "$dir"
          curl -fsSL --max-time 300 -O "$base/$asset"
          [ "$(sha256sum "$asset" | cut -d ' ' -f 1)" = "$pin" ] || { echo "the bw archive does not match its pin" >&2; exit 1; }
          [ "$(unzip -Z1 "$asset")" = bw ] || { echo "the bw archive must list exactly bw" >&2; exit 1; }
          unzip -q "$asset" bw
          install -m 0755 bw "$RUNNER_TEMP/bin/bw"
```

The step holds no secret. `<version>` and the pin are filled by T020 after the engineer re-checks them against the release. Nothing else under `.github/` changes.

## `rust-ci-runner plan` (changed behaviour, same flags)

Adds scheduled rows (`prev_sha == sha`, `secrets_ok = true`, `retry = false`) for entries that pass the gate and have an `id`; posts no `pending` for them. `secrets_ok` of every row is `store_allowed || image rule` (012).

## `rust-ci-runner job` (changed behaviour, same flags)

Prepare mode (`--names-file`, `--reason-file`) lists, for a scheduled row on `main`: `FACTORY_CI_SCHEDULE_TOKEN`; the five vault names when a marked step declares `vault` (0.8.0); the `secrets` names of the marked steps; and 012's names for image rows. For any other row it lists none of these. A scheduled row (`--prev` equals `--sha`) ends silently with exit 0 when nothing is due or the claim is lost. Exit 0 still means the status was delivered. No new flag.

## `rust-ci-runner ci` and `local`

Skip every step marked `schedule = true`; no claim, no vault, no `bw`.

## Bitwarden keys

See the last section of [factory-ci-toml.md](factory-ci-toml.md). The watch entry needs a numeric `id`.

## Files that do not change

`.github/scripts/*`, `rust-ci-runner/Dockerfile`, `factory-monorepo-ci.yml`, every other workflow.

## Manual workflow (added 2026-11-29)

`.github/workflows/factory-monorepo-ci.yml` gains one optional input and one argument:

```yaml
      step:
        description: "run only this step, which must have schedule = true; leave empty for the whole pipeline"
        type: string
        default: ""
```

The concurrency group adds `${{ inputs.step }}`; the `run the job` step gets `STEP: ${{ inputs.step }}` in `env:` and the `ci` argument list ends with `${STEP:+--step "$STEP"}`. The value never appears inline in the script. `rust-ci-runner ci --step NAME` is new (FR-082): the runner validates `NAME` as a step name and applies the gate of the manual-run section of [factory-ci-toml.md](factory-ci-toml.md). In 0.8.0 the image also carries `bw` (Dockerfile, FR-084); the tick still uses its own VM copy.

## Amendments of 2026-11-29 (after the devops assessment and the threat model)

- The `install bw` step carries `continue-on-error: true`, deletes the download on a pin mismatch before it fails, checks the release's published checksum file when there is one, and the runner calls `bw` by the absolute path `$RUNNER_TEMP/bin/bw` after `bw --version` matches. A Rust test reads the workflow file read-only and asserts the flag; a failed install ends only a vault row.
- The manual workflow sets `REF` to `main` whenever `step` is non-empty (`${{ inputs.step != '' && 'main' || inputs.ref }}`) and passes it as `--ref`; the `ref` input is ignored for a step run.
- Watch entry key `accept_unprotected_main = true` (literal only), read by `plan` and `ci --step`; new to the parser, refused by 0.6.0.
- `rust-ci-runner/alerts/factory-ci.yaml` holds the alert rules of FR-085; a Rust test checks every string against `loki-lines.md`.
- Rollout is pin-first (spec FR-038): record the previous digest, pin it, tag, pin the new digest, watch two ticks, clear the pin. Rollback sets the recorded digest, never an empty value.
- New fixed public fault lines: `step not allowed`, `main not protected`, `vault unavailable`. New status texts: `schedule token not configured`, `schedule claim failed`.
