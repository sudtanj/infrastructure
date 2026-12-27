# Feature Specification: The feiyi image, built from pinned versions and bumped daily

**Feature Branch**: `007-feiyi-image`

**Created**: 2026-12-27

**Status**: Draft. Builds on `006-docker-images` (PR 15, not merged yet): merge 006 first.

**Input**: "Move the feiyi Docker image publish here with the newest Claude Code and Codex CLI versions. It should also run a checker periodically and publish a new image version when a dependency has an update."

## Who and why

The owner publishes `docker.io/sudtanj/feiyi` from another repository today. Its Dockerfile asks for `latest` of Claude Code, Codex and the feiyi daemon at build time, so the image only changes when someone triggers a build, and nothing records which versions went into it. The owner wants the image under the 006 pipeline (`docker-images/feiyi/`), with every dependency version written in the repository, and a daily check that proposes bumps and ships them without a manual step.

Decisions the owner already made, treated as fixed:

- Folder `docker-images/feiyi/`, repository `docker.io/sudtanj/feiyi` (exists on Docker Hub).
- Tags: `sha-<12>`, `latest`, and a readable tag naming the Claude Code and Codex versions. This is an exception to 006's "only `sha-<12>`" rule, scoped narrowly (FR-004).
- Every dependency version is pinned in a versions file in the image folder and reaches the build as build arguments.
- A daily scheduled checker finds the newest Claude Code, Codex CLI and feiyi release (and gh, jadx). On a change it opens a bot pull request that edits the pins. CI builds and smoke-tests it. The pull request merges itself on green, and the merge triggers the normal 006 publish.
- `infrastructure-tools` is not touched. Both repositories may push `sudtanj/feiyi:latest` until the owner retires the old publisher (known race, R1).

How it works is in [plan.md](./plan.md).

## User Scenarios & Testing *(mandatory)*

### User Story 1 - The feiyi image publishes from this repository (Priority: P1)

The owner merges the 007 pull request. `feiyi` is built from pinned versions, smoke-tested without credentials, and pushed as `sha-<12>`, `latest` and `claude-<v>-codex-<v>`.

**Independent Test**: the smoke script against a built image; text checks on the workflow and the tag file; the first publish after merge.

**Acceptance Scenarios**:

1. **AC-001** **Given** the pins in `versions.env`, **When** `feiyi` is built, **Then** the build arguments come from that file and no dependency version is read from anywhere else.
2. **AC-002** **Given** a built image, **When** `smoke.sh` runs with no network and no credential, **Then** `claude --version` and `codex --version` print the pinned versions, `feiyi --help` exits 0 without starting the daemon, the `feiyi` binary hashes to the pinned value, and `gh` and `jadx` report the pinned versions.
3. **AC-003** **Given** a push to `main` that selects `feiyi` and passes, **When** publish ends, **Then** `sha-<12>`, `latest` and `claude-<claude version>-codex-<codex version>` all resolve to the digest the summary shows, and an anonymous inspect of each passes.
4. **AC-004** **Given** an image folder without a `tags` file (every image but `feiyi`), **When** publish runs, **Then** it pushes `sha-<12>` only.
5. **AC-005** **Given** a changed pin whose binary no longer matches its recorded SHA-256, **When** the image builds, **Then** the build fails.

---

### User Story 2 - A daily check turns new upstream releases into a published image (Priority: P1)

Each day a workflow resolves the newest stable Claude Code, Codex, feiyi, gh and jadx. If any differs from `versions.env`, it opens one bot pull request that changes that file. CI builds and tests the pull request, it merges on green, and the merge publishes.

**Independent Test**: run the resolver against canned upstream answers; run the guard against canned pull request data.

**Acceptance Scenarios**:

1. **AC-006** **Given** upstream matches `versions.env`, **When** the checker runs, **Then** it opens nothing and exits green.
2. **AC-007** **Given** one upstream version is newer, **When** the checker runs, **Then** exactly one pull request exists from the fixed bot branch, it changes only `docker-images/feiyi/versions.env`, and auto-merge is enabled on it.
3. **AC-008** **Given** a bot pull request is already open, **When** the checker finds a different answer, **Then** it updates that pull request's branch and opens no second one.
4. **AC-009** **Given** Codex has a newer prerelease and an older stable release, **When** the checker resolves, **Then** it picks the stable one. A tag that does not match `rust-v<major>.<minor>.<patch>` aborts the run.
5. **AC-010** **Given** an upstream answer that is empty, malformed, or a checksum that does not match its companion file, **When** the checker runs, **Then** it changes nothing and the run fails.
6. **AC-011** **Given** a bot pull request open for more than 48 hours, **When** the checker runs, **Then** the run fails with a message naming the pull request, so a stuck bump is not silent.
7. **AC-012** **Given** the merge of a bot pull request, **When** `main` receives it, **Then** the push run selects `feiyi` and publishes (verified live, R3).

---

### User Story 3 - A bot pull request can change nothing but the pins (Priority: P1)

The repository is public and `main` is protected by a ruleset. Auto-merge is on only for the checker's pull requests, and a required check proves such a pull request touches one file with valid contents.

**Independent Test**: run the guard script against canned file lists and file contents.

**Acceptance Scenarios**:

1. **AC-013** **Given** a pull request authored by a bot account other than Dependabot, **When** its changed files are anything but exactly `docker-images/feiyi/versions.env`, **Then** the `guard` check fails.
2. **AC-014** **Given** that pull request touches only that file, **When** a line has an unknown key, a value outside its pattern, a duplicate key or a missing key, **Then** the `guard` check fails.
3. **AC-015** **Given** a pull request edits the guard workflow or script, **When** the guard runs, **Then** it runs the version from `main`, never the pull request's.
4. **AC-016** **Given** a pull request from a human or from Dependabot, **When** the guard runs, **Then** it passes without comment and the ruleset still requires `test` and `build`.
5. **AC-017** **Given** a bot pull request with a red `build`, `test` or `guard`, **When** auto-merge is enabled, **Then** it does not merge.

---

### User Story 4 - The owner can force a check or a rebuild (Priority: P2)

The owner starts the checker by hand, or starts the 006 workflow by hand for `feiyi`. A manual image run on `main` republishes `feiyi` from the current pins and moves `latest` to it.

**Acceptance Scenarios**:

1. **AC-018** **Given** a manual checker run, **When** it finishes, **Then** it behaves as a scheduled run.
2. **AC-019** **Given** a manual image run naming `feiyi` on `main`, **When** it finishes, **Then** the three tags point at the new digest.

---

### Edge Cases

- **Upstream feiyi rolls between the bot PR build and the merge build**: the pinned hash no longer matches, the build on `main` fails closed, and the next daily run bumps again (AC-005).
- **Claude Code `latest` is newer than `stable`**: the checker follows `latest`, the channel the installer follows (decision in plan, D4).
- **A new version breaks the smoke test**: the pull request stays red and open; the next run updates it; after 48 hours the checker run fails (AC-011).
- **Only gh, jadx or feiyi changed**: the readable tag is unchanged and moves to the new image. `sha-<12>` identifies the exact build.
- **The repository is idle for 60 days**: GitHub disables scheduled workflows. Daily bumps count as activity; a dormant upstream is the only way to hit this (R5).
- **Two pushes publish `feiyi` out of order**: `latest` can point at the older build until the next publish (R1).
- **The bot branch exists with no open pull request** (closed by hand): the next run deletes the stale branch, recreates it from `main` through the API and opens a new pull request.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: `docker-images/feiyi/` MUST hold the Dockerfile, `entrypoint.sh`, `configure-codex-provider.sh`, `README.md`, `versions.env`, `tags`, `smoke.sh` and `.dockerignore`, and no file with a secret or real identifier.
- **FR-002**: An image folder MAY hold `versions.env` (lines `KEY=value`). The 006 build step MUST pass each valid line as `--build-arg`, and `smoke.sh` MUST read the same file. A key must match `^[A-Z][A-Z0-9_]*$`, a value `^[A-Za-z0-9._-]+$`; anything else fails that image.
- **FR-003**: The feiyi Dockerfile MUST have no default for any version argument, MUST download each binary from a versioned URL (feiyi: the rolling URL) and verify it against a pinned SHA-256, and MUST NOT pipe a remote script to a shell.
- **FR-004**: An image folder MAY hold `tags`: one tag template per line, with `${KEY}` replaced from `versions.env`. The `build` job expands it, writes the result into the artifact, and `publish` pushes each tag after validating it against `^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$`, never beginning with `sha-`. `publish` reads no repository file for this. An image with no `tags` file gets `sha-<12>` only. The feiyi file holds `latest` and `claude-${CLAUDE_CODE_VERSION}-codex-${CODEX_VERSION}`.
- **FR-005**: `smoke.sh` MUST run every container with `--network none`, a bypassed entrypoint, no credential and no daemon start. It MUST NOT run `feiyi` without `--help`.
- **FR-006**: A scheduled workflow MUST run once a day and be startable by hand. Its `resolve` job MUST hold no secret and no token and MUST write the candidate `versions.env` as a one-day artifact. Its `propose` job MUST run from `main`, in an environment limited to `main`, and MUST check the artifact against the grammar of FR-002 before using it.
- **FR-007**: The checker MUST resolve versions as follows: Claude Code from the `latest` file on `downloads.claude.ai/claude-code-releases` plus the `linux-x64-musl` checksum of that version's `manifest.json`; Codex, gh and jadx from the redirect of `/releases/latest` on GitHub (stable releases only), hashing the downloaded asset only when the version changed; feiyi from the published `feiyi-x86_64-linux-musl.sha256` of the rolling release.
- **FR-008**: The checker MUST open its pull request through a GitHub App installation token (a token from `GITHUB_TOKEN` does not start pull request workflows). The App holds contents and pull-requests write on this repository only. The token lives one hour; the App id and private key live in Bitwarden.
- **FR-009**: A `pull_request_target` workflow `bot-pr-guard.yml` MUST provide the required check `guard`. It MUST NOT check out pull request code, MUST hold no secret and only `pull-requests: read` and `contents: read`, and MUST run the guard script from `main`.
- **FR-010**: For a pull request authored by a bot account other than `dependabot[bot]`, `guard` MUST fail unless the changed files are exactly `docker-images/feiyi/versions.env` and its contents at the head commit match the grammar, hold exactly the expected keys once, and no other lines.
- **FR-011**: The `main` ruleset MUST require the checks `test`, `build` and `guard`. The repository MUST allow auto-merge. Because `build` becomes required, the `pull_request` trigger of `docker-images.yml` MUST drop its `paths:` filter (an empty selection is a seconds-long green run); the `push` filter stays.
- **FR-012**: The checker MUST enable auto-merge (squash) on the pull request it opened and on no other.
- **FR-013**: `README.md` and `CLAUDE.md` MUST describe the feiyi image, the checker, the guard and the two new environments in this pull request. The constitution MUST be amended to 1.5.0 as in the plan.
- **FR-014**: `infrastructure-tools` MUST stay unchanged.

### Key Entities

- **Pin**: one line of `versions.env`: a version or a SHA-256, one per dependency.
- **Bot pull request**: the one open pull request from branch `bot/feiyi-versions`, authored by the App.
- **Readable tag**: `claude-<v>-codex-<v>`, moves when any other pin changes.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: Within 36 hours of a new stable Claude Code or Codex release, `sudtanj/feiyi:latest` carries it, with no manual step, when CI is green.
- **SC-002**: From the repository alone, anyone can name the version of every dependency in a given `sha-<12>` image: `versions.env` at that commit.
- **SC-003**: No bot pull request merges with a changed path outside `docker-images/feiyi/versions.env`.
- **SC-004**: The App private key, the Bitwarden access tokens and the Docker Hub token appear zero times in the logs and summaries of a checker run and a publish run.
- **SC-005**: A day with no upstream change costs one short run and no pull request.

## Assumptions

- Owner setup is in [quickstart.md](./quickstart.md) and is done before the first checker run. Until the App exists the checker run fails at token creation and nothing else changes.
- The feiyi, Claude Code, Codex, gh and jadx releases are public and downloadable without a token.
- Only `linux/amd64` is built (GitHub-hosted runner, the feiyi VM). Arm builds are out of scope.
- Dependabot keeps watching the Alpine base image and the actions; its pull requests are not auto-merged.
- Out of scope: a version tag for feiyi itself (upstream has none), tag retention, signing, changing `infrastructure-tools`, deleting the old publisher.
