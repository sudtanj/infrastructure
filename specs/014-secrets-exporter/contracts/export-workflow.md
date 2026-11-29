# Contract: `.github/workflows/factory-ci-export.yml`

Header comment: owner decision, why this file holds the one Actions-secrets JSON, never switch to a self-hosted runner.

```
name: factory-ci-export
on:
  workflow_dispatch:
    inputs:
      source:  required string, no default. Entry number from the watch list, or owner/name.
               The description warns that a typed name shows on the public run page.
      folder:  string, default "."
      dry_run: boolean, default false
concurrency: group factory-ci-export, cancel-in-progress: false
permissions: {}
jobs:
  export:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    timeout-minutes: 10
    environment: factory-ci-export
    permissions: {}
    steps:
      1. "resolve the runner image" (id: image). env: RUNNER_IMAGE_DIGEST, GITHUB_REPOSITORY_OWNER.
         Same rule as factory-monorepo-ci (latest, or a valid sha256 pin). Writes image=... to GITHUB_OUTPUT.
      2. "export": the only step with the Actions-secrets JSON.
         env: SECRETS_JSON, BWS_ACCESS_TOKEN, BWS_ACCESS_TOKEN_EXPORT, FACTORY_CI_BWS_SERVER_URL,
              FACTORY_CI_BWS_PROJECT, FACTORY_CI_BWS_PROJECT_EXPORT, GITHUB_REPOSITORY_OWNER,
              RUNNER_IMAGE (from steps.image.outputs.image), SOURCE, FOLDER, DRY_RUN (each from inputs).
         run: pick --entry or --repo by a bash regex on $SOURCE (digits only means entry),
              add --dry-run when DRY_RUN is true, then
              printf '%s' "$SECRETS_JSON" | env -u SECRETS_JSON docker run -q -i --rm --init \
                --user "$(id -u):$(id -g)" --cap-drop ALL --security-opt no-new-privileges --read-only \
                --tmpfs /tmp:rw,size=256m -e HOME=/tmp -e BWS_ACCESS_TOKEN -e BWS_ACCESS_TOKEN_EXPORT \
                -e FACTORY_CI_BWS_SERVER_URL -e FACTORY_CI_BWS_PROJECT -e FACTORY_CI_BWS_PROJECT_EXPORT \
                -e GITHUB_REPOSITORY_OWNER "$RUNNER_IMAGE" export-secrets "${flags[@]}" --work /tmp
```

The JSON field in the step's `env:` is the usual `toJSON(secrets)` expression.

No docker login (the image is public), no docker socket, no checkout, no `set -x`, no artifact, no cache, no `GITHUB_ENV` write of a value, no job summary.

## Checks (`tests/export_workflow.rs`, FR-033)

1. Exactly one trigger, `workflow_dispatch:`; none of `schedule`, `pull_request`, `pull_request_target`, `push`, `workflow_run`.
2. Inputs `source` (required, no default), `folder` (default `.`), `dry_run` (boolean, default false).
3. The `toJSON(secrets)` expression appears once in the file, inside one step's `env:`. Across `.github/workflows/*.yml` the total is that one occurrence; the selftest's own pattern text uses `[s]ecrets` so it does not match.
4. No `${{` inside any `run:` block (a block ends at the first line indented no deeper than its `run:` key; the 008 shell test has the awk to copy).
5. `environment: factory-ci-export`; top-level and job `permissions: {}`; `if: github.ref == 'refs/heads/main'`; `timeout-minutes: 10`; concurrency group `factory-ci-export` with `cancel-in-progress: false`.
6. No `upload-artifact`, `actions/cache`, `set -x`, `GITHUB_STEP_SUMMARY`, `/var/run/docker.sock`.
7. Every `uses:` is pinned to a 40-character SHA (none are planned).
8. The only secrets read by name are `BWS_ACCESS_TOKEN` and `BWS_ACCESS_TOKEN_EXPORT`.
9. The tick file has no `toJSON(secrets)` and `.github/scripts/factory-ci-lint-workflow.sh` is unchanged (`git diff` is not available to a test; the check is the first half only, the second half is a review item).
