# Feature Specification: The feiyi image, built from pinned versions and bumped daily

**Feature Branch**: `007-feiyi-image`

**Created**: 2026-12-27

**Status**: Draft. Builds on `006-docker-images` (merge it first).

**Input**: "Move the feiyi Docker image publish here with the newest Claude Code and Codex CLI versions. It should also run a checker periodically and publish a new image version when a dependency has an update."

## Who and why

The owner publishes `docker.io/sudtanj/feiyi` from another repository today. Its Dockerfile asks for `latest` of Claude Code, Codex and the feiyi daemon at build time, so the image changes only when someone triggers a build, and nothing records which versions went into it. The owner wants the image under the 006 pipeline, every version written in the repository, and a daily check that proposes bumps and ships them without a manual step.

Decisions the owner already made, treated as fixed:

- Folder `docker-images/feiyi/`, repository `docker.io/sudtanj/feiyi`.
- Pins live in `docker-images/feiyi/versions.env`. The tags live in `docker-images/feiyi/tags`, one literal tag per line. Both are rewritten by the checker. Other images keep `sha-<12>` only.
- A daily checker, running with `GITHUB_TOKEN` only (no GitHub App, no second Bitwarden project, no guard workflow), opens a bot pull request, starts its checks by `workflow_dispatch`, and enables auto-merge.
- Cooldown: Claude Code and Codex releases are adopted only when at least 72 hours old. The feiyi release waits 72 hours too, counted from the later of its `published_at` and the `updated_at` of its binary and `.sha256` assets.
- gh and jadx stay hand-pinned in the Dockerfile.
- `infrastructure-tools` is not touched. Both repositories may push `sudtanj/feiyi:latest` until the owner retires the old publisher (R1).

How it works is in [plan.md](./plan.md).

## User Scenarios & Testing *(mandatory)*

### User Story 1 - The feiyi image publishes from this repository (Priority: P1)

The owner merges 007. `feiyi` is built from pinned versions, smoke-tested offline, and pushed as `sha-<12>` plus every tag in its `tags` file.

**Independent Test**: the smoke script against a built image; text checks on the workflow, the Dockerfile and the tag file; the first publish after merge.

**Acceptance Scenarios**:

1. **AC-001** **Given** `versions.env`, **When** `feiyi` is built, **Then** the build arguments come from that file and no pinned version is read from anywhere else.
2. **AC-002** **Given** a built image, **When** `smoke.sh` runs with `--network none`, the entrypoint bypassed and no credential, **Then** `claude --version` and `codex --version` print the pinned versions, the `feiyi` binary hashes to the pinned value, and `feiyi --help` exits 0 and prints text (the source handles `--help` before it loads config or starts any listener, checked 2026-12-27).
3. **AC-003** **Given** a push to `main` that selects `feiyi` and passes, **When** publish ends and `GITHUB_SHA` is still the head of `main`, **Then** `sha-<12>` and every tag of the `tags` file resolve to one digest, and an anonymous inspect of each passes.
4. **AC-004** **Given** an image folder without `tags` (every image but `feiyi`), **When** publish runs, **Then** it pushes `sha-<12>` only.
5. **AC-005** **Given** a pin whose binary no longer matches its recorded SHA-256, **When** the image builds, **Then** the build fails.
6. **AC-006** **Given** a `tags` file with an invalid line (bad characters, `sha-` prefix in any case, reserved name, duplicate, more than 5 lines, no final newline), **When** the image builds, **Then** that image fails. **Given** `GITHUB_SHA` is no longer the head of `main` at publish, **Then** only `sha-<12>` is pushed and the summary says why.

---

### User Story 2 - A daily check turns new upstream releases into a published image (Priority: P1)

Each day a workflow resolves the newest eligible Claude Code and Codex and the current feiyi, each on its own. If a pin changes, it opens one bot pull request, runs the checks on it, and enables auto-merge. A second part of the same run notices when `main` has no published image for its pins and publishes it. That backstop is the only publish path after a merge.

**Independent Test**: run the resolver and the proposer against stubbed wrapper functions (plan D3).

**Acceptance Scenarios**:

1. **AC-007** **Given** upstream equals `versions.env`, **When** the checker runs, **Then** it opens nothing and exits green.
2. **AC-008** **Given** one eligible version is newer, **When** the checker runs, **Then** exactly one pull request exists from `bot/feiyi-versions`, assigned to the repository owner, changing only `versions.env` and `tags`; `test`, `build` and `scope` were dispatched on its head; auto-merge is enabled when the repository variable `FEIYI_AUTOMERGE` is `true`.
3. **AC-009** **Given** a bot pull request is open and the answer differs, **When** the checker runs, **Then** it rewrites that branch, dispatches the checks on the new head, and opens no second pull request. **Given** the head is unchanged, **Then** it dispatches only when one of the three checks has no run on that head that is queued, in progress or successful (a failed or cancelled run is dispatched again).
4. **AC-010** **Given** Claude Code `X` published 20 hours ago and `W` published 100 hours ago, **When** the checker resolves, **Then** it picks `W` (the newest at least 72 hours old and not older than the pin). Codex follows the same rule on `published_at`.
5. **AC-011** **Given** Codex has a newer prerelease, **Then** the checker picks the newest stable one. Of the latest 100 releases, a stable tag that does not start with `rust-v` is skipped with a `::warning`; a `rust-v` tag that does not match `rust-v<x>.<y>.<z>` aborts that dependency.
6. **AC-012** **Given** for one dependency an empty or malformed answer, a manifest signature that fails, a signing key whose fingerprint differs from the pin, a manifest whose `version` differs from the requested one, or a hash that does not match its companion, **When** the checker runs, **Then** that dependency keeps its pin, the other dependencies still propose, and the run ends red.
7. **AC-013** **Given** every eligible version is older than the pin, **Then** the pin stays; the checker never downgrades.
8. **AC-014** **Given** a tag of `tags` is missing on Docker Hub (a registry answer of 404; any other non-2xx answer is an error and ends the run red), **When** the checker runs and no `docker-images.yml` run on `main` is queued or in progress (dispatch or push), **Then** it dispatches `docker-images.yml` with `image=feiyi` on `main`. **Given** it was already missing and a dispatched run from the last 36 hours has completed, **Then** the run also ends red.
9. **AC-015** **Given** the checker's working tree after writing, **When** it differs from `main` in any path but `docker-images/feiyi/versions.env` and `docker-images/feiyi/tags`, **Then** the checker aborts before it pushes.

---

### User Story 3 - Auto-merge is limited to the checker's bump (Priority: P1)

The repository is public and `main` is protected by a ruleset. Auto-merge is enabled only by the checker, only on its own pull request, only after `test`, `build` and `scope` are required checks.

**Acceptance Scenarios**:

1. **AC-016** **Given** the live test of task T001 (a dispatched run on a branch), **Then** `test` and `build` reported by `workflow_dispatch` runs satisfy the required checks of that pull request and `GITHUB_TOKEN` auto-merge merges it. If not, the fallback appendix of the plan replaces the design.
2. **AC-017** **Given** a bot pull request with a red `build`, `test` or `scope`, **Then** it does not merge.
3. **AC-018** **Given** a human or Dependabot pull request, **Then** it follows the normal review and the same required checks; the checker never enables auto-merge on it.
4. **AC-019** **Given** an open pull request with the head name `bot/feiyi-versions` that is cross-repository, authored by anyone but the Actions bot, or whose head SHA is not the one the checker just pushed, or whose file list is not exactly the two paths, **Then** the checker ignores it for merging and never enables auto-merge on it. The merge passes `--match-head-commit`, but these checks run once, at enable time (plan R12).
5. **AC-020** **Given** a pull request from `bot/feiyi-versions`, **When** `scope` runs, **Then** it fails unless the diff against `main` is exactly the two paths; on any other branch it passes.
6. **AC-021** **Given** the ruleset does not list `test`, `build` and `scope` as required status checks from the GitHub Actions app (integration id 15368), **Then** the checker does not enable auto-merge and ends red naming the missing check.

---

### User Story 4 - The owner can force a check or a rebuild (Priority: P2)

1. **AC-022** **Given** a manual checker run, **Then** it behaves as a scheduled run.
2. **AC-023** **Given** a manual image run naming `feiyi` on `main`, **Then** every tag moves to the new digest.

---

### Edge Cases

- **feiyi rolls between the bot PR build and the merge build**: the pinned hash no longer matches, the build on `main` or in the dispatched publish fails closed, and the next daily run bumps again (AC-005).
- **Claude Code or Codex release is pulled upstream**: the URL for an old pin is immutable, so old pins keep building. A withdrawn newest version is never selected again once the registry drops it; a pin newer than every candidate stays (AC-013).
- **A new version breaks the smoke test**: the pull request stays red and open; the next run rewrites it. The assignee gets GitHub's notifications; there is no stale alarm.
- **The merge by `GITHUB_TOKEN` fires no `push` run**: the daily backstop publishes within a day. While the pins on `main` are unpublished, the backstop run is red each day until the publish lands.
- **The repository is idle for 60 days**: GitHub disables scheduled workflows. Merged bumps count as activity. The runbook has a monthly `gh workflow list --all` check for `disabled_inactivity`.
- **The bot branch exists with no open pull request**: the checker pushes it anew from `main` with `--force-with-lease` and opens a pull request.
- **Two publishes finish out of order**: extra tags are pushed only when `GITHUB_SHA` is the head of `main`, so `latest` cannot move backwards. A failed `ls-remote` counts as "different". After a concurrent docs merge this rule may skip the extra tags of a bump; the backstop repairs it the next day.
- **Alpine 3.23 reaches end of life**: Dependabot bumps the `FROM` line.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: `docker-images/feiyi/` MUST hold `Dockerfile`, `entrypoint.sh`, `configure-codex-provider.sh`, `README.md`, `versions.env`, `tags`, `smoke.sh` and `.dockerignore`, and no secret or real identifier.
- **FR-002**: `versions.env` MUST hold exactly the keys `CLAUDE_CODE_VERSION`, `CLAUDE_CODE_SHA256`, `CODEX_VERSION`, `CODEX_SHA256`, `FEIYI_SHA256`, in that order, each once, versions `x.y.z`, hashes 64 lowercase hex, `\n` line ends, final newline, nothing else. The checker validates this before writing; the build validates the generic form (key `^[A-Z][A-Z0-9_]*$`, value `^[A-Za-z0-9._-]+$`, no duplicate, final newline) and passes each line as `--build-arg`.
- **FR-003**: The Dockerfile MUST NOT give a default to a `versions.env` key, MUST fetch each binary from a fixed official host over HTTPS with a SHA-256 check (`ADD --checksum` or `sha256sum -c`), MUST NOT pipe a remote script to a shell, MUST use only the validated build arguments (never source or execute the file), and MUST quote every `${X}` in shell.
- **FR-004**: `tags` is opt-in per image: at most 5 lines, one tag per line, each `^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$`, no duplicate, not starting with `sha-` in any case, not `smoke`, final newline, no templating. `build` validates it and copies it into the artifact; `publish` treats it as data, re-validates, and pushes the tags after the verified `sha-<12>` push only while `GITHUB_SHA` is the head of `main`. No `tags` file means `sha-<12>` only. The feiyi file holds `latest`, `claude-<v>-codex-<v>` and `feiyi-<first 12 of FEIYI_SHA256>`.
- **FR-005**: `smoke.sh` MUST run every container with `--network none` and the entrypoint bypassed, with no credential, and MUST NOT run `feiyi` except with `--help`.
- **FR-006**: `feiyi-versions.yml` MUST run once a day at a non-round minute and by `workflow_dispatch`, with `permissions: {}` at workflow level, exactly `contents: write`, `pull-requests: write`, `actions: write` on job `check`, and no secret other than `github.token`. Its job MUST carry `if: github.ref == 'refs/heads/main'`, set `GH_TOKEN` only on steps that call `gh`, have no `pull_request*` trigger and no `${{` in a `run:` block.
- **FR-007**: Resolution MUST follow the plan (D3): Claude Code from the npm `time` map with a signature-verified `manifest.json` from `downloads.claude.ai`; Codex from the GitHub releases API; feiyi from its `.sha256` cross-checked by hashing the download. Each dependency resolves on its own. Cooldown 72 hours for Claude Code and Codex. Never downgrade. Every `curl` uses `--proto '=https' --proto-redir '=https' --max-redirs 5 --fail --max-time N --max-filesize N`; `Authorization` goes only to `api.github.com`, through `gh`.
- **FR-008**: The checker MUST open or update the one pull request from `bot/feiyi-versions` assigned to the repository owner, dispatch `docker-images.yml` (`image=feiyi`) and `ci.yml` on that branch, and enable squash auto-merge with `--match-head-commit` only when `vars.FEIYI_AUTOMERGE` is `true`, the pull request passes the identity checks of AC-019 and the ruleset requires `test`, `build` and `scope` (AC-021).
- **FR-009**: `ci.yml` MUST gain a `workflow_dispatch` trigger and a `scope` job (AC-020, inline YAML, no repository script; it runs on a bare `ubuntu-24.04` hosted runner with `permissions: contents: read`, no container and no secret, because dilu-runner has no `git`). The `pull_request` trigger of `docker-images.yml` MUST drop its `paths:` filter so `build` reports on every pull request; the `push` filter stays and gains `scripts/ci/image-inputs.sh`.
- **FR-010**: The checker MUST check the published tags of `main` against Docker Hub with a `HEAD` that accepts the Docker manifest, manifest list, OCI manifest and OCI index types, and dispatch the publish when one is missing (AC-014).
- **FR-011**: `build` MUST write a `df -h` line to the step summary.
- **FR-012**: `README.md` and `CLAUDE.md` MUST describe the image, the checker, the owner steps and the runbook. The constitution MUST be amended to 1.5.0 as in the plan. `infrastructure-tools` MUST stay unchanged.
- **FR-013**: This feature amends two 002/006 rules in `tests/repo.sh`, explicitly (plan D10): 002 FR-021 becomes "`workflow_dispatch` is allowed in a workflow holding `vm-setup` only if the `vm-setup` job's `if:` excludes dispatch events", and the one-dilu-runner-digest rules exempt the job `scope` of `ci.yml`, and only it. The constitution names both.

### Key Entities

- **Pin**: one line of `versions.env`.
- **Bot pull request**: the one open pull request from `bot/feiyi-versions`, written only by the checker from `main`.
- **Cooldown**: the minimum age, 72 hours, of a Claude Code or Codex release before the checker adopts it.

## Success Criteria *(mandatory)*

- **SC-001**: A new stable Claude Code or Codex release reaches `sudtanj/feiyi:latest` within 5 days (72 hours of cooldown, the next daily run that opens the pull request, and the backstop run after the merge), with no manual step, when checks are green.
- **SC-002**: From the repository alone, anyone can name every pinned version of a `sha-<12>` image: `versions.env` at that commit.
- **SC-003**: No bot pull request merges with a changed path outside `docker-images/feiyi/versions.env` and `docker-images/feiyi/tags`.
- **SC-004**: The checker holds no secret; the Docker Hub token appears zero times in any log.
- **SC-005**: A day with no upstream change costs one short run and no pull request.

## Assumptions

- Owner setup is in [quickstart.md](./quickstart.md), in that order.
- Upstream releases are public and downloadable without a token.
- Only `linux/amd64` is built (noted in the image README). Arm is out of scope.
- Dependabot keeps watching the Alpine `FROM` line and the actions; its pull requests are not auto-merged.
- Out of scope: tracking gh and jadx, a feiyi version tag, tag retention, signing, changing `infrastructure-tools`, deleting the old publisher.
