# Implementation Plan: One folder per Docker image, published to Docker Hub on change

**Branch**: `006-docker-images` | **Date**: 2026-12-27 | **Spec**: [spec.md](./spec.md)

## Summary

`images/` becomes `docker-images/`. One workflow, `.github/workflows/docker-images.yml`, replaces `runner-image.yml`. Three jobs:

1. `detect` runs `scripts/ci/detect-images.sh`, which diffs the head against the base commit and prints a JSON array of image names.
2. `build` (pull requests and non-`main` manual runs) builds each selected image in a matrix and runs its `smoke.sh` if present. It has no secret and cannot push.
3. `publish` (`main` only) does the same build and smoke test, then logs in to Docker Hub with a token fetched from Bitwarden, pushes `sha-<12>` and writes the digest to the job summary.

The VM pin moves to Docker Hub in a second pull request after the first publish. The constitution needs an amendment (1.4.0) because `publish` now reads `BWS_ACCESS_TOKEN`, which Principle I forbids for image jobs today.

No devops infrastructure assessment and no security assessment were handed to this plan. The security review the plan applies is the section "Security assessment (planner's own)" below.

## Technical Context

**Execution Environment**: the existing pattern. `ci.yml` runs the tests in `docker.io/sudtanj/dilu-runner@sha256:a4cb0ccb...` (no git, no coreutils). The three image jobs run on `ubuntu-24.04` without a job container, because they need a Docker daemon and `git`. That is the constitution's image-job exception, widened by the amendment below.

**Language/Version**: bash 5 only. The detection script has a pure part (testable in dilu-runner with builtins) and a thin git part (runs only on the hosted runner).

**Secrets**: Bitwarden keys `DOCKERHUB_TOKEN`, fallback `DOCKER_HUB_KEY`, read by the `publish` job through `bws` run from the pinned dilu-runner image. GitHub holds `BWS_ACCESS_TOKEN` in the environment `docker-hub` only.

**Primary Dependencies**: `docker`, `git`, `jq` and `tr` from the hosted runner image (`jq` only in the login script, copied from the sibling repo's proven script). No third-party action beyond the two already pinned (`actions/checkout`, `docker/setup-buildx-action`). `docker/login-action` is dropped: the token comes from a script, not an expression.

**Storage**: none.

**Testing**: `tests/detect-images.sh` (new), `tests/repo.sh`, `tests/image.sh`, `tests/public.sh`, `tests/vm-runner.sh`, all run by `ci.yml`.

**Target Platform**: GitHub Actions, Docker Hub.

**Project Type**: CI workflow plus bash scripts.

**Performance Goals**: a pull request builds only changed images. A run with no image change does not start (trigger `paths:` filter).

**Constraints**: public repo (no real project IDs, VM names, emails). The planning machine has 1 GB RAM: nothing here builds an image.

**Scale/Scope**: one image today, a handful later.

## Constitution Check

| Gate | Result |
|------|--------|
| I. Runs in dilu-runner by digest | Violation, justified below. `detect`, `build`, `publish` lack a job container (need Docker and git). The amendment lists exactly what each may do. Every other job is unchanged. |
| II. Only `BWS_ACCESS_TOKEN` on CI | Pass. `BWS_ACCESS_TOKEN` is the only secret. It moves into a second environment and is read by one step. The `github.token` allowance goes away with ghcr. |
| III. Nothing private in public logs | Pass. The login script masks the token before use, and `docker login --password-stdin` keeps it out of the process list. |
| IV. Simplicity | Pass with Complexity Tracking rows below. |
| V. Every criterion has a test; repo.sh and public.sh stay green | Pass. AC-to-test map below. |
| VI. Public repository | Pass. Only `sudtanj` appears, as the public namespace. |
| VII. Lean, fast runs | Pass. `paths:` filter, matrix of changed images only, no build cache (the constitution's image-job rule stays), `timeout-minutes` on every job. |

### Complexity Tracking

| Violation or addition | Why needed | Simpler alternative rejected because |
|---|---|---|
| Constitution amendment 1.4.0 (Principles I, II, VII wording) | The owner's decision needs `publish` to read `BWS_ACCESS_TOKEN` and the workflow to gain a third container-less job, `detect`. | Keeping the old rule would block the feature. Reading the token in a dilu-runner job is impossible: it has no Docker daemon to push with. |
| `detect` job (third job without a container) | The matrix must exist before `build` and `publish` start, and diffing needs `git`, which dilu-runner lacks. | One job that loops over images: no per-image status or parallelism, and the owner asked for a matrix. Running `git` in dilu-runner: the image has none. |
| `scripts/ci/dockerhub-login.sh` (about 40 lines, uses `jq`, `docker`, `tr`) | `bws` exists only in dilu-runner, so the token is fetched by `docker run` of that image. `jq` is on the hosted runner. | `docker/login-action` with `secrets.DOCKERHUB_TOKEN`: breaks Principle II, a second CI secret. A bash-only JSON parse of `bws` output: more code, same result. `dilu-env` as step shell: the job has no dilu-runner container to host it. |
| A second GitHub environment, `docker-hub`, with its own machine account | Principle II says each pipeline uses its own read-only, scoped machine account. | Reusing `vm`: gives the publish job the VM's account, which also reads GCP keys and the runner PAT. |
| Workflow rename `runner-image.yml` to `docker-images.yml` | The name should match the folder and the file no longer concerns only the runner image. | Keeping the name: misleading, and costs the same edits to the tests. |

## Architecture decision

**Chosen**: a `detect` job that prints a JSON matrix, plus `build` and `publish` matrix jobs. Detection is a bash script that diffs two trees with `git diff --name-only --no-renames BASE HEAD` after a `--depth=1` fetch of the base commit. A failed fetch means "select all".

Alternatives rejected:

| Alternative | Why not |
|---|---|
| `dorny/paths-filter` or `tj-actions/changed-files` | A third-party action to pin, update and trust, and a static filter list per image (edit on every new image). `tj-actions/changed-files` had a supply-chain compromise in 2025. Git does the job in 30 lines. |
| One workflow per image | The state today. Every new image copies a workflow, and the repo test suite checks each copy. |
| One job looping over images | No per-image status, no parallel runs, one failure stops the rest unless guarded by hand. |
| `paths:` filters per image folder | Cannot be generated from the folder list. |
| `fetch-depth: 0` and `git diff BASE...HEAD` | Downloads the full history to answer a tree comparison. Two-dot diff of two shallow commits needs only their trees. |
| Publish `latest` as well | Two pushes finishing out of order would point `latest` at the older commit, and nothing in the repo uses a floating tag (the VM pins digests). One tag, no race. |
| Use the `vm` environment for publish | Widens the VM's credentials to an image job. |
| Make the VM pin follow automatically | The owner decided: no automatic redeploy. |

### Event handling (the `detect` contract)

| Event | Base | Result |
|---|---|---|
| `pull_request` | `github.event.pull_request.base.sha` | diff base vs head (the merge commit), so only the PR's own changes |
| `push` | `github.event.before` | diff before vs head |
| `push`, `before` is 40 zeros, empty, or the fetch fails | none | all images |
| `workflow_dispatch`, input empty | none | all images |
| `workflow_dispatch`, input `X` | none | only `X`, after validation |

On top of the diff: a changed path equal to `.github/workflows/docker-images.yml` or `scripts/ci/detect-images.sh` selects all. A changed path `docker-images/<n>/...` selects `<n>`. Paths directly under `docker-images/` (no second `/`) and paths outside it select nothing. The diff uses `--no-renames`, so a moved folder lists both the old paths (folder gone, skipped) and the new ones (selected).

After candidate names are collected: a name whose folder has no `Dockerfile` (deleted, or shared files) is dropped silently. A name that fails `^[a-z0-9][a-z0-9_-]{1,62}$` and has a `Dockerfile` makes the script exit 1 with `invalid image folder name: <name>`. The check runs on the name before the name is used anywhere else, and only characters from that class ever reach JSON or a shell. Output is sorted and unique.

`GITHUB_OUTPUT` receives `images=["a","b"]` (compact JSON, no spaces) and `count=<n>`. The jobs `build` and `publish` carry `if: needs.detect.outputs.count != '0'` in addition to their event guards, because an empty matrix is a workflow error.

### Workflow shape (contract, not implementation)

- Triggers: `push` to `main` and `pull_request`, both with `paths: ['docker-images/**', '.github/workflows/docker-images.yml', 'scripts/ci/detect-images.sh']`; `workflow_dispatch` with one optional string input `image`.
- Workflow `permissions: contents: read`; each job repeats `contents: read` and nothing else.
- `concurrency.group: docker-images-${{ github.event_name == 'pull_request' && github.ref || github.sha }}`, `cancel-in-progress` true for pull requests only. A group per commit on `main` means a newer push never cancels or replaces an older pending publish (the diff base is per push, so a lost run loses images).
- `detect`: checkout (`persist-credentials: false`, depth 1), a step that fetches the base, a step that runs the script with `env: EVENT, BASE, INPUT_IMAGE`, outputs `images` and `count`. No secret.
- `build`: `if: github.ref != 'refs/heads/main' && needs.detect.outputs.count != '0'`; `strategy: {fail-fast: false, matrix: {image: ${{ fromJSON(needs.detect.outputs.images) }}}}`; steps: checkout, setup-buildx, build, smoke. `env: IMAGE: ${{ matrix.image }}` on the steps, shell uses `"$IMAGE"` only.
- `publish`: `if: github.ref == 'refs/heads/main' && needs.detect.outputs.count != '0'`; `environment: docker-hub`; same matrix; steps in this order: checkout, setup-buildx, build, smoke, **login**, push and summary, logout (`if: always()`). Login comes after the smoke test, so a failing image never loads a credential. The login step is the only one with `env: BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}`, and it runs `scripts/ci/dockerhub-login.sh "$DILU_RUNNER"`. `DILU_RUNNER` is a job-level `env` entry holding the digest-pinned dilu-runner reference.
- Build step: `docker buildx build --load --provenance=false --build-arg "GIT_REVISION=$GITHUB_SHA" -t "$IMAGE:smoke" "docker-images/$IMAGE"`. Smoke step: `[[ -f docker-images/$IMAGE/smoke.sh ]] && bash "docker-images/$IMAGE/smoke.sh" "$IMAGE:smoke"` (skipped with a message when absent).
- Push step: tag `docker.io/sudtanj/$IMAGE:sha-${GITHUB_SHA::12}`, push, parse the digest from the push output as today, write `image digest: docker.io/sudtanj/$IMAGE@sha256:...` and the unpacked size to `$GITHUB_STEP_SUMMARY`.
- No `${{ }}` expression inside any `run:` block; every dynamic value comes in through `env:`.

### Login script contract: `scripts/ci/dockerhub-login.sh IMAGE`

Input: `BWS_ACCESS_TOKEN` in the environment, `$1` the dilu-runner reference. Behaviour, copied in shape from the sibling repo's script: `docker run --rm -e BWS_ACCESS_TOKEN --entrypoint /usr/local/bin/bws "$1" secret list -o json`; require exactly one secret per key; strip CR and surrounding space; `::add-mask::` the value before it is used; reject empty or non-printable values; try `DOCKERHUB_TOKEN`, then `DOCKER_HUB_KEY` with `docker login docker.io -u sudtanj --password-stdin`. Exit 0 on the first login that works, else exit 1 with `neither DOCKERHUB_TOKEN nor DOCKER_HUB_KEY is a Docker Hub access token`. The user name is a constant in the script (`sudtanj`), no input. It never runs under `set -x` and never prints a value.

### GitHub environment (decision)

`publish` uses a new environment named `docker-hub`, restricted to deployment branch `main`, holding one secret `BWS_ACCESS_TOKEN` of a dedicated machine account that can read only the two Docker Hub secrets. Reasons: pull request jobs cannot read an environment secret behind a branch rule they do not satisfy; the `vm` account also reads the GCP key and the runner PAT, so reusing it would give an image job more than it needs (constitution II: one account per pipeline). The owner creates the environment and secret before merging (see [quickstart.md](./quickstart.md)). If the owner prefers one account, the single change is the `environment:` name plus the pinned name in `tests/repo.sh`; this plan does not recommend it.

## Project Structure

### Documentation (this feature)

```text
specs/006-docker-images/
├── spec.md
├── plan.md
├── research.md
├── quickstart.md
├── contracts/detect-images.md
├── checklists/requirements.md
└── tasks.md
```

### Files to add or change (PR 1, this feature)

| File | Change |
|---|---|
| `images/` to `docker-images/` | `git mv images docker-images`. `gh-runner` content unchanged. |
| `.github/workflows/runner-image.yml` to `docker-images.yml` | Rewritten as above. |
| `scripts/ci/detect-images.sh` | New. Pure functions plus a `main` that runs only when executed, not when sourced. Mode bits 755 (`tests/repo.sh` checks the exec bit). |
| `scripts/ci/dockerhub-login.sh` | New, executable. |
| `scripts/ci/gh-runner-api.sh` | Default `GH_RUNNER_DOCKERFILE` becomes `docker-images/gh-runner/Dockerfile` (line 139). |
| `.github/dependabot.yml` | Docker entry becomes `directories: ['/docker-images/*']`, so a new image needs no edit. |
| `tests/detect-images.sh` | New (below). |
| `tests/image.sh` | Every `images/gh-runner` becomes `docker-images/gh-runner`; the Dependabot checker and its fixtures accept the `directories` glob form. |
| `tests/repo.sh` | New image-workflow rules (below); fixtures rewritten to the new shape. |
| `tests/vm-runner.sh` | Not changed in PR 1 (the pin still names ghcr until PR 2). |
| `.specify/memory/constitution.md` | Amend to 1.4.0 (below). |
| `README.md`, `CLAUDE.md` | New layout, registry, workflow name, the `docker-hub` environment, the two-step pin bump. |
| `specs/002-vm-gh-runner/spec.md` | One line under the title: `Image path and registry superseded by specs/006-docker-images.` The rest of 001 and 002 stays as written (history). |

### Files to change (PR 2, the re-pin, after the first publish)

| File | Change |
|---|---|
| `scripts/vm/runner.sh` | Line 60 pin becomes `docker.io/sudtanj/gh-runner@sha256:<digest>`; line 272 message becomes `image pull refused (the Docker Hub repository must be public)`. |
| `tests/vm-runner.sh` | The `ghcr\.io` regexes, the stub reference and the error strings (lines 277 to 308, 463) become `docker\.io`. |
| `README.md` | Remove the remaining ghcr mentions. |
| `specs/002-vm-gh-runner/quickstart.md` | The step "make the package public" becomes "the Docker Hub repository is public by default; check it". The only 002 file that is operational text, not history. |

PR 2 does not bump `CONFIG_REV`: no container flag changes, and the existing drift check already recreates the container when the image reference differs. Verify this on the first VM run (U4).

### Constitution amendment, 1.3.0 to 1.4.0 (MINOR)

- Principle I exception: container-less jobs allowed in `.github/workflows/docker-images.yml` are `detect`, `build` and `publish`. Every action pinned by SHA; `persist-credentials: false`; `permissions` exactly `contents: read` (the `packages: write` clause goes); no build cache; `build` and `detect` read no secret and no Bitwarden value; `publish` runs only from `main`, uses `environment: docker-hub`, and reads `BWS_ACCESS_TOKEN` only as the `env:` of the one step that runs `scripts/ci/dockerhub-login.sh`, which fetches the Docker Hub token with the digest-pinned dilu-runner's `bws`; the dilu-runner digest used there is the same digest as in every other job.
- Principle II: delete the `github.token` bullet. Add: the `docker-hub` environment's machine account reads only the Docker Hub token secrets.
- Principle VII: "run only for the paths it builds" becomes "run only for the images whose folder changed".
- Update `tests/repo.sh` in the same PR (it enforces these rules).

### `tests/repo.sh` rules for `docker-images.yml`

Replace the old image rules; keep the line-based parser and its fail-closed behaviour.

1. Jobs without a container: only `detect`, `build`, `publish`, and only in this file.
2. Each of the three: `permissions` block with `contents: read` and nothing else; `timeout-minutes` set.
3. `publish`: `if: github.ref == 'refs/heads/main' && needs.detect.outputs.count != '0'`; `environment: docker-hub`; trigger `push` limited to `branches: [main]`.
4. `build`: no `environment`; `if` contains `github.ref != 'refs/heads/main'`.
5. `secrets.` appears only as `secrets.BWS_ACCESS_TOKEN`, once, in `publish`, as an `env:` entry of the step whose `run:` starts with `scripts/ci/dockerhub-login.sh`. Any `secrets.` in `detect` or `build` fails. `github.token` and `GITHUB_TOKEN` as a secret fail everywhere.
6. No `${{` inside a `run:` block of this file.
7. No `ghcr.io`, `cache-from`, `cache-to`, `type=gha`, `dilu-env`, `DILU_KEYS`, `pull_request_target`, `id-token`.
8. The `DILU_RUNNER:` env entry must be a digest-pinned dilu-runner and joins the one-digest cross-check with the `container:` images in `ci.yml`.
9. Checkout steps carry `persist-credentials: false`; all `uses:` pinned by 40-hex SHA.
10. The workflow `paths:` lists `docker-images/**`, the workflow file and `scripts/ci/detect-images.sh`.
11. Scripts run by path (`scripts/ci/detect-images.sh`, `scripts/ci/dockerhub-login.sh`) must be executable (existing check).

### `tests/detect-images.sh`

Sources `scripts/ci/detect-images.sh` (which runs `main` only when executed), then redefines `has_dockerfile` as a lookup in a test-owned list, so it needs no filesystem, git, `mkdir` or `mktemp`. It calls the pure functions: `valid_name`, `base_mode EVENT BASE`, `select_images MODE INPUT` (changed paths on stdin), `to_json`. Cases and properties are listed in the test plan. Bash builtins only.

## Data and API contracts

[contracts/detect-images.md](./contracts/detect-images.md) gives the script's environment, outputs and exit codes. The registry contract: `docker.io/sudtanj/<folder>:sha-<12>`, public, one tag per commit per changed image, digest in the job summary.

## Steps

All steps are for the engineer. Steps 1 to 5 can run in parallel after step 0; 6 needs 2 and 3; 7 needs all; 8 is PR 2.

0. **Move**: `git mv images docker-images`; fix `gh-runner-api.sh` line 139; update `tests/image.sh` paths; run `bash tests/image.sh`.
   Acceptance: `bash tests/image.sh` passes with only path edits. Constraint: no content change inside `docker-images/gh-runner/`.
1. **Detection script and its test** (`scripts/ci/detect-images.sh`, `tests/detect-images.sh`, contract file).
   Acceptance: every AC-001, 002, 004, 009 to 013, 017 to 024 case in the test plan passes with `bash tests/detect-images.sh` in the dilu-runner image environment (builtins only).
   Constraint: no `git` call outside `main`; names validated before any use; `set -euo pipefail` only inside `main`, so sourcing does not change the test's shell options.
2. **Login script** (`scripts/ci/dockerhub-login.sh`).
   Acceptance: text checks in `tests/repo.sh` or a small block in `tests/detect-images.sh`: contains `--password-stdin` and `::add-mask::`, contains no `set -x`, no `echo "$token"`/`printf` of a token to stdout. Mode 755.
3. **Workflow** (`docker-images.yml`, delete `runner-image.yml`).
   Acceptance: matches the shape above; `bash tests/repo.sh` passes (after step 4).
4. **`tests/repo.sh`**: new rules and fixtures, mutation tests for each rule (a mutated good workflow fails with the named tag).
   Acceptance: all rules in the list above have a passing and a failing fixture.
5. **Dependabot and its test** (`.github/dependabot.yml`, the checker and fixtures in `tests/image.sh`).
   Acceptance: the real file passes; fixtures for a missing `directories`, `directories: ['/']` and a stale `/images/...` path fail.
6. **Constitution 1.4.0, README, CLAUDE.md, spec 002 pointer line.**
   Acceptance: `tests/public.sh` passes; README lists the layout, the `docker-hub` environment and the two-step pin bump; CLAUDE.md no longer says "the two image jobs in `runner-image.yml`".
7. **Verify**: `bash -n` on every script; run `bash tests/public.sh`, `bash tests/repo.sh`, `bash tests/image.sh`, `bash tests/detect-images.sh`, `bash tests/vm-runner.sh`. Open PR 1 after the owner's prerequisites are done.
8. **PR 2 re-pin**, after the first publish summary shows a digest. Contents as listed.
   Acceptance: `tests/vm-runner.sh` passes with the docker.io regexes; grep of workflows, scripts, tests and README finds no `ghcr.io`.

## Test plan (qa)

Every acceptance criterion maps to a test. "text" means a text check in `tests/repo.sh`. "live" means the first run on `main` or a throwaway PR, which `quickstart.md` describes; a text test guards the same rule.

| AC | Test |
|---|---|
| AC-001, 002 | `detect-images.sh`: `select_images` on one and two folders |
| AC-003 | text: tag is `sha-${GITHUB_SHA::12}`, namespace `docker.io/sudtanj`, summary line present; live: summary digest |
| AC-004 | `detect-images.sh`: no matching path gives `[]` and count 0; text: `build` and `publish` carry the `count != '0'` guard |
| AC-005 | text: `fail-fast: false` on both matrices; live: not exercised (needs a broken image) |
| AC-006 | `detect-images.sh`: PR mode with one folder |
| AC-007 | text: rules 3 to 5; `build` has no `environment` and no `secrets.` |
| AC-008 | text: the smoke step tests for `smoke.sh` and runs it with the image tag; build step has no `|| true` |
| AC-009 to 011 | `detect-images.sh`: dispatch named, empty, unknown, no Dockerfile, bad name |
| AC-012 | `detect-images.sh`: a folder name not in any fixture list but in the fake Dockerfile list |
| AC-013, 024 | `detect-images.sh`: names with space, uppercase, leading dash, newline, `..`, over-length each exit 1 |
| AC-014 | live: first publish run after merge (or dispatch) |
| AC-015 | `vm-runner.sh` (PR 2) plus a grep test for `ghcr.io` absence in PR 2 |
| AC-016 | text: no `dilu-gcp-ssh`, no `vm-setup` reference in the image workflow |
| AC-017 | `detect-images.sh`: `base_mode` with 40 zeros, empty, and a "fetch failed" marker |
| AC-018 | `detect-images.sh`: workflow file path and script path select all |
| AC-019 | `detect-images.sh`: changed path in a folder absent from the Dockerfile list |
| AC-020, 021 | `detect-images.sh`: folder without Dockerfile; file directly under `docker-images/` |
| AC-022, 023 | `detect-images.sh`: nested path; path outside `docker-images/` |
| AC-025 | text: concurrency group uses `github.sha` for non-PR events, `cancel-in-progress` only for PR |
| AC-026 | text: login step follows the smoke step; the script exits non-zero when both keys fail (string check); live: wrong-token dry run is not done, to avoid a lockout |

Property tests (qa), written in `tests/detect-images.sh` with `$RANDOM` loops, 200 iterations each:

- **P1** permuting the input path list, or repeating paths, does not change the output.
- **P2** every output name matches the name regex and is in the Dockerfile list.
- **P3** in `diff` mode every output name has at least one changed path under `docker-images/<name>/`, unless the all-rule fired.
- **P4** adding paths outside `docker-images/` that are not the two trigger files never changes the output.
- **P5** output is sorted and has no duplicates.
- **P6** `to_json` output contains only `[`, `]`, `"`, `,` and name characters.

## Invariants (qa turns each into a property or text test)

1. Selected names are valid Docker repository names with a `Dockerfile`, sorted, unique (P2, P5).
2. A pull request run reads no secret and never logs in (rules 4, 5).
3. A push step never runs before the smoke step of the same matrix entry (step order text test).
4. The only tag ever pushed is `sha-<12>` (text test: no other `docker push` or `-t` with a registry name).
5. The Docker Hub token never reaches a log: it is masked before first use, and appears in no `run:` text.
6. One dilu-runner digest across `ci.yml` and `docker-images.yml`.
7. `${{` never appears inside a `run:` block of the image workflow.
8. Order-independence and idempotence of selection (P1).

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| detect: fetch base | base SHA unreachable (force push, GC) | non-zero `git fetch` | select all, log `base not fetchable, selecting all` | `base_mode` case, AC-017 |
| detect: `before` zeros | first push of a branch | string compare | select all | AC-017 |
| detect: diff | `git diff` fails | non-zero exit | script exits 1, no matrix, no image job runs | text: no `|| true` on the diff |
| detect: name check | folder `My Image` with Dockerfile | regex | exit 1 naming the folder | AC-013 |
| detect: dispatch input | unknown or invalid name | existence and regex | exit 1 naming the input | AC-011 |
| build | Dockerfile fails | docker exit | that matrix entry fails, others continue | text: `fail-fast: false` |
| smoke | `smoke.sh` non-zero | exit code | entry fails, nothing pushed (login comes after) | step-order text test |
| login: environment missing | `docker-hub` environment or secret absent | `BWS_ACCESS_TOKEN` empty | script exits 1 `BWS_ACCESS_TOKEN is not set` before any docker call | text on the script |
| login: Bitwarden down | `bws` non-zero | docker run exit | script exits 1, no push | text |
| login: wrong or expired token | `docker login` rejected for both keys | exit codes | exit 1 with the key names, never the value | text |
| login: key missing or duplicated | not exactly one secret per key | count check | try the next key, then exit 1 | text |
| push | Hub rate limit, network, repository creation denied | `docker push` exit, no digest in output | job fails with the push output, `docker logout` still runs | text: logout has `if: always()` |
| summary | digest not parsed | regex miss | job fails | as today |
| rerun same SHA | tag exists | none | `sha-<12>` is overwritten by the rebuilt image; the summary digest is authoritative | documented |
| two pushes at once | one run cancelled | concurrency | not possible on `main` (group per SHA) | AC-025 |

## Pre-mortem: it shipped and broke

1. **A fork or PR job got the token.** Prevented by: no `secrets.` outside the one `publish` step, `publish` guarded by `github.ref == 'refs/heads/main'`, the environment limited to `main`, `tests/repo.sh` rules 3 to 5 with mutation fixtures.
2. **An image never published because its change was missed.** Causes: a cancelled pending run, an unreachable base, a rename. Prevented by: concurrency per SHA on `main`, "select all" on any base doubt, `--no-renames`, and `workflow_dispatch` with an empty input to rebuild everything.
3. **Shell injection through a folder name.** Prevented by: the name regex before use, values passed only through `env:`, no `${{ }}` in `run:` blocks (rule 6), quoted `"$IMAGE"` everywhere.
4. **The VM broke at merge because the pin pointed to a missing image.** Prevented by the two-PR order: PR 1 leaves `runner.sh` on the existing ghcr digest; PR 2 pins only a digest read from a real publish summary.
5. **The first publish fails and nobody notices.** Causes: missing environment, scoped machine account lacks the secret, Docker Hub repository auto-creation denied or created private. Prevented by: the quickstart prerequisites checked before merge; the failing login message naming the key; a `workflow_dispatch` re-run documented; PR 2 does not open until a digest exists. Residual risk: Hub repository visibility (R3).

## Security assessment (planner's own)

- Trust boundary: PR code runs only in `detect` and `build`, which hold `contents: read`, no secret, no environment. A fork PR can edit the workflow in its own branch, but GitHub runs fork PRs with a read-only token and no secrets, and the `docker-hub` environment only deploys from `main`.
- The workflow file on `main` is what `push` runs, so the token is exposed only to merged code. The owner reviews each PR.
- `pull_request_target` stays banned (existing rule). `id-token` stays banned.
- Token handling: fetched late (after build and smoke), masked before use, piped on stdin, logged out with `if: always()`. The machine account is read-only and sees only the Docker Hub secrets, so a leaked `BWS_ACCESS_TOKEN` gives Hub push, not GCP.
- The dilu-runner image is pulled by digest, as in every other job.
- Supply chain: no new third-party action. `docker/login-action` is removed. Dependabot keeps the two remaining SHA pins and the Dockerfile base images current.
- Residual: a malicious `Dockerfile` or `smoke.sh` merged to `main` runs before login on the same VM, so it cannot read the token (login is a later step, and the token is never in the environment of the build and smoke steps). A merged `Dockerfile` can still push a bad image under `sha-<12>`; that is the owner's review.

## Devops assessment (planner's own)

- Runner cost: the `detect` job takes seconds; skipping runs through `paths:` removes it for unrelated changes (constitution VII).
- Disk: the hosted runner starts clean; no cache by rule.
- Rate limits: Docker Hub pulls of base images by an anonymous hosted runner can hit the anonymous limit. The login happens after the build, so builds pull anonymously as today (ghcr and Hub bases already do). If this shows up, move the login earlier in a later change (R2).
- Rollback and observability: the job summary is the record of what was pushed.

## Edge cases (feiyi-edge-cases, answered for this plan)

- **Inputs**: empty list, one, many: handled (AC-001, 002, 004, 010). Maximum: a name over 63 characters is rejected (AC-013). Duplicates: P1, P5. Unicode, newline, NUL, spaces in folder names: rejected by the ASCII regex before use (AC-024); a NUL cannot be in a path. Malformed input: invalid `dispatch` input and a missing field (empty `BASE`) are handled (AC-011, AC-017).
- **State**: first run: all zeros select all (AC-017). Older version data: none stored. Crash mid-operation: a failed push leaves at most an untagged blob; the next run overwrites `sha-<12>`. Partial failure: matrix entries are independent (AC-005). Retry: idempotent apart from the digest of a rebuilt image, documented.
- **Time and concurrency**: two pushes: separate concurrency groups on `main` (AC-025). Timeouts: `timeout-minutes` on every job; `docker login` and `bws` run inside the job timeout. Clock or time zone: not used. Ordering: `before` is per push, so late runs diff the right range.
- **Resources**: disk full or large images: the hosted runner's disk is the limit, as today; no cache. Slow or down dependency (Hub, Bitwarden): the login fails closed before any push. Unbounded growth: one `sha-<12>` tag per change per image accumulates on Hub; retention is out of scope (R5). The 1 GB planning machine runs no builds.
- **Permissions**: who can publish: merged code on `main`, with the environment secret. PR code must not see: the token, the Bitwarden account. Values trusted by mistake: folder names, the dispatch input and the base SHA all come from the repo or the event; names are validated, the SHA is only passed to `git fetch` as a quoted argument and rejected unless it matches `^[0-9a-f]{40}$`.
- **UI**: N/A, no screen. The job summary shows the digest or the failure message.

## Rollout and rollback

Rollout order:

1. Owner prerequisites (quickstart): create environment `docker-hub` restricted to `main`, create the dedicated machine account, store its token as that environment's `BWS_ACCESS_TOKEN`.
2. Merge PR 1. The push run selects `gh-runner` (its files moved) and publishes it. If the prerequisites were not done, the login fails and nothing is pushed; fix and re-run with `workflow_dispatch` on `main` (empty input).
3. Read the digest from the job summary and confirm the Docker Hub repository is public.
4. Open PR 2 with that digest. After merge `vm-setup` pulls it.

Rollback: revert PR 1 (restores `images/`, `runner-image.yml` and the ghcr publish; the VM never left ghcr). Revert PR 2 alone to return the VM to the ghcr digest, which stays on ghcr. Remove the `docker-hub` environment secret to disable publishing without a revert. The Docker Hub tags already pushed stay; delete them by hand if needed.

## Open risks

- **R1** `bws` path in the dilu-runner image (`/usr/local/bin/bws`) is taken from the sibling repo's script and not checked here: the planning machine has no docker. First live run verifies it (U1).
- **R2** Anonymous base-image pulls could hit Docker Hub limits; no evidence yet.
- **R3** Docker Hub creates the repository on first push only if the access token has the right scope, and visibility follows the account default (public, per the owner). If private, the VM cannot pull and PR 2 must not merge (the new refusal message says so).
- **R4** Dependabot's `directories` glob is not testable offline; GitHub reports a bad config in the repo's Dependabot tab only (U3).
- **R5** Tags accumulate with no retention.
- **R6** The first run bundles the folder move, the workflow rewrite and the first Hub publish in one merge; a failure leaves only the publish undone (the VM is unaffected).
- **R7** The `tests/repo.sh` rewrite is the largest change by lines (its fixtures embed a full sample workflow). Keep the edit to the image block.
- **R8** `GIT_REVISION` is passed to every image; an image whose Dockerfile lacks the `ARG` gets a build warning, not a failure.
