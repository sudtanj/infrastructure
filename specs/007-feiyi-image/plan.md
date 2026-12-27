# Implementation Plan: The feiyi image, built from pinned versions and bumped daily

**Branch**: `007-feiyi-image` | **Date**: 2026-12-27 | **Spec**: [spec.md](./spec.md)

## Summary

`docker-images/feiyi/` joins the 006 pipeline. Its pins live in `versions.env`; its extra tags live in `tags`. One new workflow, `feiyi-versions.yml`, runs daily from `main` with `GITHUB_TOKEN` only. It (a) publishes when `main` has no image for its tags, (b) resolves the newest Claude Code and Codex that are at least 72 hours old plus the current feiyi, each on its own, and (c) on a change pushes `bot/feiyi-versions`, opens a pull request assigned to the owner, dispatches `ci.yml` and `docker-images.yml` on the branch so `test`, `build` and `scope` attach to the head, and enables auto-merge. The next daily backstop publishes after the merge.

Assumes 006 is merged first.

## Architecture decision

**Chosen**: no App, no PAT, no guard. A merge or push by `GITHUB_TOKEN` starts no workflow, so the checker starts every run it needs with `workflow_dispatch` (allowed by `actions: write`). Required checks are matched by name and commit SHA, so dispatched runs on the branch head satisfy them (proven live first, T001). Post-merge publish is the daily backstop alone: no in-run poll.

| Alternative | Why not |
|---|---|
| GitHub App token plus `pull_request_target` guard and author exemption | Security review H1/H2: a stolen App key plus the exemption merges arbitrary code. Two more secrets, a second Bitwarden project, an environment and a 40-line JWT script. Kept as the fallback appendix. |
| Fine-grained PAT | Tied to the owner, expires, bot PR looks human. |
| Commit straight to `main` | Ruleset requires a pull request, no bypass. |
| Build and publish inside the checker, no PR | Skips the ruleset and the pre-merge smoke test. |
| Renovate / Dependabot custom managers | Cannot read a Claude manifest checksum or a feiyi `.sha256`. |
| No cooldown for feiyi | Applied after review (security M2): 72 hours from the later of the release `published_at` and the asset `updated_at`. Residual: the owner overwrites old assets of the rolling release, so a held-back pin can stop building until the checker adopts the new hash. |
| `latest` for every image | Out-of-order pushes move it backwards. Opt-in per image by `tags`. |
| Poll for the merge and dispatch the publish | Holds a runner up to 60 minutes for a case the backstop already covers. |

## Verified upstream sources (read-only, 2026-12-27)

| Dependency | Source | Seen |
|---|---|---|
| Claude Code | npm `https://registry.npmjs.org/@anthropic-ai/claude-code`, `time["<v>"]` (publish time) | `2.1.358` at 2026-12-24T03:45Z |
| | `https://downloads.claude.ai/claude-code-releases/<v>/manifest.json` (+ `.sig`), `platforms["linux-x64-musl"].checksum`; binary at `.../<v>/linux-x64-musl/claude`; key at `https://downloads.claude.ai/keys/claude-code.asc` | manifest has `version`, `manifestSignatureEnforcement: flag` |
| Codex | `gh api repos/openai/codex/releases?per_page=100`, `tag_name`, `prerelease`, `published_at`, asset `codex-x86_64-unknown-linux-musl.tar.gz` field `digest` | `rust-v0.180.0`, 2026-12-23T01:47Z, `sha256:5e71d014...a008` |
| feiyi | `https://github.com/sudtanj/feiyi/releases/download/latest/feiyi-x86_64-linux-musl(.sha256)`, 4.5 MB | rolling release |

Pinned signing-key fingerprint: `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE`. The planning machine has no `gpg`: the key fingerprint and the signature check are unverified until the first live run (see Wrappers).

`feiyi --help`: in `src/main.rs`, `main` handles `help`, `--help`, `-h` (prints, returns) before `Config::load`, any listener or any file creation. So smoke runs `feiyi --help`.

`DISABLE_UPDATES`: listed in the Claude Code environment-variable reference (read 2026-12-27): "Set to `1` to block all updates including manual `claude update` and `claude install`; stricter than `DISABLE_AUTOUPDATER`". The Dockerfile sets `DISABLE_UPDATES=1`.

feiyi attestations: `gh api repos/sudtanj/feiyi/attestations/<digest>` for the current x86_64 asset digest returns 404. The releases carry no build attestation today. Accepted risk R11; owner step "protect the feiyi release pipeline" in the quickstart. If the owner later adds attestations, `io_hash` gains `gh attestation verify` (one line in the wrapper).

Alpine 3.23 (the user's pick) carries every package the Dockerfile installs (`openjdk17-jre-headless`, `radare2`, `tshark`, `docker-cli`, `docker-cli-compose`, `su-exec`, `tini`, `ripgrep`, `xxd`, `jq`, `unzip`, `git`, checked in the 3.23 main and community indexes).

## Constitution Check

| Gate | Result |
|---|---|
| I. dilu-runner by digest | Exception, amended: job `check` of `feiyi-versions.yml` runs without a container (needs `curl`, `gh`, `git`, `gpg`, `jq`). Job `scope` of `ci.yml` runs on a bare hosted runner (dilu-runner has no `git`). |
| II. One CI secret | Pass. No new secret. |
| III. Nothing private in logs | Pass. Upstream values print only after validation, with `%q`. |
| IV. Simplicity | One workflow, four scripts plus one wrapper file. |
| V. Tests | Pass, see Tests. |
| VI. Public repo | Pass. Only the public namespace appears. |
| VII. Lean | `build` runs on every pull request (an empty selection costs about 30 seconds). A no-change day is one short job. |

### Constitution amendment, 1.4.0 to 1.5.0 (MINOR), one narrow change

Add to the Principle I exception: job `check` of `.github/workflows/feiyi-versions.yml` runs without a job container; it holds no secret but `github.token` with `contents`, `pull-requests` and `actions` write, runs only from `main` on a schedule or manual start, and has no pull request trigger. Job `scope` of `.github/workflows/ci.yml` runs on a bare `ubuntu-24.04` hosted runner with `permissions: contents: read` and no secret, because it needs `git` and a full history that dilu-runner lacks. The 002 FR-021 rule is amended: `workflow_dispatch` is allowed beside `vm-setup` only when that job's `if:` excludes dispatch (D10).

Add to Development Workflow: auto-merge stays off, except on the pull request from `bot/feiyi-versions` that the checker opens, which changes only `docker-images/feiyi/versions.env` and `docker-images/feiyi/tags`. An image folder may carry a `tags` file that opts it into extra published tags.

## Wrappers: how the tests run inside dilu-runner

dilu-runner has bash builtins only: no `jq`, `sort`, `date`, `sha256sum`, `gpg`, `curl`, `git`, `gh`. Every external tool therefore sits in `scripts/ci/feiyi-io.sh`, a file of small functions that the scripts source and the tests replace. The scripts themselves use only builtins: `[[ =~ ]]`, `read`, parameter expansion, `$(( ))`, `printf '%(%s)T' -1`.

| Wrapper | Prints | Notes |
|---|---|---|
| `io_now` | epoch seconds | `printf '%(%s)T' -1`; the only clock; called once per run |
| `io_npm_versions` | lines `<x.y.z> <epoch>` | `curl` of the npm document, `--max-filesize 64M`; `jq` keeps `x.y.z` keys and converts the `time` value with `fromdateiso8601` |
| `io_codex_releases` | lines `<tag> <prerelease 0/1> <epoch> <sha256 hex or ->` | `gh api repos/openai/codex/releases?per_page=100`; `jq` drops drafts |
| `io_claude_manifest <v>` | one line `<version> <64 hex>` | fetches manifest, `.sig`, key (each `--max-filesize 1M`); `gpg` in a fresh `GNUPGHOME`; `sig_status_ok` (in `feiyi-pins.sh`) needs a `GOODSIG` line, no `EXPKEYSIG`, `EXPSIG`, `REVKEYSIG`, `ERRSIG` or `BADSIG` line, and the `VALIDSIG` primary-key fingerprint (its last field) equal to the pin; the imported primary fingerprint must equal it too; exit 4 when the manifest answers 404, other failure exit 1 |
| `io_feiyi_sha` | one line `<64 hex> <name>` | the `.sha256` asset, `--max-filesize 1M` |
| `io_feiyi_release` | epoch seconds | `gh api repos/sudtanj/feiyi/releases/tags/latest`; `jq` takes the later of `published_at` and the `updated_at` of the feiyi assets |
| `io_registry_digest <tag>` | `sha256:<64 hex>` | the same anonymous `HEAD` as `io_registry_status`, reading `Docker-Content-Digest`; exit 4 on 404 |
| `io_hash <url>` | 64 hex | downloads to a temp file, `--max-filesize 64M`, `sha256sum`, removes the file |
| `io_registry_status <tag>` | HTTP status | anonymous pull token from `auth.docker.io`, `HEAD` with `Accept` of `application/vnd.docker.distribution.manifest.v2+json`, `application/vnd.docker.distribution.manifest.list.v2+json`, `application/vnd.oci.image.manifest.v1+json`, `application/vnd.oci.image.index.v1+json` |
| `io_gh_*`, `io_git_*` | normalised lines | one function per `gh` or `git` call of the propose and backstop scripts (list in D4, D2); `jq` runs inside them |

Every `curl` in the wrapper file carries `--proto '=https' --proto-redir '=https' --max-redirs 5 --fail --max-time N --max-filesize N`, with the cap above the real size (npm document 64M; manifest, signature, key, `.sha256` and token 1M; the 4.5 MB binary 64M). `Authorization` reaches only `api.github.com`, and only through `gh`. `GH_TOKEN` is set only on the workflow steps that run a script calling `gh`.

The wrappers are proven only by the first live run (the manual run on `main`, quickstart step 9). Tests prove everything around them. A wrapper bug shows up there as a red run with nothing changed.

## Design decisions

**D1. Checker workflow.** `on: schedule: cron '37 3 * * *'`, `workflow_dispatch`. `permissions: {}` at workflow level; job `check` holds `contents: write, pull-requests: write, actions: write`. The resolve step keeps `GH_TOKEN` because `gh` refuses API calls without a token, and unauthenticated calls from shared runner addresses are rate limited. `concurrency: {group: feiyi-versions, cancel-in-progress: false}`. One job `check`, `ubuntu-24.04`, `if: github.ref == 'refs/heads/main'`, `timeout-minutes: 20`. Steps: checkout of `main` (`persist-credentials: false`, `fetch-depth: 1`), `gh auth setup-git`, then in order `feiyi-backstop.sh`, `feiyi-resolve.sh`, `feiyi-propose.sh`. `GH_TOKEN: ${{ github.token }}` is set in `env:` of the steps that call `gh` (all three, and `gh auth setup-git`); `REPO`, `OWNER`, `AUTOMERGE: ${{ vars.FEIYI_AUTOMERGE }}` likewise. The job fails at its last step if an earlier script recorded a failure.

**D2. Backstop (`feiyi-backstop.sh`).** Read `docker-images/feiyi/tags` from `main`. For each tag but `latest`, `io_registry_status`. 200: present. 404: missing. Any other status or a wrapper failure: record red, carry on. All present: done. One missing: read `io_gh_runs` (workflow `docker-images.yml`, branch `main`, events `workflow_dispatch` and `push`, last 36 hours; lines `<event> <status> <created epoch>`). Any run queued or in progress: do nothing. Else a completed `workflow_dispatch` run in the window: the earlier dispatch did not fix it, so dispatch again and record red. Else dispatch (`image=feiyi`, ref `main`). A failed dispatch records red. The later scripts still run; the final step fails the job. The `feiyi-<12>` tag encodes the feiyi hash and the readable tag the two CLI versions, so three `HEAD` calls cover every pin. After a bump merge the pins are unpublished until this step dispatches, so the run is red once or twice a day until the publish lands (runbook). Added after review: when every non-`latest` tag is present, the digest of `latest` (`io_registry_digest`) must equal the digest of the readable tag, else `latest` counts as missing (the extra tags are pushed one by one, so a failed `latest` push leaves it stale). A completed dispatch run counts as a failed earlier attempt only when its `head_sha` equals the head of `main` (`io_git_head_sha`), so bumps on consecutive days do not turn the run red; `io_gh_runs` lines carry that SHA as a fourth field.

**D3. Resolution (`feiyi-resolve.sh`).** Each dependency resolves in its own function. A failure there logs `::error::`, keeps that pin in the candidate files, sets `failed=1` and moves on; the others still propose; the script exits red after writing outputs.
- Claude Code: `io_npm_versions` lines whose version matches `^[0-9]+\.[0-9]+\.[0-9]+$` (re-checked in bash), epoch at most `now - 72h`, version not older than the pin (compare split fields with `$(( ))`), picked newest first, at most 5. Per candidate: `io_claude_manifest`; exit 4 goes to the next candidate, any other failure fails the dependency. Require manifest `version` equal to the candidate and 64 hex.
- Codex: `io_codex_releases`. Keep `prerelease == 0`. A tag not starting with `rust-v` is skipped with `::warning::`. A `rust-v` tag not matching `^rust-v[0-9]+\.[0-9]+\.[0-9]+$` fails the dependency. `epoch` at most `now - 72h`; newest not older than the pin; digest 64 hex, else fail.
- feiyi: `io_feiyi_sha` must be `<64 hex> feiyi-x86_64-linux-musl`; `io_hash` of the binary must equal it. A hash that differs from the pin is adopted only when `io_feiyi_release` is at most `now - 72h`, else the pin stays (not an error).
- When the newest eligible Claude Code versions (up to 5) all answer 404 for their manifest, the pin stays and the run prints a `::warning::`.
- Never downgrade: no candidate at least as new as the pin keeps the pin (not an error).
- Output: candidate `versions.env` and `tags` in `$OUT`, written only after every value passed `feiyi-pins.sh`; `changed=true|false` to `GITHUB_OUTPUT`; a change table in the step summary.

**D4. Proposal (`feiyi-propose.sh`).** Runs only when `changed=true`. `io_git_remote_sha` prints the SHA of `refs/heads/bot/feiyi-versions` on the remote, or nothing.
1. Build: `git switch -C bot/feiyi-versions` from `main`, copy both files, `git diff --name-only main` must list exactly those two paths (AC-015) else abort; commit as `github-actions[bot]`; `SHA=$(git rev-parse HEAD)`. Skip the push when the tree equals the remote branch; then set `SHA` to the remote branch SHA from `io_git_remote_sha`, so the D4.2 `headRefOid` check matches the existing PR on every rerun with an unmerged bump. Push with `--force-with-lease=bot/feiyi-versions:<sha from io_git_remote_sha, or empty if absent>` and the explicit refspec `HEAD:refs/heads/bot/feiyi-versions`.
2. Find the PR: `io_gh_pr_list` wraps `gh pr list --head bot/feiyi-versions --state open --json number,isCrossRepository,author,headRefOid` and prints `<number> <cross 0/1> <author login> <headRefOid>`. Accept a line only when `number` matches `^[0-9]+$`, `cross` is 0, the author is the Actions bot (`app/github-actions`), and `headRefOid == SHA`. Lines that fail are ignored with a `::warning::` (a cross-repository PR with the same head name never gets auto-merge). If no line is accepted, create the PR (`--assignee "$OWNER"`, title `feiyi: bump pins`, body the change table of validated values) and read the list again, up to 3 times 5 seconds apart; still none: red. More than one accepted line: red.
3. `io_gh_pr_files <n>` must list exactly the two paths, else red and no auto-merge.
4. Ruleset: `io_gh_required_checks` (wraps `gh api repos/$REPO/rules/branches/main`) prints `<context> <integration_id or ->` per required status check. The script always reads and logs it. Pass means `test`, `build` and `scope` each appear with integration id `15368` (the GitHub Actions app). A name with another id, or with no id, does not count: this is the chosen rule, name-only matching is not accepted. Auto-merge, only when `AUTOMERGE == true`: on pass run `gh pr merge <n> --auto --squash --match-head-commit "$SHA"`; on fail skip auto-merge, name the missing checks, end red. The script does not rely on `--match-head-commit` to stop a later commit (see R12). If the rules API turns out not to return the id, the first live read shows it (quickstart step 11) and this rule changes to name-only matching as a recorded accepted risk before auto-merge is enabled.
5. Dispatch: `io_gh_check_runs "$SHA"` prints `<name> <status> <conclusion>`. For each of `test`, `build`, `scope`: satisfied when a run is `queued`, `in_progress` or `completed success`. If all three are satisfied, skip. Otherwise dispatch `ci.yml` and `docker-images.yml -f image=feiyi` on the branch. A failed or cancelled run on the same SHA therefore dispatches again; a later success stops it.
6. End. The owner who left `FEIYI_AUTOMERGE` unset gets bump PRs and merges by hand; the backstop publishes within a day.

**D5. Tags and inputs (`image-inputs.sh <name>`).** `build` calls it per image. It validates `versions.env` (generic grammar, FR-002) and `tags` (FR-004), prints `arg KEY=VALUE` and `tag <value>` lines, exit 1 on any error. No templating. `build` appends `name=tag` lines to `tags.txt` in the artifact. `publish` reads `tags.txt` as data, re-validates each tag, and after the verified `sha-<12>` push compares `git ls-remote https://github.com/$GITHUB_REPOSITORY refs/heads/main` with `GITHUB_SHA`; equal: tags, pushes and digest-compares each; different or `ls-remote` failed: skips them and says so in the summary. Publish text contains no literal `latest`. The rule can skip the extra tags of a bump after a concurrent docs merge; the backstop repairs it the next day.

**D6. Dockerfile.** `FROM alpine:3.23` inline in each stage (Dependabot bumps it); no `# syntax=` line. Stages: `codex` (`ADD --checksum=sha256:${CODEX_SHA256}` of the tarball, `tar`, `install`), `tools` (gh and jadx, hand-pinned `ARG` with hash defaults, `ADD --checksum`, extract). Final stage layers, least to most volatile: `apk add`; COPY from `tools`; the `lowprio` and claude/codex wrapper scripts; `entrypoint.sh` and `configure-codex-provider.sh`; `ADD --checksum --chmod=755` feiyi binary; COPY codex from its stage; `ADD --checksum --chmod=755` Claude binary last. No `/out`, no `mv`. `ARG` for the five keys without defaults and without `:?` tricks (an unset checksum makes `ADD` fail). `ENV DISABLE_UPDATES=1`. amd64 only. Everything else as in the source Dockerfile. If the runner's BuildKit rejects `ADD --checksum`, fall back to a `curl` stage with `sha256sum -c` (R4).

**D7. Smoke (`smoke.sh <image>`).** Reads `versions.env`. Each `docker run` has `--rm --network none --read-only --tmpfs /tmp --tmpfs /home/paseo --entrypoint <path>`. Checks: `claude` exists and is executable (`test -x`), `claude --version` starts with the pin, `codex --version` ends with it, `sha256sum` of `/usr/local/bin/feiyi` equals the pin, `feiyi --help` exits 0 with output, both scripts executable and pass `sh -n`. Never starts the daemon. Each failure prints `smoke: <what>`.

**D8. Build summary.** After the build loop, `df -h /` goes to `$GITHUB_STEP_SUMMARY`.

**D9. `scope` job in `ci.yml`.** Inline YAML, no repository script. `runs-on: ubuntu-24.04`, no `container:`, `permissions: contents: read`, no secret, no `GH_TOKEN`. dilu-runner has no `git`, so the job cannot use it. Checkout with `fetch-depth: 0`, `persist-credentials: false`. One step with `HEAD_REF: ${{ github.head_ref || github.ref_name }}` in `env:`. When `$HEAD_REF` is `bot/feiyi-versions`: `git diff --name-only origin/main...HEAD` must equal exactly `docker-images/feiyi/tags` and `docker-images/feiyi/versions.env` (two lines, sorted by git), else exit 1. Any other ref: exit 0. The diff command and the allowed-file list stay inline. The job runs on `pull_request` and `workflow_dispatch`. It runs from the pull request's own workflow file, so a change to `ci.yml` can weaken it (R12). The `repo.sh` rules need an exemption for this one job (D10).

**D10. Amendments to `tests/repo.sh` (002 FR-021 and the one-digest rules).** Both are explicit amendments, not silent weakening; T013 edits the rules and their mutation rows, T017 records the first in the constitution text.
- *FR-021 (rule at `tests/repo.sh:572`, today "a workflow holding `vm-setup` must not have `workflow_dispatch`")* becomes: `workflow_dispatch` is allowed in a workflow holding `vm-setup` only if the `vm-setup` job's `if:` excludes dispatch events. `ci.yml` holds `vm-setup` and gains `workflow_dispatch` (T014); its `if:` is `(github.event_name == 'push' || github.event_name == 'schedule') && github.ref == 'refs/heads/main'`, which excludes dispatch. The guard rules at `tests/repo.sh:828-834` already pin that `if:` text. The mutation row near `:854` ("workflow_dispatch next to vm-setup" must fail) changes: with the guard intact it must pass; add a row where `workflow_dispatch` is present and the guard admits dispatch (the `:834` mutation of the guard to `workflow_dispatch`) and must fail.
- *One dilu-runner digest* (rules at `tests/repo.sh:455`, `:539`, `:616`: every job pins a digest-pinned dilu-runner image; all digests equal) get an exemption for the job named `scope` in `ci.yml` only: that job may have no `container:` and no dilu-runner image. Any other job without one still fails. Mutation rows: `scope` without a container passes; `build` or another job without a container fails; a second no-container job in `ci.yml` fails; `scope` in another workflow fails.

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
| `scripts/ci/feiyi-pins.sh` | New. Sourced. The strict grammar for `versions.env` and `tags`, `validate_pins` and `validate_tags_file`, and the version comparison in bash arithmetic. |
| `scripts/ci/feiyi-io.sh` | New. Sourced. The wrappers, the only place with `curl`, `gh`, `git`, `gpg`, `jq`, `sha256sum`. |
| `scripts/ci/feiyi-resolve.sh`, `feiyi-propose.sh`, `feiyi-backstop.sh` | New, 755, D2 to D4. |
| `scripts/ci/detect-images.sh` | Add `scripts/ci/image-inputs.sh` to the select-all list (next to `detect-images.sh`). |
| `.github/workflows/feiyi-versions.yml` | New, D1. |
| `.github/workflows/ci.yml` | Add `workflow_dispatch:` and the `scope` job (D9, bare hosted runner, `contents: read`). |
| `.github/workflows/docker-images.yml` | `pull_request` loses `paths:`; `push` paths gain `scripts/ci/image-inputs.sh`; `build` calls `image-inputs.sh`, writes `tags.txt` on `main`, adds the `df -h` line; `publish` pushes extra tags (D5) and inspects them anonymously. |
| `tests/image-inputs.sh`, `tests/feiyi-resolve.sh`, `tests/feiyi-propose.sh` | New. |
| `tests/repo.sh`, `tests/detect-images.sh` | D10 amendments (FR-021 dispatch rule, `scope` digest exemption) with their mutation rows; the new rules below; a row for the new select-all entry. |
| `.specify/memory/constitution.md` | The amendment. |
| `README.md`, `CLAUDE.md` | Image, checker, owner steps, runbook. |

Not touched: `infrastructure-tools`, `scripts/vm/`, `docker-images/gh-runner/`, `.github/dependabot.yml` (`/docker-images/*` already covers `feiyi`).

## Data contracts

`versions.env`: the five lines of FR-002 in order. `tags` for feiyi: three lines, in order `latest`, `claude-<CLAUDE_CODE_VERSION>-codex-<CODEX_VERSION>`, `feiyi-<first 12 hex of FEIYI_SHA256>`. `feiyi-pins.sh` also checks that the readable and `feiyi-` lines agree with `versions.env`. `tags.txt` in the artifact: `<image>=<tag>` lines, parsed with `IFS== read -r`. Wrapper outputs: the table under Wrappers; fields split on single spaces, each re-validated by regex in the caller.

## Tests

Tests replace the wrapper functions with stubs that print canned lines and record their calls. No test needs a network or an external tool.

| Test | Rows |
|---|---|
| `tests/image-inputs.sh` | no files (no output, 0); valid; bad key; bad value (space, `;`, `$`, backtick, newline); duplicate; no final newline; CRLF; tags: `sha-`, `SHA-`, `smoke`, `/`, `:`, space, empty line, duplicate, 6 lines, 129 characters, no final newline. |
| `tests/feiyi-resolve.sh` | stubbed `io_now` and wrappers: unchanged; one changed; a version 20 hours old skipped for one 100 hours old; all too young keeps the pin; every candidate older than the pin keeps it; version compare across `2.1.9` vs `2.1.10` and `1.99.0` vs `2.0.0`; Codex prerelease skipped; stable non-`rust-v` tag skipped with a warning; malformed `rust-v` tag fails Codex only; 100-line Codex answer; empty or garbage wrapper output; first candidate manifest exit 4 falls to the next; manifest wrapper failure; manifest `version` mismatch; missing checksum; feiyi `.sha256` malformed or mismatching the hash; one dependency fails, the others still change, exit red; candidate file order and bytes exact; value escaping in error text. |
| `tests/feiyi-propose.sh` | stubbed wrappers: new branch and PR; rerun with an unmerged bump (tree equals the remote branch, `SHA` taken from `io_git_remote_sha`, existing PR accepted, no red); existing accepted PR; stale branch with no PR; diff with a third path aborts before push; push uses lease and the explicit refspec; PR list with a cross-repository PR of the same head name ignored (no merge call); wrong author ignored; `headRefOid` not the pushed SHA ignored; number not `^[0-9]+$` rejected; file list of three paths refused; two accepted lines red; PR not visible after create retries then red; auto-merge only when `AUTOMERGE=true`; merge call carries `--match-head-commit`; ruleset lacks `scope` (or `test`, or `build`), or lists one with another integration id or none: no auto-merge, red; ruleset read and logged even with `AUTOMERGE` unset, no merge call; dispatch skipped when all three checks queued, running or green; dispatch for one failed; dispatch for one cancelled; red-then-green same SHA (dispatch, then skip). Backstop rows: all tags present; one missing, no run; one missing, push run queued (no dispatch); one missing, dispatch running (no dispatch); one missing, completed dispatch (dispatch and red); registry 404 vs 500 (500 red, no dispatch of a missing tag); the `Accept` list names the four manifest types (checked on the wrapper text); dispatch failure (red). |
| `tests/repo.sh` | `feiyi-versions.yml`: one daily cron at a non-round minute, `workflow_dispatch`, no `pull_request*`, `permissions` exactly the three, no `secrets.`, no `environment`, `timeout-minutes`, `if: github.ref == 'refs/heads/main'` on the job, checkout `persist-credentials: false`, no `${{` in `run:`, `GH_TOKEN` absent from any step that does not call `gh`. `ci.yml`: `workflow_dispatch`, a `scope` job. `feiyi-io.sh` and every other script: each `curl` has `--proto '=https'`, `--proto-redir '=https'`, `--max-redirs`, `--fail`, `--max-time`, `--max-filesize`; no `Authorization` header outside `gh`. `docker-images.yml`: no `paths:` under `pull_request`; `push` keeps it; calls `image-inputs.sh`; publish has no literal `latest`, reads `tags.txt`, extra-tag loop after the `sha-` verification and behind the `ls-remote` check; `tags.txt` written only on `main`; `df -h` present. Feiyi folder: five keys; smoke has `--network none` and `--entrypoint`, `test -x` on claude, no `feiyi` call except `--help`; Dockerfile has no `| bash`, no `FROM alpine:${`, no default on the five keys, a checksum on each download, `--chmod=755` on the feiyi and Claude `ADD`, `DISABLE_UPDATES`. Update the 006 fixtures that hard-code the `pull_request` paths.  D10: `workflow_dispatch` in a workflow with `vm-setup` passes only when the job `if:` excludes dispatch; `scope` (and only `scope` in `ci.yml`) may lack a dilu-runner container; `scope` has `runs-on: ubuntu-24.04`, `permissions: contents: read`, no `secrets.`, no `container:`. |
| `tests/public.sh` | Covers the new folder. |

| AC | Test |
|---|---|
| 001, 005, 006 | `image-inputs.sh` rows; `repo.sh` Dockerfile and publish rules; the PR build |
| 002 | `repo.sh` smoke rules; run live by `build` |
| 003, 004, 023 | `repo.sh` publish rules; first publish after merge |
| 007 to 013, 015 | `feiyi-resolve.sh`, `feiyi-propose.sh` |
| 014 | `feiyi-propose.sh` backstop rows; live on first change |
| 016 | T001 live |
| 017, 018 | ruleset (owner); live on the first bump |
| 019, 021 | `feiyi-propose.sh` rows |
| 020 | `repo.sh` `scope` rule; live on the first bump |
| 022 | `repo.sh` `workflow_dispatch` rule |

### Invariants qa turns into property tests

1. A key, value or tag accepted by `image-inputs.sh` contains none of `$`, backtick, quote, space, `;`, `/`, newline.
2. `feiyi-pins.sh` accepts a `versions.env` only with exactly five lines, each key once, in order.
3. `feiyi-resolve.sh` never writes a version below the pin and never one younger than 72 hours (Claude Code, Codex), for any clock and any release set.
4. The tags pushed for an image without `tags` are exactly `{sha-<12>}`.
5. `feiyi-propose.sh` pushes only when the diff against `main` is exactly the two files, and calls `merge --auto` only for a PR with number `^[0-9]+$`, same repository, Actions bot author, `headRefOid` equal to the pushed SHA and exactly the two files.
6. No tag line accepted starts with `sha-` in any case.
7. `feiyi-versions.yml` has no secret other than `github.token` and no `${{` inside `run:`.
8. One dilu-runner digest across `ci.yml` and `docker-images.yml` (unchanged rule).
9. The dispatch decision is a function of check status only: any of `test`, `build`, `scope` not queued, running or green on the head means dispatch; all three means skip.
10. Every `curl` string in `scripts/ci` carries the six hardening flags.
11. One dependency's failure never changes another dependency's pin in the candidate files.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| backstop: registry | token or HEAD fails (not 404) | status or exit code | red, rest continues | row |
| backstop: dispatch | API error or missing `actions: write` | `gh` exit | red | row |
| resolve: fetch | host down, HTML page, empty, oversized | `--fail`, `--max-filesize`, regexes, `--max-time` | that dependency keeps its pin, run ends red | rows |
| resolve: signature | key fingerprint or `VALIDSIG` differs, version mismatch | gpg status in `io_claude_manifest` | that dependency keeps its pin, red | rows |
| resolve: feiyi mid-upload | `.sha256` and binary disagree | cross-check | feiyi keeps its pin, red | row |
| resolve: wrapper bug | `jq` filter or `gpg` flag wrong on the real runner | first live run | red, nothing changed | live (quickstart step 9) |
| propose: stray path | tree differs from `main` elsewhere | `git diff --name-only` | abort before push | row |
| propose: lease lost | someone pushed the bot branch meanwhile | push rejected | red, next run retries | row |
| propose: foreign PR | cross-repo, other author, other head SHA | `io_gh_pr_list` fields | ignored, no merge | rows |
| propose: ruleset lacks checks | `test`, `build` or `scope` not required | `io_gh_required_checks` | no auto-merge, red | row |
| propose: auto-merge | setting off | `gh` exit | red naming the setting | row |
| propose: checks not attached | dispatched runs do not satisfy required checks | T001, first bump | owner merges by hand; fallback appendix | live |
| propose: failed run on head | red `test` or `build` | check run status | dispatched again once per daily run | row |
| build: bad pin | checksum mismatch, URL gone | `ADD --checksum` | build red, PR stays open | PR CI |
| build: new version breaks smoke | version mismatch, crash, claude not executable | smoke | red, PR stays open | PR CI |
| scope: stray path on bot branch | diff not exactly two paths | `scope` job | red, cannot merge | live |
| publish: head moved | newer push to `main`, `ls-remote` failure | `ls-remote` | `sha-<12>` only, summary says so, backstop repairs | `repo.sh` text |
| publish: extra tag | push fails, digest differs | exit and compare | image marked failed | `repo.sh` text |
| merge without push run | `GITHUB_TOKEN` merge starts nothing | none by design | backstop publishes within a day | rows |
| schedule disabled | 60 days idle | monthly `gh workflow list --all` | owner re-enables | doc |

## Pre-mortem: it shipped and broke

1. **Auto-merge merged a red, unchecked or foreign bump.** Prevented by: the owner step order (required checks first, then the setting, then `FEIYI_AUTOMERGE`); the checker reading the ruleset and refusing without `test`, `build`, `scope` from the Actions app (AC-021); the PR identity checks at enable time (AC-019); `scope` (AC-020); T001 proves the checks bind to dispatched runs and records what a later commit does to an armed PR. A push to the bot branch after arming rests on R12.
2. **A compromised upstream release shipped to `:latest`.** Prevented by: the 72-hour cooldown, the Claude manifest signature, the Codex API digest, the fixed hosts in the Dockerfile. Residual R10, and R11 for feiyi.
3. **Merged but never published (no push run after a `GITHUB_TOKEN` merge).** Prevented by: the daily backstop, which counts queued and running push and dispatch runs before it dispatches and goes red on a second miss. Residual: up to a day of delay, SC-001 states 5 days.
4. **`latest` moved backwards.** Prevented by: extra tags only while `GITHUB_SHA` is the head of `main`; a failed `ls-remote` skips them.
5. **Garbage in `versions.env` or `tags` reached a shell, or a wrapper silently broke on the real runner.** Prevented by: strict grammar in the checker, generic grammar in `build`, `publish` re-validation, `ADD` and build args instead of sourcing, `%q` in errors, every `${X}` quoted. A wrapper bug is caught by the first manual run on `main` with `FEIYI_AUTOMERGE` unset, before any merge can happen unattended.

## Security assessment

Recorded from the lead's re-check, with the plan's answer to each finding.

- **H-1 (high)**: a same-named bot branch from a fork, or another author, could be picked up by `gh pr list`. D4.2 and D4.3: the list is read with `isCrossRepository`, `author`, `headRefOid`; only a same-repository PR by the Actions bot with the exact pushed SHA, a numeric id and exactly two files is eligible, at enable time. AC-019. `--match-head-commit` is passed but not relied on.
- **M-1**: the bump PR touching other paths. D9 `scope`, required check. AC-020.
- **M-2**: auto-merge before the ruleset binds. D4.4 reads the ruleset first. AC-021.
- **M-3**: feiyi's rolling release has no attestation (checked read-only, 404). Accepted risk R11 plus the owner step to protect the release pipeline.
- **M-4**: fork workflows and token defaults. Owner steps: require approval for all outside collaborators, default workflow token read-only, human diff review of `.github/`, `tests/`, `scripts/ci/` before any manual merge.
- **L-1**: `curl` hardening and `GH_TOKEN` scoping, enforced by a `repo.sh` rule (Wrappers).
- **L-2**: `if: github.ref == 'refs/heads/main'` on the job (D1).
- **L-3**: re-dispatch only when no queued, running or green run exists; `--force-with-lease` with an explicit refspec (D4.1, D4.5).
- **L-4**: a failed `ls-remote` counts as different (D5).
- No secret exists in the checker. The token lives one run, scoped to this repository, and cannot write `.github/workflows` (no `workflows` permission). It can push branches and dispatch workflows; the ruleset still protects `main`.
- Pins reach the Dockerfile only as validated build arguments; every URL host is fixed in the Dockerfile.
- Residual: anyone with write access can push to `bot/feiyi-versions`. The lease makes the checker's next push fail red instead of overwriting unseen work. Security re-check passed with R12 as the stated residual.

## Devops assessment

- Hosted runner, `ubuntu-24.04`, about 14 GB free. The image is large (JRE, radare2, tshark, Claude binary); `docker save` doubles it and the one-day artifact is over 1 GB. The `df -h` line shows the margin; if it shrinks, free preinstalled tools first.
- Alpine 3.23 is supported; Dependabot bumps the `FROM`.
- Layer order puts Claude last, so a Claude-only bump rebuilds one layer. No registry cache by constitution.
- Silent publish failure after a `GITHUB_TOKEN` merge: closed by the backstop, red until the publish lands.
- The checker job is container-less, 20-minute ceiling, a few seconds on a quiet day. Public repository, no cost.
- `gh workflow disable` pauses it. Scheduled workflows stop after 60 idle days.

## Complexity Tracking

| Added | Why | Simpler option rejected |
|---|---|---|
| Container-less `check` job | dilu-runner has no `curl`, `gh`, `git`, `gpg` | Growing every job's image |
| Scripts in `scripts/ci`, tools in one wrapper file | Logic testable offline in dilu-runner with builtins only | Inline steps; `jq` in tests |
| Third tag `feiyi-<12>` | One check covers a feiyi-only bump | A label read through the registry |
| `scope` job | Auto-merge needs a check no bump can bypass by path | Trusting the file-list check alone |

## Edge cases (feiyi-edge-cases)

- **Inputs**: empty, truncated, HTML or oversized upstream answers: regex, `--fail` and `--max-filesize` on every fetch; duplicate keys, CRLF, Unicode, NUL, over-long tags: rejected by the grammar; first run: seed equals upstream, nothing changes; Codex releases beyond page one: `per_page=100`, non-`rust-v` tags skipped.
- **State**: crash after the push and before the PR: next run reuses the branch, creates the PR; crash before dispatch: next run finds no satisfied checks on the head and dispatches; a failed run on a head is dispatched again, a running or green one is not; auto-merge enabling is idempotent; the bump is idempotent (same candidate, same tree, no push); a stale bot branch with no PR is pushed anew under a lease.
- **Time and concurrency**: the concurrency group queues runs; every network call has `--max-time`; the 72-hour test uses one `io_now` per run; a clock skew of minutes is harmless; two upstream releases in a day collapse into one PR; backstop and a push run overlapping are counted, not double-dispatched; no poll, no long wait.
- **Resources**: disk is covered by `df -h`; one bot branch, deleted on merge by the owner's setting; one short run a day; `--max-filesize` bounds every download.
- **Permissions**: `GITHUB_TOKEN` scopes only; job gated to `main`; checker code runs from `main`; PR code runs only in `build` with no secret; fork workflow approval and read-only default token are owner steps.
- **UI**: none. The summary lists the change table, tags and digests.

## Rollout and rollback

Rollout follows the quickstart owner steps in order:

1. T001 live test; if it fails, stop and switch to the appendix.
2. Merge 006, rebase 007. Owner settings: Actions may create PRs; ruleset 0 approvals, no signed-commit or up-to-date requirement; approval for outside collaborators; default token read-only; protect the feiyi release pipeline.
3. Merge 007. The push run publishes the tags. Confirm anonymous inspects.
4. First manual checker run on `main` with `FEIYI_AUTOMERGE` unset: the live proof of the wrappers (`gpg`, fetches).
5. Throwaway downgrade bump (still unset): checks report once, then add `test`, `build`, `scope` as required checks, rerun the checker (skip path, ruleset read) and read the log. Only then enable "Allow auto-merge", then set `FEIYI_AUTOMERGE=true`.

Until `FEIYI_AUTOMERGE` is set, the checker opens bump PRs, dispatches their checks and publishes through the backstop after a manual merge.

Rollback: `gh workflow disable feiyi-versions.yml`; or set `FEIYI_AUTOMERGE` to anything else; or revert 007 (published tags stay). A bad image: Claude and Codex URLs are immutable, so reverting the `versions.env` and `tags` change republishes the old one; or run `docker buildx imagetools create -t docker.io/sudtanj/feiyi:latest docker.io/sudtanj/feiyi@<previous digest>` with the owner's login.

## Open risks

- **R1** `latest` races: the old publisher and out-of-order 007 runs. The head-of-`main` rule covers 007 only. Retire the old publisher.
- **R2** Dispatched runs on a branch satisfying required checks: proven by T001, otherwise the appendix.
- **R3** `gh pr merge --auto` by `GITHUB_TOKEN` merging: proven by T001.
- **R4** `ADD --checksum` unsupported by the runner's BuildKit, or the Claude binary failing when run without its installer: the first task checks `ADD --checksum` on a `build`-only PR; the smoke test decides the rest; fallbacks are a `curl` stage and `claude install` from the checksummed binary.
- **R5** GitHub disables schedules after 60 idle days: monthly `gh workflow list --all` for `disabled_inactivity`.
- **R6** The signing key fingerprint, `gpg --verify` flow and every wrapper are unverified until the first live run.
- **R7** Codex hashes come from the API digest, same trust as the release.
- **R8** A new Claude Code version can be unstable; the PR goes red and waits.
- **R9** Image size and the one-day artifact over 1 GB.
- **R10** A compromised Claude Code or Codex release that nobody catches within 72 hours still auto-ships to `:latest`.
- **R11** feiyi has no attestation: a bad push to the owner's own release ships once it is 72 hours old (the same cooldown as the CLIs, counted from the later of the release and asset update times). The hash cross-check only proves the two assets agree.
- **R13** The Codex hash is the digest GitHub reports for the release asset, so it vouches for nothing the release itself does not: the 72-hour cooldown is the only control (security L2).
- **R12** A commit pushed to `bot/feiyi-versions` after auto-merge is armed (by anyone with write access, possibly also editing `ci.yml` to weaken `scope`) is not stopped by the checker: the identity and two-file checks run once, at enable time, and `--match-head-commit` is not relied on. The control is trust in the people who hold write access. The diff review in the quickstart is an owner rule, not a control. T001 records whether a second commit on an armed PR still merges; if it does, R12 stays as written, if GitHub disarms it, that result is noted here.

## Appendix: fallback if T001 fails

Use a GitHub App installed on this repository (contents and pull-requests write, no `workflows`), its id and key in a second Bitwarden project read through an environment `feiyi-checker`, minting a one-hour token for the push and pull request so `pull_request` runs start. Do not ship the earlier author-based guard exemption: the security review (H1, H2) showed a stolen key then merges arbitrary code. Re-plan the guard before building it. A fine-grained PAT is the cheaper alternative. Both need a new security review.
