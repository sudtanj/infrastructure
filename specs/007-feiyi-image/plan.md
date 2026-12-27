# Implementation Plan: The feiyi image, built from pinned versions and bumped daily

**Branch**: `007-feiyi-image` | **Date**: 2026-12-27 | **Spec**: [spec.md](./spec.md)

## Summary

`docker-images/feiyi/` joins the 006 pipeline. Its Dockerfile takes every dependency version and SHA-256 as a build argument with no default. The arguments come from `docker-images/feiyi/versions.env`. Three changes to the 006 pipeline make that work: the build step reads `versions.env` and an optional `tags` file through one script, the artifact carries the extra tags, and `publish` pushes them as data.

Two new workflows run the update loop:

1. `feiyi-versions.yml` (daily cron plus manual start). Job `resolve` (no secret) finds the newest upstream versions and hashes, writes a candidate `versions.env`, and fails when a bot pull request is more than 48 hours old. Job `propose` (environment `feiyi-checker`) mints a one-hour GitHub App token from Bitwarden, updates the fixed branch `bot/feiyi-versions` through the API, opens or updates the pull request, and enables auto-merge.
2. `bot-pr-guard.yml` (`pull_request_target`) provides the required check `guard`. For a pull request authored by any bot other than Dependabot it fails unless the diff is exactly `docker-images/feiyi/versions.env` and every line matches a strict grammar.

The `main` ruleset gains required checks `test`, `build`, `guard`, and the repository allows auto-merge. A green bot pull request merges itself, the push run selects `feiyi`, and 006 publishes.

This plan assumes 006 is merged first. Until PR 15 merges, 007 branches from `006-docker-images`; rebase onto `main` after the merge.

## Technical Context

**Execution environment**: Tests run in dilu-runner (bash builtins only, no coreutils, no `curl`, no `git`, no `base64`). Every new script is a sourceable file whose network and tool calls sit in small functions that tests replace. The three new jobs run on `ubuntu-24.04` without a container because they need `curl`, `gh`, `jq`, `openssl`, `base64`, `sha256sum` and `git` (Complexity Tracking).

**Secrets**: `BWS_ACCESS_TOKEN` of a second machine account, as a secret of the environment `feiyi-checker` only. Bitwarden keys `FEIYI_BOT_APP_ID` and `FEIYI_BOT_APP_KEY`.

**Testing**: new `tests/image-meta.sh`, `tests/feiyi-resolve.sh`, `tests/bot-pr-guard.sh`; changes to `tests/repo.sh`; all run by `ci.yml`. The planning machine has no Docker: nothing that builds an image runs before CI.

## Verified upstream sources (read-only calls, 2026-12-27)

| Dependency | Source | Value seen | Used for |
|---|---|---|---|
| Claude Code | `https://downloads.claude.ai/claude-code-releases/latest` (plain text) | `2.1.358` | version |
| | `.../<ver>/manifest.json`, `platforms["linux-x64-musl"].checksum` | `ef4c574a...c3ac` | SHA-256 of the binary at `.../<ver>/linux-x64-musl/claude` |
| | npm dist-tags of `@anthropic-ai/claude-code` | `latest 2.1.358`, `stable 2.1.352` | cross-check only: `latest` agrees with the download host |
| Codex | `https://github.com/openai/codex/releases/latest` redirect to tag `rust-v0.180.0`; the GitHub API's `releases/latest` agrees and skips the `rust-v0.181.0-alpha.*` prereleases | `0.180.0` | version; asset `codex-x86_64-unknown-linux-musl.tar.gz`, SHA-256 `5e71d014...a008` (API digest, equals the hash of the download) |
| feiyi | `https://github.com/sudtanj/feiyi/releases/download/latest/feiyi-x86_64-linux-musl.sha256` | `001e93fa...c5c2` | SHA-256 of the binary |
| gh | `https://github.com/cli/cli/releases/latest` redirect | `v2.108.0` (pinned today: 2.63.2), amd64 tarball `09e70fd9...f91e` | version, hash |
| jadx | `https://github.com/skylot/jadx/releases/latest` redirect | `v1.5.7` (pinned today: 1.5.6), zip `1755e424...bcf3` | version, hash |

`gh release list -R sudtanj/feiyi` shows one release, tag `latest`, published 2026-10-10 with assets re-uploaded 2026-11-21. It has no version tags. The feiyi daemon has no `--version`: `src/main.rs` reads the arguments, handles `help`, `--help` and `-h` before it loads the config, and otherwise starts the daemon. So the smoke test must never run `feiyi` without `--help`. The engineer reads `src/main.rs` lines 90 to 110 of the feiyi repository once to confirm `--help` exits before any listener starts.

The seed values of `versions.env` are those above, re-resolved on the day the engineer implements.

## Constitution Check

| Gate | Result |
|---|---|
| I. dilu-runner by digest | Exception, amended: `resolve`, `propose`, `guard` run without a container. |
| II. One CI secret | Pass. Still one secret name, `BWS_ACCESS_TOKEN`; the new value lives in its own environment with its own read-only machine account. The guard reads the built-in `github.token` with `pull-requests: read`; the amendment names that one use. |
| III. Nothing private in logs | Pass. App key and token masked on first read; the key never touches a file. |
| IV. Simplicity | Justified in Complexity Tracking. |
| V. Tests | Pass. AC table below. |
| VI. Public repo | Pass. No identifier beyond the public namespace; the App is referenced by Bitwarden key, never by id. |
| VII. Lean | `build` now starts on every pull request (empty selection costs about 30 seconds); the daily run is one short job and stops after `resolve` when nothing changed. A hash is computed only for a dependency whose version changed. |

### Constitution amendment, 1.4.0 to 1.5.0 (MINOR)

Add to the Principle I exception, in these terms:

> The job `resolve` and `propose` of `.github/workflows/feiyi-versions.yml` and the job `guard` of `.github/workflows/bot-pr-guard.yml` also run without a job container, because they need `curl`, `gh`, `openssl` and `git`. Every action is pinned by commit SHA, every checkout sets `persist-credentials: false`. `resolve` and `guard` read no secret. `guard` runs on `pull_request_target`, checks out nothing from the pull request, and holds only `pull-requests: read` and `contents: read` through `github.token`. `propose` reads `BWS_ACCESS_TOKEN` only as the `env:` of its token step, from the environment `feiyi-checker`, which deploys only from `main`; the workflow has no `pull_request` trigger. The App token lives one hour and is scoped to this repository.

Add to Development Workflow:

> Auto-merge stays off, with one exception: a pull request authored by a bot account other than Dependabot, which `guard` limits to `docker-images/feiyi/versions.env` with strictly validated contents, and which must pass `test`, `build` and `guard`. The `main` ruleset requires those three checks.

Bump the version line and the amended date. `tests/repo.sh` keeps its ban on `pull_request_target` everywhere except `bot-pr-guard.yml`.

## Architecture decision

**Chosen**: pins in one env file; a daily checker proposes the bump through a GitHub App token; a `pull_request_target` guard from `main` bounds what a bot pull request may change; auto-merge on the three required checks; 006 publishes on merge.

| Alternative | Why not |
|---|---|
| Checker commits straight to `main` | The ruleset requires a pull request and allows no bypass. Weakening it is worse than the App. |
| Pull request opened with `GITHUB_TOKEN` | GitHub does not start `pull_request` workflows for it, so CI never runs. |
| Fine-grained PAT | Tied to the owner, expires within a year, and the pull request is authored by the owner, so `guard` cannot tell a bot from a person. |
| Build and publish from the checker run, no pull request | Bypasses the ruleset and the smoke test before merge. |
| Guard as a plain `pull_request` workflow | The pull request controls that file and could remove the check. Only the version on `main` is trustworthy. |
| Renovate or Dependabot custom managers | Dependabot cannot read a Claude manifest checksum or a feiyi `.sha256`; Renovate adds an app and a config language for five values. |
| `schedule:` on the VM (the old repository's workflow-cron) | A daily `schedule:` plus manual start suffices (D7); the VM stays minimal. |
| `latest` always on, for every image | Two pushes finishing out of order move it backwards; consumers of other images pin digests. Opt-in by a `tags` file keeps 006's rule for the rest. |

## Design decisions (the seven problems)

**D1. Bot pull requests that trigger CI.** A GitHub App installed on this repository only. Permissions: contents write, pull requests write, metadata read. No `workflows`, so the App cannot edit `.github/workflows` even with a stolen key. The App id and private key are Bitwarden secrets `FEIYI_BOT_APP_ID` and `FEIYI_BOT_APP_KEY` in a project that holds only those two; a dedicated read-only machine account reads it; its access token is the `BWS_ACCESS_TOKEN` secret of the environment `feiyi-checker` (deployment branch `main`). `scripts/ci/github-app-token.sh` fetches both keys the way `dockerhub-login.sh` does (dilu-runner container, `--cap-drop ALL`, exactly two entries with the expected keys), masks them, builds the JWT with `openssl` from the key passed by process substitution (no key file), looks up the installation of this repository, requests an installation token with `repositories` set to this repository and permissions `contents: write, pull_requests: write`, masks it and appends `GH_TOKEN=<token>` to `GITHUB_ENV`. Every network call has `--max-time 20`. Owner steps are in the quickstart. Rejected: the third-party `actions/create-github-app-token` (it would need the key as an action input; the script is 40 lines).

**D2. Auto-merge and the ruleset.** Owner actions: allow auto-merge; add the required status checks `test`, `build`, `guard` to the `main` ruleset; keep no bypass. The checker enables squash auto-merge only on the pull request it opened. `guard` (FR-009, FR-010) fails a bot pull request that touches another path (rename sources included) or whose `versions.env` at the head commit has an unknown, repeated, missing or malformed line. The App has no `workflows` permission, so it cannot change CI files either. The guard runs from `main` through `pull_request_target`: it checks out the default branch (no `ref:`), never executes pull request code, and reads the pull request only through `gh api` with the head SHA in an environment variable. The rule is by author type, not by branch name or by whether auto-merge is on: an attacker cannot dodge it by renaming a branch. A human or Dependabot pull request passes `guard` untouched, so the three required checks apply to everyone. `build` and `test` must always report: `docker-images.yml` drops `paths:` on `pull_request` (the 006 detect script already selects nothing for unrelated changes).

**D3. Pinning feiyi.** By SHA-256 of the release asset, read from the published `.sha256` companion file. The Dockerfile downloads the rolling URL and `sha256sum -c` against `FEIYI_SHA256`. When upstream re-rolls, a build of the old pin fails closed until the next daily bump. The resolver aborts when the `.sha256` file is not one `<64 hex>  feiyi-x86_64-linux-musl` line. The `ADD` cache-busting trick goes away: the build argument changes with every new binary. Recommendation to the owner, not a blocker: cut real tagged releases in the feiyi repository so pins can name a version.

**D4. "Newest" Claude Code and Codex.** Claude Code: the `latest` file of the release host the official installer uses. It is the channel the old Dockerfile asked for (`latest`) and it agrees with npm `latest`. `stable` lags by about a week and is not used. The Dockerfile downloads `.../<ver>/linux-x64-musl/claude` directly and checks the manifest checksum; the pipe-to-bash installer is gone. Codex: the `/releases/latest` redirect of `openai/codex`, which skips prereleases; the tag must match `^rust-v[0-9]+\.[0-9]+\.[0-9]+$` or the run aborts. gh and jadx: the same redirect form, tag `v<x.y.z>`. Hashes are computed from the download only when a version changed. A downgrade (resolved version lower than the pin) is refused with an error: it means upstream withdrew a release and a human decides.

**D5. Smoke test, `docker-images/feiyi/smoke.sh <image>`.** Reads `versions.env`. Every container: `--network none --entrypoint <path>` (the tini entrypoint never runs), no credential, `--read-only` with a tmpfs `/tmp` and `HOME`. Checks, each failing with a `smoke:` line: `claude --version` starts with the pinned version; `codex --version` ends with it; `gh --version` and `jadx --version` contain theirs; `sha256sum /usr/local/bin/feiyi` equals `FEIYI_SHA256`; `feiyi --help` exits 0 and prints text; the image runs as root until the entrypoint drops to `paseo` (`id paseo` exists); `entrypoint.sh` and `configure-codex-provider.sh` are executable and pass `sh -n` inside the image. It never starts the daemon or the relay.

**D6. `latest` and the readable tag without breaking Principle I (M1).** `build` runs `scripts/ci/image-meta.sh <name>` for each image: it prints `arg KEY=VALUE` lines from `versions.env` and `tag <value>` lines expanded from `tags`, validating every key, value and tag, exit 1 on any error. `build` passes the args to `docker buildx build` and records `name=tag` lines for passed images in `tags.txt` inside the existing artifact. `publish` reads `tags.txt` as data, re-validates each tag (`^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$`, not starting with `sha-`, image name valid and in `ok.txt`), tags and pushes each after `sha-<12>` was pushed and verified, checks the registry digest equals the `sha-<12>` digest, and adds the tags to the summary. `publish` runs no new repository script and its text contains no literal `latest`, so the 006 `repo.sh` rule against `:latest` in publish stays. `tags` for feiyi: `latest` and `claude-${CLAUDE_CODE_VERSION}-codex-${CODEX_VERSION}`.

**D7. Cron reliability.** A plain daily `schedule:` plus `workflow_dispatch` is enough. A late or skipped run delays a CLI bump by a day, and the next daily run covers it, so nothing breaks and nothing needs the VM. Two guards: the run fails when a bot pull request is more than 48 hours old, and the quickstart tells the owner that GitHub emails the failing run. GitHub disables scheduled workflows after 60 days without repository activity; merged bumps are activity. If the owner sees a gap longer than three days, start the workflow by hand and revisit.

## Files

| File | Change |
|---|---|
| `docker-images/feiyi/Dockerfile` | From `infrastructure-tools/builder-tools/feiyi/Dockerfile`: version `ARG`s with no default and a `${X:?}` check; direct downloads with `sha256sum -c` for claude, codex, gh, jadx, feiyi; remove the installer pipe, `ADD .sha256`, the `INSTALL_*` switches and the arm64 branch (amd64 only, `uname -m` guard); keep the rest. |
| `docker-images/feiyi/versions.env` | New. Nine keys: `CLAUDE_CODE_VERSION`, `CLAUDE_CODE_SHA256`, `CODEX_VERSION`, `CODEX_SHA256`, `FEIYI_SHA256`, `GH_VERSION`, `GH_SHA256`, `JADX_VERSION`, `JADX_SHA256`. |
| `docker-images/feiyi/tags` | New. Two lines (D6). |
| `docker-images/feiyi/smoke.sh` | New (D5). |
| `docker-images/feiyi/entrypoint.sh`, `configure-codex-provider.sh` | Copied unchanged. |
| `docker-images/feiyi/README.md` | Copied, trimmed: what the image is, env vars, the pin and tag model. Links compose files in `infrastructure-tools` (not copied: consumer files, GCP VM sizing). |
| `docker-images/feiyi/.dockerignore` | New: `README.md`, `smoke.sh`, `versions.env`, `tags`. |
| Not moved | `.platforms`, `docker-compose*.yml`, `.env.example`, `scripts/gcp-free-tier-setup.sh`. |
| `scripts/ci/image-meta.sh` | New, 755 (D6). |
| `scripts/ci/feiyi-pins.sh` | New. The pin grammar: an associative array of key to regex. Sourced by the resolver, the proposer and the guard. |
| `scripts/ci/feiyi-resolve.sh` | New, 755. Reads `docker-images/feiyi/versions.env`, resolves upstream (D4), writes the candidate to `$OUT/versions.env`, prints `changed=true\|false` to `GITHUB_OUTPUT` and a change table to the step summary. Network in `fetch_text`, `fetch_redirect`, `fetch_hash` functions. |
| `scripts/ci/github-app-token.sh` | New, 755 (D1). |
| `scripts/ci/open-bump-pr.sh` | New, 755. Validates the candidate against `feiyi-pins.sh`, then the branch and pull request steps of D2 through `gh api` and `gh pr`. |
| `scripts/ci/bot-pr-guard.sh` | New, 755 (D2). Network in one `pr_files` and one `file_at` function. |
| `.github/workflows/feiyi-versions.yml` | New (below). |
| `.github/workflows/bot-pr-guard.yml` | New (below). |
| `.github/workflows/docker-images.yml` | Drop `paths:` from `pull_request` only; `build` calls `image-meta.sh` and writes `tags.txt`; `publish` pushes the extra tags. |
| `.github/dependabot.yml` | None: `/docker-images/*` already covers `feiyi`. A Dependabot pull request for the Alpine base builds and publishes like any other. |
| `tests/image-meta.sh`, `tests/feiyi-resolve.sh`, `tests/bot-pr-guard.sh` | New. |
| `tests/repo.sh` | See Tests. |
| `.specify/memory/constitution.md` | The amendment. |
| `README.md`, `CLAUDE.md` | Feiyi image, checker, guard, environments, runbook. |
| `specs/006-docker-images/*` | Unchanged. 007 spec FR-004 overrides its "only `sha-<12>`" for images with a `tags` file. |

Not touched: `infrastructure-tools`, `scripts/vm/`, `docker-images/gh-runner/`.

## Workflow contracts

### `feiyi-versions.yml`

- `on: schedule: - cron: '23 3 * * *'` and `workflow_dispatch:` (no inputs). `permissions: contents: read`. `concurrency: {group: feiyi-versions, cancel-in-progress: false}`.
- `resolve`: `timeout-minutes: 10`; checkout (`persist-credentials: false`); step runs `scripts/ci/feiyi-resolve.sh` with `OUT=$RUNNER_TEMP/out`, `REPO: ${{ github.repository }}` through `env:`; step "stale bot pull request": unauthenticated `curl` of the pulls list for head `bot/feiyi-versions`, fails the job when `created_at` is older than 48 hours (after the artifact upload, so the proposal still happens); `upload-artifact` (`versions`, one day) only when changed. Outputs `changed`.
- `propose`: `needs: resolve`, `if: needs.resolve.outputs.changed == 'true'`, `environment: feiyi-checker`, `timeout-minutes: 10`, `DILU_RUNNER` env as in `docker-images.yml`; steps: checkout, download artifact, `github-app-token.sh "$DILU_RUNNER"` (the only step with `BWS_ACCESS_TOKEN`), `open-bump-pr.sh` with `REPO` and the artifact path.
- No `${{` in any `run:` block.

### `bot-pr-guard.yml`

- `on: pull_request_target: types: [opened, synchronize, reopened, edited]`. `permissions: {contents: read, pull-requests: read}`. Job `guard`, `timeout-minutes: 5`, `runs-on: ubuntu-24.04`.
- Steps: checkout with no `ref:` and `persist-credentials: false`; run `scripts/ci/bot-pr-guard.sh` with `env:` `GH_TOKEN: ${{ github.token }}`, `REPO`, `PR` (number), `AUTHOR` (login), `AUTHOR_TYPE`, `HEAD_SHA`.
- The file never names `github.event.pull_request.head.ref`, never uses `ref:` or `repository:` under checkout, and never runs a path under the workspace that a pull request could add other than `scripts/ci/bot-pr-guard.sh` and `scripts/ci/feiyi-pins.sh` from the default branch checkout.

### Changes to `docker-images.yml`

- `pull_request:` loses `paths:`; `push:` keeps it. The `build` job's `if` and steps are unchanged for an empty selection.
- Per image, the loop calls `scripts/ci/image-meta.sh "$name"` once; on exit 1 the image counts as failed. The build args array is `(--build-arg "GIT_REVISION=$GITHUB_SHA" <meta args>)`. Tags go to `$RUNNER_TEMP/images/tags.txt` on `main` next to `ids.txt`.
- `publish` step "Push and verify": after the verified `sha-<12>` push, `while IFS== read -r n t` over `tags.txt`: skip names not in `ok.txt` or whose push failed; validate `t`; `docker tag`; `docker push`; compare digests; failure marks the image failed. The anonymous inspect step also inspects `docker.io/sudtanj/$name:$tag` for each extra tag.

## Data contracts

`versions.env` (each key once, in this order, `\n` endings, no comments, no blank lines):

```
CLAUDE_CODE_VERSION=<x.y.z>      ^[0-9]+\.[0-9]+\.[0-9]+$
CLAUDE_CODE_SHA256=<64 hex>      ^[0-9a-f]{64}$
CODEX_VERSION=<x.y.z>
CODEX_SHA256=<64 hex>
FEIYI_SHA256=<64 hex>
GH_VERSION=<x.y.z>
GH_SHA256=<64 hex>
JADX_VERSION=<x.y.z>
JADX_SHA256=<64 hex>
```

`image-meta.sh` is generic: any key matching `^[A-Z][A-Z0-9_]*$` and value `^[A-Za-z0-9._-]+$`. `feiyi-pins.sh` is the stricter, feiyi-only grammar used by the proposer and the guard.

`tags` (one template per line, `${KEY}` expanded; an unknown key, a leftover `$`, an empty line or an invalid result fails): see FR-004.

`tags.txt` in the artifact: `<image>=<tag>` lines. Parsed with `IFS== read -r`; the tag never contains `=`.

Bot pull request: branch `bot/feiyi-versions`, title `feiyi: bump pins`, body a table of `KEY old new` lines for changed keys (values already validated), commit message `feiyi: bump pins` with the attribution lines from the repository convention.

## Tests

### New scripts

| Test | Rows |
|---|---|
| `tests/image-meta.sh` | no `versions.env` and no `tags` (no output, exit 0); valid file; bad key; bad value (space, `;`, `$`, newline); duplicate key; expansion; unknown key in a tag; tag starting `sha-`; tag with `/`, `:` or space; empty line; no trailing newline; CRLF; folder with `tags` but no `versions.env` using a literal tag. |
| `tests/feiyi-resolve.sh` | Replaces the fetch functions. Nothing changed; one version changed (hash computed only then); all changed; prerelease-looking tag aborts; empty answer; garbage `latest` file; downgrade refused; manifest without `linux-x64-musl`; `.sha256` file malformed or naming another file; hash fetch fails; output file order and format exact. |
| `tests/bot-pr-guard.sh` | Replaces `pr_files` and `file_at`. Human author passes; Dependabot passes; bot with exactly the file passes; bot with an extra file, a rename away from or to the file, a deleted file, no file, 3000 files (pagination); contents with an extra key, missing key, duplicate key, bad value, comment line, CRLF, empty file; guard failure prints no raw value from the pull request (escaped with `%q`). |
| `tests/repo.sh` | Extended below. |

### `tests/repo.sh`

- Allow `pull_request_target` only in `bot-pr-guard.yml`, and there require: `permissions` exactly `contents: read` and `pull-requests: read`; no `secrets.` reference; no `ref:` or `repository:` under checkout; no `head.ref`; `github.token` only in the guard step's `env:`; no container-less job other than `guard` in that file.
- Container-less jobs allowed in `feiyi-versions.yml`: `resolve` and `propose`, under rules: one `schedule` cron that is daily (a fixed minute off the hour, a fixed hour, `* * *`), `workflow_dispatch` present, no `pull_request*` trigger; `resolve` has no `secrets.` and no `environment`; `propose` has `environment: feiyi-checker`, `needs: resolve`, and `BWS_ACCESS_TOKEN` exactly once, as the `env:` of the step that runs `scripts/ci/github-app-token.sh`; no `${{` in any `run:` block; each with `timeout-minutes`.
- The weekly-cron rule for `vm-setup` stays scoped to the workflow that holds `vm-setup`.
- Image workflow: no `paths:` under `pull_request`; `push` keeps its paths; the build step calls `scripts/ci/image-meta.sh`; `publish` text has no `latest` and reads `tags.txt`; the extra-tag loop comes after the `sha-` push and its verification; `tags.txt` is written only on `main`.
- Update the `sha-` tag invariant text check to allow the extra tags that come from `tags.txt`; update fixtures that hard-code the `pull_request` paths (006's lines near 956 and 1289).
- `docker-images/feiyi`: `versions.env` has exactly the nine keys; `smoke.sh` contains `--network none` and `--entrypoint` and does not contain a bare `feiyi --version`; the Dockerfile has no `curl ... | bash`, no `ARG X=` default for a pinned key, and a `sha256sum -c` per downloaded binary.
- Every file in `docker-images/feiyi` passes `tests/public.sh`.

### AC to test

| AC | Test |
|---|---|
| 001, 005 | `repo.sh` Dockerfile and `versions.env` text rules; `image-meta.sh` rows; the PR build |
| 002 | `repo.sh` text rules on `smoke.sh`; run live by `build` |
| 003, 004, 019 | `repo.sh` publish rules; live on the first publish after merge |
| 006 to 010 | `tests/feiyi-resolve.sh` |
| 007, 008 | `repo.sh` `feiyi-versions.yml` rules plus `open-bump-pr.sh` rows (stub `gh`); live on the first change |
| 011 | `repo.sh` stale step text rule; live not exercised |
| 012, 017 | live (R3); the ruleset is owner setup |
| 013 to 016 | `tests/bot-pr-guard.sh`; `repo.sh` guard workflow rules |
| 018 | `repo.sh` `workflow_dispatch` rule |

### Invariants qa turns into property tests

1. A string accepted by `image-meta.sh` as a key, value or tag contains none of `$`, backtick, quote, space, `;`, `/`, newline, `=` (in the value of a tag).
2. A `versions.env` accepted by `feiyi-pins.sh` has exactly nine lines, each key once.
3. `bot-pr-guard.sh` exits 0 for a bot only when the file list is exactly one entry and equals the target path.
4. `feiyi-resolve.sh` never writes a candidate with a version lower than the pin.
5. The tag set pushed for an image with no `tags` file is exactly `{sha-<12>}`.
6. No workflow with a secret in `env:` has a `run:` block containing `${{`.
7. One dilu-runner digest across `ci.yml`, `docker-images.yml` and `feiyi-versions.yml`.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| resolve: fetch | host down, HTML error page, empty answer | regex on every answer, `--fail`, `--max-time` | run fails, no candidate | `feiyi-resolve.sh` rows |
| resolve: hash | download fails or truncated | exit code, 64-hex check | run fails | row |
| resolve: feiyi mid-upload | `.sha256` malformed | regex | run fails | row |
| propose: token | key wrong, App not installed, token request refused | script exit codes | run fails, nothing changes, nothing printed | text rules |
| propose: branch | branch exists without a pull request, stale | API lookup | delete and recreate from `main` | `open-bump-pr.sh` rows |
| propose: auto-merge | repository setting off | `gh` exit | run fails naming the setting | row |
| guard: wrong paths | bot pull request edits another file | file list | `guard` red, no merge | `bot-pr-guard.sh` |
| guard: not reported | `pull_request_target` check not attached to the head commit | first live pull request | auto-merge never fires; owner merges by hand (R2) | live |
| build: bad pin | hash mismatch, version removed upstream | `sha256sum -c`, curl `-f` | build red, pull request stays open | PR CI |
| build: new version breaks smoke | version mismatch, crash | smoke | red, pull request stays open, 48-hour alarm | PR CI |
| main push build: feiyi re-rolled since the PR | hash mismatch | build | red run on `main`, next daily bump heals | doc |
| publish: extra tag | push fails, digest differs | exit and compare | image marked failed, run red; `sha-<12>` already exists | `repo.sh` text |
| publish: out of order | older run finishes last | none | `latest` points at an older build until the next publish | doc (R1) |

## Pre-mortem: it shipped and broke

1. **A bot pull request changed something else and merged.** Prevented by: `guard` from `main` by author type; App without `workflows`; required checks in the ruleset; no bypass; `bot-pr-guard.sh` rows including renames; the ruleset change is an owner step listed in the quickstart and checked first.
2. **CI never ran on the bot pull request.** Prevented by: App token, not `GITHUB_TOKEN`; the first live run is part of the rollout and is checked before the owner trusts the loop.
3. **The pins published an image that does not run.** Prevented by: `smoke.sh` on every bump pull request, with version and hash assertions, before auto-merge.
4. **The daily run silently stopped.** Prevented by: failing runs email the owner; the 48-hour stale alarm; one manual start in the runbook; the 60-day rule documented.
5. **A secret leaked into a public log.** Prevented by: key and token masked before first use; the key goes through process substitution only; `propose` holds the token only in one step and runs main code only (environment restricted to `main`, no pull request trigger); `repo.sh` rules; no `set -x`.

## Security assessment

- Trust boundary: pull request code runs only in `build` (no secret). The guard never runs pull request code. `propose` and `resolve` run on a schedule from `main`.
- App key compromise: the attacker can push branches and open pull requests as the bot but cannot touch `.github/workflows` (no permission), cannot push to `main` (ruleset, no bypass), and cannot merge any change outside the versions file (guard). They can change the pins to hashes of attacker binaries only if they also host a matching URL; the Dockerfile fixes the URLs to the official hosts, so a hash change alone makes the build fail.
- Supply chain: each binary is verified against a SHA-256 taken from the vendor's own published manifest or checksum file, or computed at first download for GitHub assets (trust on first use, same as the API digest). The Claude installer script is no longer executed.
- The `tags` file and `versions.env` are read from `main` by the build job only; `publish` takes tags from the artifact and validates them.
- Residual: someone with write access can enable auto-merge on a pull request they or the owner opened; that needs write access they already have and passes the same required checks.
- The old repository can still push `latest` (R1).

## Devops assessment

- Hosted runner: the feiyi image is large (openjdk, radare2, tshark, a 300 MB Claude binary); `docker save` doubles the disk use and the one-day artifact is over 1 GB. `ubuntu-24.04` has about 14 GB free, which fits; if the build starts failing on space, remove preinstalled tools in a step first (not planned now).
- Build time: a cold build is several minutes; no cache by constitution.
- Cost: the daily run is one short job; a no-change day ends after `resolve`.
- `build` now starts on every pull request, so an unrelated pull request pays about 30 seconds.
- No VM or infrastructure change. The consumers (`init-feiyi.sh`, compose files) keep pulling `sudtanj/feiyi:latest`.

## Complexity Tracking

| Added | Why | Simpler option rejected |
|---|---|---|
| Container-less `resolve`, `propose`, `guard` | dilu-runner has no `curl`, `gh`, `git`, `openssl` | Adding them to dilu-runner enlarges every job's image |
| `pull_request_target` guard | A required check the pull request cannot edit | A `pull_request` check is controlled by the attacker |
| Scripts in `scripts/ci` rather than inline | Testable in dilu-runner without a network | Inline steps cannot be tested by `tests/` |
| App token script (JWT in bash) | Avoids a third-party action holding the key | `actions/create-github-app-token` |
| `image-meta.sh` generic, not feiyi-only | One folder file contract for every image; no feiyi code in the workflow | Hard-coded feiyi branches in `docker-images.yml` |

## Edge cases (feiyi-edge-cases)

- **Inputs**: empty, malformed, truncated upstream answers: regex on every value, `--fail`; duplicates in `versions.env`: rejected; newline, NUL, Unicode, very long: the ASCII patterns reject them, tags are capped at 128; CRLF: rejected by the line grammar (tests).
- **State**: first run: the seed pins equal upstream, so `changed=false`. Crash after the branch update and before the pull request: the next run finds the branch with no pull request, recreates it. Partial failure after the pull request is created and before auto-merge: next run enables it (idempotent). Retry: safe; same candidate gives same content, `PUT` of identical content is a no-op commit that the script skips.
- **Time and concurrency**: two checker runs: the concurrency group queues them; `propose` is idempotent. Timeouts: every job and every network call. Clock: the 48-hour check uses the API timestamp against the runner clock; skew of minutes is harmless. Ordering: upstream releasing twice inside a day collapses into one pull request; a re-roll between pull request and merge is handled in the failure table.
- **Resources**: disk for the image (above). Bot pull requests do not accumulate (one branch, deleted on merge by the owner's setting). Run logs are public and small.
- **Permissions**: App scoped to one repository; guard from `main`; trusted-by-mistake values (branch name, author login, file contents, tag templates) are all validated before use, and the guard uses author type, not branch name.
- **UI**: N/A, no screen. The step summary lists the change table and, on publish, the digests and tags.

## Rollout and rollback

1. Merge 006 (PR 15). Rebase `007-feiyi-image` onto `main`.
2. Owner completes the part-one quickstart items (Docker Hub, environment, Bitwarden, App). Do not add the required checks yet: `guard` does not exist on `main`.
3. Merge 007. The push run builds `feiyi` and publishes the three tags. Confirm the anonymous inspect of each.
4. Owner adds the required checks `test`, `build`, `guard` to the ruleset and turns on auto-merge and branch deletion (quickstart part two).
5. Start the checker by hand. With the seed pins current it ends with `changed=false`. To prove the loop, edit a pin to an older value in a throwaway pull request and let the checker bump it, watching the first bot pull request for `guard`, CI, auto-merge and the push run.

Rollback: revert 007 (the image folder and workflows go; published tags stay). Faster, with no revert: disable the `feiyi-versions` workflow in the Actions tab, or delete the `feiyi-checker` environment secret. Remove the three required checks from the ruleset and turn auto-merge off if the guard is removed.

## Open risks

- **R1** `latest` races: the old publisher in `infrastructure-tools` and out-of-order 007 runs can both move `latest`. A manual run for `feiyi` on `main` republishes from the current pins. Retire the old publisher when ready.
- **R2** `pull_request_target` checks are expected to appear on the pull request head commit and satisfy a required check. Not provable from here. If not, the fix is a `check-runs` post from the guard through the API, or merging bump pull requests by hand.
- **R3** A merge done by auto-merge under an App identity should fire the `push` workflows. Not provable from here. Fallback: the owner starts the image workflow by hand, or the App gains `actions: write` and `propose` dispatches it.
- **R4** Running the Claude binary directly (without its `install` step) is expected to work: the install step only places the file. The smoke test decides. Fallback: run `claude install <version>` once in the build stage, still from the checksummed binary.
- **R5** GitHub's 60-day schedule disabling on an idle repository.
- **R6** The feiyi daemon has no `--version`; `--help` must exit before any listener starts (engineer reads `src/main.rs` first). Fallback: check the hash only.
- **R7** Trust on first use for GitHub release assets: the checker hashes what it downloaded.
- **R8** Claude Code `latest` can be a version that proves unstable; the bump pull request goes red and waits.
- **R9** Image size and one-day artifact over 1 GB.
