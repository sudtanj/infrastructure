# Contract: files and command lines

## Workflow shape

Exactly two workflow files change, each by one small edit (spec FR-039). `git diff --stat origin/main -- .github` lists those two files and nothing under `.github/scripts/`.

1. `.github/workflows/factory-ci-tick.yml`, `run` job, `job` step: one added line in `env:`, `FACTORY_CI_RUNNER_IMAGE: ${{ needs.plan.outputs.image }}` (the pinned `ghcr.io/...@sha256:...` reference its guard step already uses). The runner starts `bw-list` in a container of that image when a marked step declares `vault`. If a frozen test pins the step's `env:` list, the fallback is an `install bw` step (standalone zip, SHA-256 pin, `continue-on-error: true`) and the plan is amended first.
2. `.github/workflows/factory-monorepo-ci.yml`: an optional input and one argument:

```yaml
      step:
        description: "run only this step, which must have schedule = true; leave empty for the whole pipeline"
        type: string
        default: ""
```

   The concurrency group adds `${{ inputs.step }}`; the `run the job` step gets `STEP: ${{ inputs.step }}` in `env:`; the `ci` argument list ends with `--step "$STEP"`, always double-quoted. `REF: ${{ inputs.ref }}` is unchanged. The frozen `test-factory-monorepo-ci.sh` forbids an unquoted `$` on the `docker run` line and requires the `REF: ${{ inputs.<name> }}` form; the engineer runs it before the pull request. An empty `--step ""` means no step. The first comment of the workflow states the authorization boundary: `workflow_dispatch` is limited to users with write access to the infrastructure repo.

## `rust-ci-runner plan` (changed behaviour, same flags)

Adds scheduled rows (`prev_sha == sha`, `secrets_ok = true`, `retry = false`) for entries that pass the gate, have an `id` and a project whose file has `[schedule]`; posts no `pending` for them. Makes one `GET rules/branches/main` per scheduled repo per tick unless the entry has `accept_unprotected_main = true`. `secrets_ok` of every row is `store_allowed || image rule` (012).

## `rust-ci-runner job` (changed behaviour, same flags)

Prepare mode (`--names-file`, `--reason-file`) lists, for a scheduled row on `main`: `FACTORY_CI_SCHEDULE_TOKEN`; the five vault names when a marked step declares `vault`; the `secrets` names of the marked steps; and 012's names for image rows. For any other row it lists none of these. A scheduled row (`--prev` equals `--sha`) ends silently with exit 0 when the slot is taken. Exit 0 still means the status was delivered. No new flag.

## `rust-ci-runner ci`

`ci --step NAME` (new; empty means no step): runs one marked step and its needs under the gate of contracts/factory-ci-toml.md; any ref except `main` ends `[runner] step not allowed`; the runner is the one enforcement point and a Rust test pins it. Without a step, `ci` skips marked steps. `local` skips marked steps and `local --step` on a marked vault step ends `vault unavailable`.

## Image

`rust-ci-runner/Dockerfile` adds `nodejs` at a pinned apk version, the pinned `bw` npm-build bundle (`ADD --checksum`), the wrapper `/usr/local/bin/bw` and the script `/usr/local/bin/bw-list` (from `rust-ci-runner/bw-list.sh`), and `RUN bw --version` on amd64. It keeps `USER 65532:65532` and the binary at `/rust-ci-runner`.

## Watch entry

New key `accept_unprotected_main = true` (literal only), read by `plan` and `ci --step`; refused by 0.6.0.

## Alerts

`rust-ci-runner/alerts/factory-ci.yaml` holds the rules of FR-085; the owner imports it into Grafana. No Rust test reads it or the contract (quickstart section 7 has the shell check).

## Public lines

Fixed fault lines: `step not allowed`, `main not protected`, `vault unavailable`. Status texts: `schedule token not configured`, `schedule claim failed`, `vault unavailable`, plus the 010 and 012 reasons.

## Rollout

Pin-first, one release (spec FR-038): record the 0.6.0 digest, pin it, tag 0.7.0, pin the new digest, watch two ticks, clear the pin. One rollback: set the recorded digest, never an empty value.

## Bitwarden keys

See the last section of [factory-ci-toml.md](factory-ci-toml.md). The watch entry needs a numeric `id`.

## Files that do not change

`.github/scripts/*`, every other workflow.
