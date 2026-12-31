# Implementation Plan: One folder per Docker image, published to Docker Hub on change

**Branch**: `006-docker-images` | **Date**: 2026-12-27 | **Spec**: [spec.md](./spec.md)

## Summary

`images/` becomes `docker-images/`. `.github/workflows/docker-images.yml` replaces `runner-image.yml` and has two jobs, no matrix:

1. `build` runs on every event with no secret and no environment. It runs `scripts/ci/detect-images.sh` for the changed image names, builds each image, runs its `smoke.sh` (or `docker image inspect` when there is none), and records failures without stopping. On `main` it saves each passed image to a tarball with its image ID and uploads one one-day artifact.
2. `publish` runs only on `main`, after `build`, in the environment `docker-hub`. It loads the artifact, checks each image ID (corruption detection), tags the push ref from the verified ID, logs in through `scripts/ci/dockerhub-login.sh`, pushes `sha-<12>`, verifies each digest, logs out, and inspects each digest anonymously.

The rule behind the split: repository-controlled code (Dockerfile, `smoke.sh`) runs in `build`, which holds no secret. `publish` holds the token and runs no repository code except the login script. The VM re-pin is a follow-up (PR 2) outside this pull request's acceptance.

Review status: the critic, security and devops reviews were merged by the coordinator into the decisions in this plan. This file records them; they are not reopened.

## Technical Context

**Execution Environment**: `ci.yml` runs tests in `docker.io/sudtanj/dilu-runner@sha256:cd825a66...` (no git, no coreutils). Both image jobs run on `ubuntu-24.04` without a job container, because they need Docker (and `build` needs `git`). That is the constitution's image-job exception, rewritten in the amendment below.

**Language**: bash. `detect-images.sh` is about 30 lines of builtins plus `git`, and testable with a stub `git` function.

**Secrets**: Bitwarden key `DOCKERHUB_TOKEN` (one key, no fallback). `BWS_ACCESS_TOKEN` is the shared repository secret; only the login step reads it.

**Dependencies**: `docker` with `buildx`, `git` and `jq` (login script) from the hosted runner image; `actions/checkout`, `docker/setup-buildx-action` (build only), `actions/upload-artifact`, `actions/download-artifact`, all pinned by SHA. `docker/login-action` is dropped.

**Testing**: `tests/detect-images.sh` (new), `tests/repo.sh`, `tests/image.sh`, `tests/public.sh`, run by `ci.yml`.

**Constraints**: public repo. The planning machine has 1 GB RAM and no Docker.

## Constitution Check

| Gate | Result |
|------|--------|
| I. dilu-runner by digest | Exception, amended below: both image jobs run without a container. |
| II. Only `BWS_ACCESS_TOKEN` | Pass. One secret, one step. |
| III. Nothing private in logs | Pass. Only the `DOCKERHUB_TOKEN` value is masked and no other value is printed; the token goes in on stdin. |
| IV. Simplicity | Pass. Two scripts, one workflow. |
| V. Tests | Pass. AC-to-test table below. |
| VI. Public repo | Pass. Only the public namespace `sudtanj` and the public ghcr digest in PR 2 notes appear. |
| VII. Lean | Pass. `paths:` filter, changed images only, no build cache, `timeout-minutes` on both jobs, a one-day artifact. |

### Constitution amendment, 1.3.0 to 1.4.0 (MINOR)

One paragraph replaces the image-job exception in Principle I and the `github.token` bullet in Principle II. No Complexity Tracking rows. It must say, in these terms:

> The jobs of `.github/workflows/docker-images.yml` (`build` and `publish`) run without a job container, on a GitHub-hosted runner, because dilu-runner has no Docker daemon or git. Every action is pinned by commit SHA, every checkout sets `persist-credentials: false`, permissions are `contents: read` only, and no build cache is used. Only `publish` reads `BWS_ACCESS_TOKEN`, only as the `env:` of its login step, from the environment `docker-hub`, which deploys only from `main`. No repository-controlled build or smoke code runs in a job that holds a secret. `main` is protected by a ruleset (pull request required, no bypass, no force push, no deletion). Images carry only content that is already public.

Drop the `packages: write` and `github.token` text. Leave Principle VII as is. Bump the version line and the amended date.

## Architecture decision

**Chosen**: a single `build` job that selects, builds and tests, then a `publish` job that only moves tested images to the registry.

| Alternative | Why not |
|---|---|
| `dorny/paths-filter`, `tj-actions/changed-files` | A third-party action to trust and a static filter per image; git does this in about 30 lines. |
| `detect` job plus a matrix | Three jobs, a JSON hand-off between jobs, an empty-matrix guard, and `publish` would have to rebuild inside the secret-holding job. Per-image job status is the only gain. |
| Build and push in one job | The token would share a machine with `Dockerfile` and `smoke.sh` code. |
| Reuse `vm` environment | Rejected by the owner's decisions. |
| `latest` tag | Two pushes finishing out of order move it backwards; consumers pin digests. |

## Detection: `scripts/ci/detect-images.sh`

Prints one name per line on stdout, writes nothing to `GITHUB_OUTPUT`, and exits 1 on any error. Environment: `EVENT` (`github.event_name`), `BASE` (push `before`), `INPUT_IMAGE` (dispatch input).

| Event | Changed paths come from | Result |
|---|---|---|
| `pull_request` | `git diff -z --name-only --no-renames HEAD^1 HEAD`; the workflow checks out with `fetch-depth: 2` (HEAD is the merge commit, `HEAD^1` the base) | images with a changed path; the two trigger files select all |
| `push` | `BASE` must match `^[0-9a-f]{40}$` and not be 40 zeros; `git fetch --no-tags --depth=1 origin "$BASE"`; then the same diff `"$BASE" HEAD` | images with a changed path; the trigger files do not select all |
| `push`, `BASE` empty, zeros, malformed, or the fetch fails | none | all images |
| `workflow_dispatch`, input empty | none | all images |
| `workflow_dispatch`, input `X` | none | `X` only |

Rules applied after the candidates exist:

- Diff output is read with `read -r -d ''` (NUL separated, so a newline in a path is safe). The first path component after `docker-images/` is the candidate; a path with no second `/`, or outside `docker-images/`, gives none.
- A candidate with no `Dockerfile` (deleted, shared files) is skipped. A candidate with a `Dockerfile` whose name fails `^[a-z0-9]+([_-][a-z0-9]+)*$` fails the run. The name is validated before it is printed to stdout or used anywhere.
- Bad names are reported with `printf %q` on stderr, behind the fixed prefix `detect-images: invalid image folder name: `. The prefix means a hostile name beginning with `::` is not at the start of a line, so it cannot become a workflow command.
- Output is sorted and unique. The functions `has_dockerfile`, `all_images` (glob of `docker-images/*/`) and the `git` calls are separate so tests can replace them. The `main` body runs only when the file is executed, not sourced.

## Workflow shape (contract)

- Triggers: `push` on `main`, `pull_request`, `workflow_dispatch` with an optional string input `image`. Both `push` and `pull_request` use `paths: ['docker-images/**', '.github/workflows/docker-images.yml', 'scripts/ci/detect-images.sh', 'scripts/ci/dockerhub-login.sh']`.
- `permissions: contents: read` at workflow level and on each job.
- Concurrency: `group: docker-images-${{ github.event_name == 'pull_request' && format('pr-{0}', github.ref) || github.run_id }}`, `cancel-in-progress: ${{ github.event_name == 'pull_request' }}`. A dispatch and a push on one SHA have different run IDs, so neither replaces the other.
- `build`: `timeout-minutes: 30`; steps: checkout (`persist-credentials: false`, `fetch-depth: 2`), setup-buildx, one `run:` step that loops. Image names and event data enter through `env:`.
  - The loop: for each name from the script, `docker buildx build --load --provenance=false --build-arg "GIT_REVISION=$GITHUB_SHA" -t "$name:smoke" "docker-images/$name"`, then `bash "docker-images/$name/smoke.sh" "$name:smoke"` if the file exists, else `docker image inspect "$name:smoke"`. A failure is appended to a list and the loop continues. The step ends by writing `failed=<n>` and, on `main`, `passed=<n>` to `GITHUB_OUTPUT` (integers only).
  - On `main` with `passed > 0`: `docker save -o "$dir/$name.tar" "$name:smoke"` for each passed image, `ids.txt` with `name=<image ID>` lines, then `actions/upload-artifact` with `retention-days: 1`, `if-no-files-found: error`.
  - A last step exits non-zero when `failed > 0`. An empty selection exits green.
  - Job outputs: `passed`.
- `publish`: `needs: build`; `if: ${{ !cancelled() && github.ref == 'refs/heads/main' && needs.build.outputs.passed != '' && needs.build.outputs.passed != '0' }}` (runs even when one image failed); `environment: docker-hub`; `timeout-minutes: 15`; job `env: DILU_RUNNER: docker.io/sudtanj/dilu-runner@sha256:<same digest as ci.yml>`.
  - Steps: checkout (`persist-credentials: false`), download-artifact, a step that reads `ids.txt`, re-validates every name against the name rule, runs `docker load` and compares each loaded image ID with the recorded one (mismatch fails that image and drops it from the push list), the login step, push and verify, logout and anonymous inspect, summary.
  - Login step: the only place with `env: BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}`; it runs `scripts/ci/dockerhub-login.sh "$DILU_RUNNER"`.
  - Push and verify, per image: `docker tag`, `docker push`, parse the digest from the push output, then `docker buildx imagetools inspect "docker.io/sudtanj/$name:sha-${GITHUB_SHA::12}" --format '{{.Manifest.Digest}}'` must equal it.
  - Logout step, `if: always()`: `docker logout docker.io`, then remove `$DOCKER_CONFIG`. Then, with `DOCKER_CONFIG` unset, `docker buildx imagetools inspect "docker.io/sudtanj/$name@$digest"` for each pushed image; failure means the repository is private. Digests and unpacked sizes go to `$GITHUB_STEP_SUMMARY`.
  - Publish runs no `docker build`, no `smoke.sh`, and no repository script besides `dockerhub-login.sh`.
- No `${{` inside any `run:` block.
- Failures in publish for one image do not stop the others; the step ends non-zero if any failed.

## Login script: `scripts/ci/dockerhub-login.sh IMAGE`

Mode 755. Needs `BWS_ACCESS_TOKEN` in the environment; `$1` is the pinned dilu-runner reference.

1. `docker run --rm --cap-drop ALL --security-opt no-new-privileges -e BWS_ACCESS_TOKEN --entrypoint /usr/local/bin/bws "$1" secret list -o json`. The path is confirmed by the devops review.
2. `::add-mask::` the value of each entry keyed `DOCKERHUB_TOKEN` (CR and surrounding space stripped), before anything else uses it.
3. Fail closed unless exactly one entry has the key `DOCKERHUB_TOKEN`. Other entries are ignored.
4. Reject a token that is empty or has non-printable characters.
5. `umask 077`; `DOCKER_CONFIG=$RUNNER_TEMP/docker-cfg`, created fresh; append `DOCKER_CONFIG=<that path>` to `GITHUB_ENV` (a path, not a secret) so later steps use and remove it.
6. `printf '%s' "$token" | docker login docker.io -u sudtanj --password-stdin`.

No `set -x`, no value printed. The user name is a constant.

## Files

PR 1 (this feature):

| File | Change |
|---|---|
| `images/` to `docker-images/` | `git mv`; `gh-runner` content untouched. |
| `.github/workflows/runner-image.yml` to `docker-images.yml` | Rewritten as above. |
| `scripts/ci/detect-images.sh` | New, 755. |
| `scripts/ci/dockerhub-login.sh` | New, 755. |
| `scripts/ci/gh-runner-api.sh` | Line 139 default becomes `docker-images/gh-runner/Dockerfile`. |
| `.github/dependabot.yml` | docker entry becomes `directories: ['/docker-images/*']`. |
| `tests/detect-images.sh` | New. |
| `tests/repo.sh` | Only what the new design needs (below). |
| `tests/image.sh` | One path substitution; the Dependabot checker accepts the `directories` form (one line). No new fixtures. |
| `.specify/memory/constitution.md` | The amendment above. |
| `README.md`, `CLAUDE.md` | New layout, registry, workflow name, `docker-hub` environment. Nothing else is documented elsewhere. |

Not touched in PR 1: `scripts/vm/runner.sh`, `tests/vm-runner.sh`, `specs/001-*`, `specs/002-*`.

Follow-up PR 2 (outside PR 1's acceptance), after the first publish summary shows a digest: `scripts/vm/runner.sh` line 60 pin and line 272 message (`image pull refused (the Docker Hub repository must be public)`); the `ghcr` expectations in `tests/vm-runner.sh`; README ghcr text. Its description states the current ghcr digest for rollback, `sha256:bd41e87bc94edb93991d1bdf612530c629fbf393d0ce7696272d465f9604dd27`, and says to keep the ghcr package until the Docker Hub pin has run stable. No `CONFIG_REV` bump is expected; confirm the container is recreated on the first VM run (R5).

## Tests (written first)

### `tests/detect-images.sh`: a table of cases

Sources the script, replaces `git`, `has_dockerfile` and `all_images` with functions fed from the table, and compares printed names and exit code. No filesystem, no real git, builtins only. One row each:

| Case | AC |
|---|---|
| PR, one folder changed | 008, 001 |
| push, one folder changed; push, two folders | 001, 002 |
| push, all-zeros base; push, empty base; push, malformed base; push, fetch fails | 020 |
| workflow file edited on PR (all); on push (none) | 021 |
| script file edited on PR (all); on push (none) | 021 |
| dispatch with a name; with an empty input; with an invalid input; with an unknown or Dockerfile-less folder | 012, 013, 014 |
| deleted folder; folder without Dockerfile; file directly under `docker-images/`; path outside it | 022, 023 |
| nested path | 024 |
| invalid name with a Dockerfile (uppercase, leading dash, trailing separator, space) exits 1, message escaped | 016 |
| name or path with a newline | 025, 016 |
| hostile name `::error::x` appears only after the fixed prefix | 016 |
| a folder not in any earlier case, valid, selected | 015 |
| empty result prints nothing, exit 0 | 004 |

### `tests/repo.sh`: only the new design's changes

Update the file name, paths and the `want_publish_if` string. Remove the ghcr and `packages: write` rules and the `github.token` exception. The existing "jobs without a container are `build` or `publish`, only in the image workflow" rule stays as is. Add, each with one passing fixture and one mutation:

1. `BWS_ACCESS_TOKEN` appears once, in `publish`, as the `env:` of the step that runs `scripts/ci/dockerhub-login.sh`. Any other `secrets.` reference fails (covers AC-009, AC-011).
2. `build` has no `environment:` and no `secrets.` (AC-009).
3. `publish`: `if` contains `github.ref == 'refs/heads/main'`; `environment: docker-hub`; `needs: build`; no `smoke.sh`, no `docker build`, no `buildx build`; no `scripts/` path other than `dockerhub-login.sh` (AC-011).
4. No `${{` inside a `run:` block of the image workflow (FR-013).
5. The `DILU_RUNNER:` value is a digest-pinned dilu-runner and joins the one-digest cross-check.
6. The default `GH_RUNNER_DOCKERFILE` path in `scripts/ci/gh-runner-api.sh` names an existing file (AC-019).
7. Concurrency group uses `github.run_id` for non-PR events and `cancel-in-progress` only for PRs (AC-026).
8. `fail-fast`-style behaviour: the build loop has no `set -e` abort or `exit` inside the per-image block (text check on the loop's failure list) (AC-005).

Text checks that guard live behaviour: login step comes after the ID check and before the push; `docker logout` step has `if: always()`; the anonymous inspect step follows logout; the login script contains `--password-stdin`, `::add-mask::`, `--cap-drop ALL`, `no-new-privileges`, `/usr/local/bin/bws`, `umask 077`, no `set -x` (AC-003, 006, 007, 027, 028).

### AC to test

| AC | Test |
|---|---|
| 001, 002, 004, 008, 012 to 016, 020 to 025 | `tests/detect-images.sh` |
| 003, 006, 007, 027, 028 | repo.sh text checks above; live on the first publish (not run here: a wrong-token or ID-mismatch run would need a broken setup) |
| 005 | repo.sh rule 8; live not exercised |
| 009, 011 | repo.sh rules 1 to 3 |
| 010 | repo.sh text: loop runs `smoke.sh` if present, else `docker image inspect` |
| 017, 018 | live: first run after merge; `git diff` of the PR touches no `scripts/vm/` file (reviewer) |
| 019 | repo.sh rule 6 |
| 026 | repo.sh rule 7 |

Invariants qa checks: the only tag pushed is `sha-<12>`; no push step precedes the ID check; the token is masked before first use; one dilu-runner digest across `ci.yml` and `docker-images.yml`; selected names always match the name rule and have a Dockerfile.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| detect: base | unreachable, zeros, malformed | regex, fetch exit | all images | table rows |
| detect: diff | `git diff` fails | non-zero exit | exit 1, nothing built | table row (stub failure) |
| detect: name | invalid name with Dockerfile | regex | exit 1, escaped message | table rows |
| build | Dockerfile or smoke fails | exit code | recorded, loop continues, job fails at the end | repo.sh rule 8 |
| artifact | upload fails | step exit | job fails, publish skipped | `if-no-files-found: error` text |
| publish: load | ID mismatch, bad name in `ids.txt` | compare, regex | that image dropped, step fails | text |
| login | env or secret missing, not exactly one `DOCKERHUB_TOKEN` entry, Hub rejects | script checks | exit 1, no push, no value printed | text |
| push | rate limit, network, repo missing or private, scope too small | push exit, no digest | step fails after trying the rest, logout still runs | text |
| verify | pushed digest differs from registry | compare | fail | text |
| anonymous inspect | repo private | inspect exit | fail, summary says so | text |
| re-run | same SHA | none | `sha-<12>` overwritten, summary digest authoritative | doc |

## Pre-mortem: it shipped and broke

1. **The token reached untrusted code.** Prevented by: `publish` runs no repo code but the login script; build and smoke happen in `build` with no secret; `docker-hub` deploys only from `main`; the `main` ruleset; repo.sh rules 1 to 3.
2. **An image never published.** Causes: a cancelled run, an unfetchable base, an ID mismatch. Prevented by: `run_id` concurrency (no replacement), all-images on any base doubt, dispatch runbook.
3. **Injection through a folder name or a path.** Prevented by: the name rule before any use, NUL-separated reading, `printf %q` behind a fixed prefix, values only through `env:`, rule 4.
4. **First publish failed and nobody noticed.** Causes: missing environment, wrong token scope, repo not pre-created. Prevented by: quickstart prerequisites done before merge, PR 1 not done until the first publish succeeds, the failing login names the cause.
5. **Action bumps republish everything.** Prevented by: workflow-file and script changes select all only on PR and dispatch.

## Security assessment

- Trust boundary: PR code runs only in `build` (no secret, no environment). `publish` runs from merged `main` only. Fork PR workflows need owner approval (setting in the quickstart).
- Token: fetched late, in a container with `--cap-drop ALL` and `no-new-privileges`, masked, sent on stdin, stored in a fresh `DOCKER_CONFIG` under `umask 077`, logged out and deleted under `if: always()`. The machine account is shared with other workflows, so a leaked `BWS_ACCESS_TOKEN` gives Hub write and their secrets too; the owner accepted this. The Hub token has no Delete scope.
- The artifact crosses from the code-running job to the secret job, so `publish` treats it as data: names re-validated, image IDs compared to detect corruption (the trust anchor is that only `main`-branch code produces the artifact, not the ID check). It holds only public content and lives one day.
- No new third-party code beyond two first-party artifact actions, pinned by SHA.
- Residual: a malicious `Dockerfile` merged to `main` can push a bad image as `sha-<12>`; the owner reviews each PR, and Dependabot auto-merge is off.

## Devops assessment

- Cost: `build` starts only when image files, the workflow or the two scripts change; an empty selection costs a checkout and seconds.
- Disk: `docker save` of a large image doubles its footprint on the runner; one-day retention bounds artifact storage.
- Docker Hub rate limits for base-image pulls: builds pull anonymously as today (R3).
- The `bws` path and the registry flow follow the sibling repo, which already runs them.
- A dispatch on `main` with an empty input is the recovery path for any failed publish.

## Edge cases (feiyi-edge-cases)

- **Inputs**: empty list, one, many: AC-004, 001, 002. Maximum and duplicates: names unique by construction (sorted unique). Unicode, spaces, newline, NUL: rejected by the ASCII rule; NUL cannot occur in a path; a newline in a path is read intact. Malformed base or input: AC-020, 014.
- **State**: first run, force push: AC-020. Crash mid-run: a failed push leaves untagged blobs; the next run overwrites `sha-<12>`. Partial failure: images are independent (AC-005); a failed publish is recovered by dispatch. Retry: idempotent apart from the rebuilt digest.
- **Time and concurrency**: two runs: `run_id` groups (AC-026). Timeouts: both jobs set `timeout-minutes`. Clock: none used. Ordering: `before` is per push.
- **Resources**: disk: hosted runner, one-day artifact. Large images: `docker save` doubles disk. Dependency down (Hub, Bitwarden): login or push fails closed, run goes red. Unbounded growth: Hub tags accumulate (R4).
- **Permissions**: who publishes: merged code on `main` with the environment secret. PR code cannot see the token. Trusted-by-mistake values: folder names, dispatch input, base SHA, artifact contents; all validated before use.
- **UI**: N/A, no screen. The step summary shows digests or the failure.

## Rollout and rollback

1. Owner completes the quickstart prerequisites, all before the merge.
2. Merge PR 1. The push run builds `gh-runner` (its files moved) and publishes it.
3. Success is the summary digest plus the passed anonymous inspect. On failure: fix, then dispatch on `main` with an empty input or the image name.
4. Only then open PR 2 (outside this pull request's acceptance).

Rollback: revert PR 1 (restores `images/`, `runner-image.yml` and the ghcr publish; the VM never left ghcr). Delete `DOCKERHUB_TOKEN` from Bitwarden to disable publishing without a revert. Pushed Hub tags stay.

## Open risks

- **R1** If `docker image inspect` reports a manifest digest rather than a config ID under a containerd image store, the ID check compares the wrong things. Hosted `ubuntu-24.04` uses the classic store today; the first live run proves the check. Fall back to comparing the tarball's SHA-256 if it does not.
- **R2** The name rule rejects `.` because Docker Hub repository names may not contain it.
- **R3** Anonymous base-image pulls could hit Docker Hub limits.
- **R4** Tags accumulate with no retention.
- **R5** PR 2 changes only the image digest; the VM script's drift check should recreate the container. Confirm on the first run after PR 2.
- **R6** The `upload-artifact` and `download-artifact` SHAs are looked up at implementation time, not here.
- **R7** The Dependabot `directories` glob is checked only by GitHub, after merge.
