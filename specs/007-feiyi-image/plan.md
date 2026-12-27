# Implementation Plan: The feiyi image, built from pinned versions and bumped daily

**Branch**: `007-feiyi-image` | **Date**: 2026-12-27 | **Spec**: [spec.md](./spec.md)

## Summary

`docker-images/feiyi/` joins the 006 pipeline. Its pins live in `versions.env`; its extra tags live in `tags`. One new workflow, `feiyi-versions.yml`, runs daily with `GITHUB_TOKEN` only. It (a) publishes when `main` has no image for its tags, (b) resolves the newest Claude Code and Codex that are at least 72 hours old plus the current feiyi, and (c) on a change pushes `bot/feiyi-versions`, opens a pull request assigned to the owner, dispatches `ci.yml` and `docker-images.yml` on the branch so `test` and `build` attach to the head, enables auto-merge, waits for the merge and dispatches the publish on `main`.

Assumes 006 is merged first.

## Architecture decision

**Chosen**: no App, no PAT, no guard. A merge or push by `GITHUB_TOKEN` starts no workflow, so the checker starts every run it needs with `workflow_dispatch` (allowed by `actions: write`). Required checks are matched by name and commit SHA, so dispatched `test` and `build` runs on the branch head satisfy them (to be proven live first, T001).

| Alternative | Why not |
|---|---|
| GitHub App token plus `pull_request_target` guard and author exemption | Security review H1/H2: a stolen App key plus the exemption merges arbitrary code. Two more secrets, a second Bitwarden project, an environment and a 40-line JWT script. Kept as the fallback appendix. |
| Fine-grained PAT | Tied to the owner, expires, bot PR looks human. |
| Commit straight to `main` | Ruleset requires a pull request, no bypass. |
| Build and publish inside the checker, no PR | Skips the ruleset and the pre-merge smoke test. |
| Renovate / Dependabot custom managers | Cannot read a Claude manifest checksum or a feiyi `.sha256`. |
| Cooldown for feiyi | The owner overwrites old assets of the rolling release; an old pin would stop building. |
| `latest` for every image | Out-of-order pushes move it backwards. Opt-in per image by `tags`. |

## Verified upstream sources (read-only, 2026-12-27)

| Dependency | Source | Seen |
|---|---|---|
| Claude Code | npm `https://registry.npmjs.org/@anthropic-ai/claude-code`, `time["<v>"]` (publish time) | `2.1.358` at 2026-12-24T03:45Z |
| | `https://downloads.claude.ai/claude-code-releases/<v>/manifest.json` (+ `.sig`), `platforms["linux-x64-musl"].checksum`; binary at `.../<v>/linux-x64-musl/claude`; key at `https://downloads.claude.ai/keys/claude-code.asc` | manifest has `version`, `manifestSignatureEnforcement: flag` |
| Codex | `gh api repos/openai/codex/releases`, `tag_name`, `prerelease`, `published_at`, asset `codex-x86_64-unknown-linux-musl.tar.gz` field `digest` | `rust-v0.180.0`, 2026-12-23T01:47Z, `sha256:5e71d014...a008` |
| feiyi | `https://github.com/sudtanj/feiyi/releases/download/latest/feiyi-x86_64-linux-musl(.sha256)` | rolling release |

Pinned signing-key fingerprint: `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE`. The planning machine has no `gpg`: the fingerprint of the downloaded key and the signature check are unverified until T009 runs on a runner.

`feiyi --help`: in `src/main.rs`, `main` handles `help`, `--help`, `-h` (prints, returns) before `Config::load`, any listener or any file creation. So smoke runs `feiyi --help`.

Alpine 3.23 (the user's pick) carries every package the Dockerfile installs (`openjdk17-jre-headless`, `radare2`, `tshark`, `docker-cli`, `docker-cli-compose`, `su-exec`, `tini`, `ripgrep`, `xxd`, `jq`, `unzip`, `git`, checked in the 3.23 main and community indexes).

## Constitution Check

| Gate | Result |
|---|---|
| I. dilu-runner by digest | Exception, amended: job `check` of `feiyi-versions.yml` runs without a container (needs `curl`, `gh`, `git`, `gpg`, `jq`). |
| II. One CI secret | Pass. No new secret. |
| III. Nothing private in logs | Pass. Upstream values print only after validation, with `%q`. |
| IV. Simplicity | One workflow, four scripts. |
| V. Tests | Pass, see Tests. |
| VI. Public repo | Pass. Only the public namespace appears. |
| VII. Lean | `build` runs on every pull request (an empty selection costs about 30 seconds). A no-change day is one short job. |

### Constitution amendment, 1.4.0 to 1.5.0 (MINOR), one narrow change

Add to the Principle I exception: job `check` of `.github/workflows/feiyi-versions.yml` runs without a job container; it holds no secret but `github.token` with `contents`, `pull-requests` and `actions` write, runs only from `main` on a schedule or manual start, and has no pull request trigger.

Add to Development Workflow: auto-merge stays off, except on the pull request from `bot/feiyi-versions` that the checker opens, which changes only `docker-images/feiyi/versions.env` and `docker-images/feiyi/tags`. An image folder may carry a `tags` file that opts it into extra published tags.

## Design decisions

**D1. Checker workflow.** `on: schedule: cron '37 3 * * *'`, `workflow_dispatch`. `permissions: contents: write, pull-requests: write, actions: write`. `concurrency: {group: feiyi-versions, cancel-in-progress: false}`. One job `check`, `ubuntu-24.04`, `timeout-minutes: 90`. Steps: checkout of `main` (`persist-credentials: false`, `fetch-depth: 1`), `gh auth setup-git`, then in order `feiyi-backstop.sh`, `feiyi-resolve.sh`, `feiyi-propose.sh`. Steps pass `GH_TOKEN: ${{ github.token }}`, `REPO`, `OWNER`, `AUTOMERGE: ${{ vars.FEIYI_AUTOMERGE }}` through `env:`.

**D2. Backstop (`feiyi-backstop.sh`).** Read `docker-images/feiyi/tags` from `main`. For each tag but `latest`, `HEAD` the manifest on `registry-1.docker.io` with an anonymous pull token (`auth.docker.io`), accepting the OCI index and Docker manifest-list types. All present: done. One missing: look for `docker-images.yml` runs with `event=workflow_dispatch`, `branch=main`, created in the last 36 hours. A run queued or running: do nothing. A completed one: the earlier dispatch did not fix it, so dispatch again and exit red at the end of the script. None: dispatch (`image=feiyi`, ref `main`). A failed dispatch exits red. The other steps still run (the script records its status and the step is `continue-on-error`, the job fails at its last step). Covers every pin because the `feiyi-<12>` tag encodes the feiyi hash and the readable tag the two CLI versions. Chosen over a registry-label read: three `curl` calls, no pull.

**D3. Resolution (`feiyi-resolve.sh`).**
- Claude Code: from the npm document take versions matching `^[0-9]+\.[0-9]+\.[0-9]+$` whose `time` is at least 72 hours before now and which are not older than the pin (`sort -V`), newest first, at most 5. For the first one: fetch `manifest.json` and `manifest.json.sig` (404 skips to the next candidate; any other failure aborts). In a fresh `GNUPGHOME` import the key from the URL, require that its primary fingerprint equals the pinned one, run `gpg --verify` with `--status-fd` and require a `VALIDSIG` carrying that fingerprint, require manifest `version` equal to the candidate, take the `linux-x64-musl` checksum (64 hex). The binary hash is the manifest's; the Dockerfile's `ADD --checksum` verifies it at build.
- Codex: first page (30) of releases; keep `prerelease == false`, `draft == false`; any such tag not matching `^rust-v[0-9]+\.[0-9]+\.[0-9]+$` aborts; `published_at` at least 72 hours old; newest not older than the pin; hash from the asset `digest` (`sha256:` + 64 hex, else abort).
- feiyi: `.sha256` file must be one line `<64 hex>  feiyi-x86_64-linux-musl`; download the binary and require the same hash (cross-check, no cooldown).
- Never downgrade: if no candidate is at least as new as the pin, the pin stays (not an error).
- Output: a candidate `versions.env` and `tags` in `$OUT`, written only after every value passed `feiyi-pins.sh`; `changed=true|false` to `GITHUB_OUTPUT`; a change table in the step summary. Time and network calls sit in small functions (`now`, `fetch_text`, `fetch_json`, `fetch_hash`) that tests replace.

**D4. Proposal (`feiyi-propose.sh`).** Runs only when `changed=true`. Branch `bot/feiyi-versions` is rebuilt from `main` each time: `git switch -C`, copy both files, `git diff --name-only main` must list exactly those two paths (AC-016) else abort, commit as `github-actions[bot]`, `git push --force` of that one ref (the checker owns it). Skip the push when the tree equals the remote branch. Then `gh pr list --head` for an open PR: create (`--assignee "$OWNER"`, title `feiyi: bump pins`, body the change table, which holds validated values only) or reuse. If `$AUTOMERGE == true`, `gh pr merge --auto --squash`. Dispatch `ci.yml` and `docker-images.yml -f image=feiyi` on the branch, unless both `test` and `build` check runs already exist on the head SHA. With auto-merge on, poll `gh pr view --json state` every 60 seconds up to 60 minutes; on `MERGED` dispatch `docker-images.yml -f image=feiyi` on `main`; on `CLOSED` or timeout log it and end green (the next daily run's backstop covers it). The owner who set `FEIYI_AUTOMERGE` unset gets bump PRs and merges by hand; the backstop then publishes within a day.

**D5. Tags and inputs (`image-inputs.sh <name>`).** `build` calls it per image. It validates `versions.env` (generic grammar, FR-002) and `tags` (FR-004), prints `arg KEY=VALUE` and `tag <value>` lines, exit 1 on any error. No templating. `build` appends `name=tag` lines to `tags.txt` in the artifact. `publish` reads `tags.txt` as data, re-validates each tag, and after the verified `sha-<12>` push compares `git ls-remote https://github.com/$GITHUB_REPOSITORY refs/heads/main` with `GITHUB_SHA`; equal: tags, pushes and digest-compares each; different: skips them and says so in the summary. Publish text contains no literal `latest`.

**D6. Dockerfile.** `FROM alpine:3.23` inline in each stage (Dependabot bumps it); no `# syntax=` line. Stages: `codex` (`ADD --checksum=sha256:${CODEX_SHA256}` of the tarball, `tar`, `install`), `tools` (gh and jadx, hand-pinned `ARG` with hash defaults, `ADD --checksum`, extract). Final stage layers, least to most volatile: `apk add`; COPY from `tools`; the `lowprio` and claude/codex wrapper scripts; `entrypoint.sh` and `configure-codex-provider.sh`; `ADD --checksum` feiyi binary (`--chmod=755`); COPY codex from its stage; `ADD --checksum` Claude binary last. No `/out`, no `mv`. `ARG` for the five keys without defaults and without `:?` tricks (an unset checksum makes `ADD` fail). Add `DISABLE_UPDATES=1` to `ENV`. amd64 only. Everything else as in the source Dockerfile. If the runner's BuildKit rejects `ADD --checksum`, fall back to a `curl` stage with `sha256sum -c` (R4).

**D7. Smoke (`smoke.sh <image>`).** Reads `versions.env`. Each `docker run` has `--rm --network none --read-only --tmpfs /tmp --tmpfs /home/paseo --entrypoint <path>`. Checks: `claude --version` starts with the pin, `codex --version` ends with it, `sha256sum` of `/usr/local/bin/feiyi` equals the pin, `feiyi --help` exits 0 with output, both scripts executable and pass `sh -n`. Never starts the daemon. Each failure prints `smoke: <what>`.

**D8. Build summary.** After the build loop, `df -h /` goes to `$GITHUB_STEP_SUMMARY`.

## Files

| File | Change |
|---|---|
| `docker-images/feiyi/Dockerfile` | D6, moved from `infrastructure-tools/builder-tools/feiyi/`. |
| `docker-images/feiyi/versions.env`, `tags` | New; seed values re-resolved on the day, with the 72-hour rule. |
| `docker-images/feiyi/smoke.sh` | New, D7. |
| `docker-images/feiyi/entrypoint.sh`, `configure-codex-provider.sh` | Copied unchanged. |
| `docker-images/feiyi/README.md` | Copied, trimmed: what it is, env vars, pins, tags, amd64 only. Drops compose and `.platforms` files; nothing uses them. |
| `docker-images/feiyi/.dockerignore` | `README.md`, `smoke.sh`, `versions.env`, `tags`. |
| `scripts/ci/image-inputs.sh` | New, 755, D5. |
| `scripts/ci/feiyi-pins.sh` | New. Sourced. The strict grammar for `versions.env` and `tags`, `validate_pins` and `validate_tags_file`. |
| `scripts/ci/feiyi-resolve.sh`, `feiyi-propose.sh`, `feiyi-backstop.sh` | New, 755, D2 to D4. |
| `scripts/ci/detect-images.sh` | Add `scripts/ci/image-inputs.sh` to the select-all list (next to `detect-images.sh`). |
| `.github/workflows/feiyi-versions.yml` | New, D1. |
| `.github/workflows/ci.yml` | Add `workflow_dispatch:` only. |
| `.github/workflows/docker-images.yml` | `pull_request` loses `paths:`; `push` paths gain `scripts/ci/image-inputs.sh`; `build` calls `image-inputs.sh`, writes `tags.txt` on `main`, adds the `df -h` line; `publish` pushes extra tags (D5) and inspects them anonymously. |
| `tests/image-inputs.sh`, `tests/feiyi-resolve.sh`, `tests/feiyi-propose.sh` | New. |
| `tests/repo.sh`, `tests/detect-images.sh` | Rules below; a row for the new select-all entry. |
| `.specify/memory/constitution.md` | The amendment. |
| `README.md`, `CLAUDE.md` | Image, checker, owner steps, runbook. |

Not touched: `infrastructure-tools`, `scripts/vm/`, `docker-images/gh-runner/`, `.github/dependabot.yml` (`/docker-images/*` already covers `feiyi`).

## Data contracts

`versions.env`: the five lines of FR-002 in order. `tags` for feiyi: three lines, in order `latest`, `claude-<CLAUDE_CODE_VERSION>-codex-<CODEX_VERSION>`, `feiyi-<first 12 hex of FEIYI_SHA256>`. `feiyi-pins.sh` also checks that the readable and `feiyi-` lines agree with `versions.env`. `tags.txt` in the artifact: `<image>=<tag>` lines, parsed with `IFS== read -r`.

## Tests

| Test | Rows |
|---|---|
| `tests/image-inputs.sh` | no files (no output, 0); valid; bad key; bad value (space, `;`, `$`, backtick, newline); duplicate; no final newline; CRLF; tags: `sha-`, `SHA-`, `smoke`, `/`, `:`, space, empty line, duplicate, 6 lines, 129 characters, no final newline. |
| `tests/feiyi-resolve.sh` | stubbed `now` and fetch functions: unchanged; one changed; a version 20 hours old skipped for one 100 hours old; all too young keeps the pin; every candidate older than the pin keeps it; Codex prerelease skipped; bad stable tag aborts; empty or garbage answer; first candidate manifest 404 falls to the next; signature failure; wrong key fingerprint; manifest `version` mismatch; missing platform; feiyi `.sha256` malformed or mismatching the download; candidate file order and bytes exact; value escaping in error text. |
| `tests/feiyi-propose.sh` | stub `gh` and `git`: new branch and PR; existing PR; stale branch with no PR; diff with a third path aborts before push; auto-merge only when `AUTOMERGE=true`; dispatch skipped when checks exist; poll merged, closed, timeout (short interval). Backstop rows: all tags present; one missing, no earlier dispatch; one missing, dispatch queued; one missing, completed dispatch (red); dispatch failure (red). |
| `tests/repo.sh` | `feiyi-versions.yml`: one daily cron at a non-round minute, `workflow_dispatch`, no `pull_request*`, `permissions` exactly the three, no `secrets.`, no `environment`, `timeout-minutes`, checkout `persist-credentials: false`, no `${{` in `run:`. `ci.yml` has `workflow_dispatch`. `docker-images.yml`: no `paths:` under `pull_request`; `push` keeps it; calls `image-inputs.sh`; publish has no literal `latest`, reads `tags.txt`, extra-tag loop after the `sha-` verification and behind the `ls-remote` check; `tags.txt` written only on `main`; `df -h` present. Feiyi folder: five keys; smoke has `--network none` and `--entrypoint`, no `feiyi` call except `--help`; Dockerfile has no `| bash`, no `FROM alpine:${`, no default on the five keys, a checksum on each download. Update the 006 fixtures that hard-code the `pull_request` paths. |
| `tests/public.sh` | Covers the new folder. |

| AC | Test |
|---|---|
| 001, 005, 006 | `image-inputs.sh` rows; `repo.sh` Dockerfile and publish rules; the PR build |
| 002 | `repo.sh` smoke rules; run live by `build` |
| 003, 004, 021 | `repo.sh` publish rules; first publish after merge |
| 007 to 013, 016 | `feiyi-resolve.sh`, `feiyi-propose.sh` |
| 014, 015 | `feiyi-propose.sh` backstop and poll rows; live on first change |
| 017 | T001 live |
| 018, 019 | ruleset (owner); live on the first bump |
| 020 | `repo.sh` `workflow_dispatch` rule |

### Invariants qa turns into property tests

1. A key, value or tag accepted by `image-inputs.sh` contains none of `$`, backtick, quote, space, `;`, `/`, newline.
2. `feiyi-pins.sh` accepts a `versions.env` only with exactly five lines, each key once, in order.
3. `feiyi-resolve.sh` never writes a version below the pin and never one younger than 72 hours (Claude Code, Codex), for any clock and any release set.
4. The tags pushed for an image without `tags` are exactly `{sha-<12>}`.
5. `feiyi-propose.sh` pushes only when the diff against `main` is exactly the two files.
6. No tag line accepted starts with `sha-` in any case.
7. `feiyi-versions.yml` has no secret other than `github.token` and no `${{` inside `run:`.
8. One dilu-runner digest across `ci.yml` and `docker-images.yml` (unchanged rule).

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| backstop: registry | token or HEAD fails (not 404) | exit code | red, rest continues | row |
| backstop: dispatch | API error or missing `actions: write` | `gh` exit | red | row |
| resolve: fetch | host down, HTML page, empty | `--fail`, regexes, `--max-time` | run fails, nothing written | rows |
| resolve: signature | key fingerprint or `VALIDSIG` differs, version mismatch | gpg status | run fails | rows |
| resolve: feiyi mid-upload | `.sha256` and binary disagree | cross-check | run fails | row |
| propose: stray path | tree differs from `main` elsewhere | `git diff --name-only` | abort before push | row |
| propose: auto-merge | setting off | `gh` exit | red naming the setting | row |
| propose: checks not attached | dispatched runs do not satisfy required checks | T001, first bump | owner merges by hand; fallback appendix | live |
| build: bad pin | checksum mismatch, URL gone | `ADD --checksum` | build red, PR stays open | PR CI |
| build: new version breaks smoke | version mismatch, crash | smoke | red, PR stays open | PR CI |
| publish: head moved | newer push to `main` | `ls-remote` | `sha-<12>` only, summary says so | `repo.sh` text |
| publish: extra tag | push fails, digest differs | exit and compare | image marked failed | `repo.sh` text |
| poll: merge never happens | red checks, no approval path | 60-minute timeout | ends green, backstop next day | row |
| schedule disabled | 60 days idle | monthly `gh workflow list --all` | owner re-enables | doc |

## Pre-mortem: it shipped and broke

1. **Auto-merge merged a red or unchecked bump.** Prevented by: the owner step order (required checks first, then the setting, then `FEIYI_AUTOMERGE`); T001 proves the checks bind to the dispatched runs; the checker enables auto-merge only on its own PR.
2. **A compromised upstream release shipped to `:latest`.** Prevented by: the 72-hour cooldown, the Claude manifest signature, the Codex API digest, the fixed hosts in the Dockerfile. Residual R10.
3. **Merged but never published (no push run after a `GITHUB_TOKEN` merge).** Prevented by: the in-run poll and dispatch, and the daily backstop with a red run on the second miss.
4. **`latest` moved backwards.** Prevented by: extra tags only while `GITHUB_SHA` is the head of `main`.
5. **Garbage in `versions.env` or `tags` reached a shell.** Prevented by: strict grammar in the checker, generic grammar in `build`, `publish` re-validation, `ADD` and build args instead of sourcing, `%q` in errors, every `${X}` quoted.

## Security assessment

- No secret exists in the checker. The token lives one run, scoped to this repository, and cannot write `.github/workflows` (no `workflows` permission), so a hijacked step cannot edit CI. It can push branches and dispatch workflows; the ruleset still protects `main`.
- A bot pull request is written only by the checker, from `main`, as exactly two files. Human pull requests keep normal review and the same required checks.
- Pins reach the Dockerfile only as validated build arguments; every URL host is fixed in the Dockerfile.
- Author is no longer a trust signal (H1, H2 gone with the guard). H3 narrowed by the cooldown. H4 is the owner step order. M5: `curl --proto '=https' --max-redirs 5`, quoting, `GH_TOKEN` from `github.token`. L1: the tag rules. L3: upstream values print only after validation and escaped (my reading of L3; the review text was not in the brief).
- Residual: anyone with write access can push to `bot/feiyi-versions`; the checker rewrites the branch on its next run, and the same person could open a pull request of their own anyway.

## Devops assessment

- Hosted runner, `ubuntu-24.04`, about 14 GB free. The image is large (JRE, radare2, tshark, Claude binary); `docker save` doubles it and the one-day artifact is over 1 GB. The `df -h` line shows the margin; if it shrinks, free preinstalled tools first.
- Alpine 3.23 is supported; Dependabot bumps the `FROM`.
- Layer order puts Claude last, so a Claude-only bump rebuilds one layer. No registry cache by constitution.
- Silent publish failure after a `GITHUB_TOKEN` merge: closed by the poll and the backstop.
- The job is container-less, holds the runner up to 90 minutes only when auto-merge waits for a merge. Public repository, no cost.
- `gh workflow disable` pauses it. Scheduled workflows stop after 60 idle days.

## Complexity Tracking

| Added | Why | Simpler option rejected |
|---|---|---|
| Container-less `check` job | dilu-runner has no `curl`, `gh`, `git`, `gpg` | Growing every job's image |
| Scripts in `scripts/ci` | Testable offline in dilu-runner | Inline steps |
| Third tag `feiyi-<12>` | One check covers a feiyi-only bump | A label read through the registry |

## Edge cases (feiyi-edge-cases)

- **Inputs**: empty, truncated, HTML or oversized upstream answers: regex and `--fail` on every value, `--max-filesize` on JSON; duplicate keys, CRLF, Unicode, NUL, over-long tags: rejected by the grammar; first run: seed equals upstream, nothing changes.
- **State**: crash after the push and before the PR: next run reuses the branch, creates the PR; crash before dispatch: next run finds no `test`/`build` on the head and dispatches; auto-merge enabling is idempotent; the bump is idempotent (same candidate, same tree, no push).
- **Time and concurrency**: the concurrency group queues runs; every network call has `--max-time`; the 72-hour test uses one `now` per run; a clock skew of minutes is harmless; two upstream releases in a day collapse into one PR; the poll has a ceiling.
- **Resources**: disk is covered by `df -h`; one bot branch, deleted on merge by the owner's setting; no run-log growth beyond one short run a day.
- **Permissions**: `GITHUB_TOKEN` scopes only; checker code runs from `main`; PR code runs only in `build` with no secret.
- **UI**: none. The summary lists the change table, tags and digests.

## Rollout and rollback

Rollout follows the quickstart owner steps in order:

1. T001 live test; if it fails, stop and switch to the appendix.
2. Merge 006, rebase 007, merge 007. The push run publishes the tags. Confirm anonymous inspects.
3. Owner steps (quickstart): allow Actions to create and approve PRs; confirm the ruleset (0 approvals, no up-to-date requirement, no signed-commit requirement); after `test` and `build` have each reported once, add them as required checks; then enable "Allow auto-merge"; then set `FEIYI_AUTOMERGE=true`.
4. Dispatch the checker once and watch the first bump end to end.

Until `FEIYI_AUTOMERGE` is set, the checker opens bump PRs, dispatches their checks and publishes through the backstop only after a manual merge.

Rollback: `gh workflow disable feiyi-versions.yml`; or set `FEIYI_AUTOMERGE` to anything else; or revert 007 (published tags stay). A bad image: Claude and Codex URLs are immutable, so reverting the `versions.env` and `tags` change republishes the old one; or run `docker buildx imagetools create -t docker.io/sudtanj/feiyi:latest docker.io/sudtanj/feiyi@<previous digest>` with the owner's login.

## Open risks

- **R1** `latest` races: the old publisher and out-of-order 007 runs. The head-of-`main` rule covers 007 only. Retire the old publisher.
- **R2** Dispatched runs on a branch satisfying required checks: proven by T001, otherwise the appendix.
- **R3** `gh pr merge --auto` by `GITHUB_TOKEN` merging: proven by T001.
- **R4** `ADD --checksum` unsupported by the runner's BuildKit, or the Claude binary failing when run without its installer: the smoke test decides; fallbacks are a `curl` stage and `claude install` from the checksummed binary.
- **R5** GitHub disables schedules after 60 idle days: monthly `gh workflow list --all` for `disabled_inactivity`.
- **R6** The signing key fingerprint and `gpg --verify` flow are unverified on the planning machine.
- **R7** Codex hashes come from the API digest, same trust as the release.
- **R8** A new Claude Code version can be unstable; the PR goes red and waits.
- **R9** Image size and the one-day artifact over 1 GB.
- **R10** A compromised Claude Code or Codex release that nobody catches within 72 hours still auto-ships to `:latest`. feiyi has no cooldown: a bad push to the owner's own release ships on the next run.

## Appendix: fallback if T001 fails

Use a GitHub App installed on this repository (contents and pull-requests write, no `workflows`), its id and key in a second Bitwarden project read through an environment `feiyi-checker`, minting a one-hour token for the push and pull request so `pull_request` runs start. Do not ship the earlier author-based guard exemption: the security review (H1, H2) showed a stolen key then merges arbitrary code. Re-plan the guard before building it. A fine-grained PAT is the cheaper alternative. Both need a new security review.
