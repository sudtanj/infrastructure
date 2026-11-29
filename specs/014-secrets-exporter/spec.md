# Feature Specification: Secrets exporter, from GitHub Actions secrets into Bitwarden

**Feature Branch**: `014-secrets-exporter`

**Created**: 2026-11-29

**Status**: Draft (revision 1, after the owner's decisions of 2026-11-29)

**Input**: Owner request: "create an secrets exporter on toml to export the secrets I specify on a file text on the folder on private repo and when I run the CI runner on the infrastructure public repo they will copy it to the bitwarden secrets". Follow-up requirement: the manual workflow asks which repo to copy from.

## Naming in this spec

This spec is public. `PRIVATE_REPO` is the owner's private repo in the watch list; the generic wording `owner/private-repo` is the only name used for it. No watched folder, secret name or secret value appears here. Example names such as `NAME_ONE` are fake.

## Who this is for

The owner, a one-person team. Private repos keep a `.factory-ci.toml`. Pipelines read their secrets from Bitwarden Secrets Manager. Today the owner types every secret into the Bitwarden web app by hand, once per name, and has no written record in the repo of which names a project needs.

## Problem

Evidence from the code and the docs:

- `rust-ci-runner/README.md` ("Secrets"): a step gets only names it lists in `secrets`, looked up in Bitwarden. A name missing from the store ends the step in `error`. The only way to add a name is the Bitwarden UI.
- The pipeline parser (`rust-ci-runner/src/pipeline.rs`, struct `File`) has `#[serde(deny_unknown_fields)]`, and its test refuses a top-level `extra = 1`. So the file cannot hold an export list today, and a typo in a new table would be refused, which is the behavior to keep.
- The owner already keeps GitHub Actions secrets in `sudtanj/infrastructure`, which is public and has the environments of feature 013 (H1). Actions secrets are the one place the owner can paste a value without a Bitwarden session.
- There is no write path to Bitwarden anywhere in the repo. Every token (`BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_DOCKER`) is read-only by design, and `.github/scripts/factory-ci-secrets.sh` only lists.

Hypothesis: if the list of names lives in the project's own `.factory-ci.toml` and one manual run copies the values, the owner stops using the Bitwarden UI for adding or rotating step secrets. We measure it (see Success Criteria).

## Announcement

Add `[export] secrets = ["NAME_ONE", "NAME_TWO"]` to a project's `.factory-ci.toml` in the private repo. Paste the values once as GitHub Actions secrets of the `factory-ci-export` environment in `sudtanj/infrastructure`. Run the workflow `factory-ci-export` by hand, name the source repo (or its watch list entry number) and the folder, and the runner copies each listed name into one Bitwarden project: it creates what is missing, updates what changed, leaves the rest alone and deletes nothing. The log shows counts only. A dry-run input shows what would change, as counts, without writing.

## Clarifications

### Session 2026-11-29 (owner decisions, final)

- Q: What does the file in the private repo hold? -> A: Secret names only, never values.
- Q: Where do values come from? -> A: GitHub Actions secrets the owner adds to `sudtanj/infrastructure`.
- Q: When does the copy happen? -> A: When the owner runs the workflow by hand. Never on the tick or a schedule.
- Q: What happens on a name clash? -> A: Upsert. An existing secret of that name is updated. A name not in the file is never deleted.

### Session 2026-11-29 (coordinator follow-up, repo input)

- Q: Which repo does the export read? -> A: The manual workflow takes a required input that names the source repo, as `owner/name`. The runner reads `[export]` from that repo's `.factory-ci.toml` on its default branch. Values and upsert are unchanged.

### Session 2026-11-29 (product calls, no owner answer needed)

- The `source` input also accepts a watch list entry number (1 to 100), because a repo name typed into a dispatch input shows on the public run page and cannot be masked (013, accepted leak L5). The owner uses the number for private repos. This is the one place the input is wider than requested; the name form stays as asked.
- "Allow only repos the runner already serves or the owner's own account" is cut to: only repos in the watch list (`FACTORY_CI_REPOS`, 013). An own-account repo outside the list is not accepted. Reason: whoever can push to the source repo chooses which Actions secrets leave the export environment, so the source must be one the factory already trusts. The owner adds a repo to the list to enable it.
- Names refused: `valid_secret_name` in `pipeline.rs` (its exact list and prefixes, which already cover `BWS_`, `FACTORY_CI`, `GITHUB_`, `ACTIONS_`, `RUNNER_`, `BITWARDEN`) plus the owner's rule `^[A-Z_][A-Z0-9_]{0,127}$`. One function decides, so every exported name is usable as a step secret. Stricter than the brief's list (it also refuses `PATH`, `GIT_*`, `DOCKER_*`, `*_PROXY` and similar).
- `[export]` is checked by the strict pipeline parser, not a new one. A bad `[export]` refuses the whole list (nothing is written). Per-name isolation applies after that, to values and writes only.
- The `bws` CLI takes the value as an argument. Its `secret create` and `secret edit` have no stdin, file or environment option (source of `bitwarden/sdk-sm`, `crates/bws/src/cli.rs`, read on 2026-11-29; not run). The brief's "never as argv" cannot hold with this tool. See Threat notes T4.
- The count line gains `unchanged U`, so a second run is quiet and the dry run can tell a change from a no-op. A value equal to the stored one is not written.
- The workflow is a new file, not an input on the manual `ci` workflow, so the write token and `toJSON(secrets)` never share a job with the pipeline runner.
- The workflow is one new YAML file. The standing note "no workflow YAML edits, toml only" (2026-11-28) conflicts with a workflow-only trigger. This brief names a manual workflow in `sudtanj/infrastructure`, so the new file is in scope, and no existing workflow file changes.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Copy listed secrets into Bitwarden (Priority: P1)

The owner lists names in the project's `.factory-ci.toml`, adds the values as Actions secrets, runs the workflow and sees `created N, updated M, unchanged U, failed K`.

**Why this priority**: it is the whole request.

**Independent Test**: runner unit tests with a fake `bws` and a fake secrets JSON; a shell test of the workflow file.

**Acceptance Scenarios**:

1. **Given** two listed names with values and neither in the project, **When** the export runs, **Then** the line is `created 2, updated 0, unchanged 0, failed 0` and exit 0.
2. **Given** the same two names run again with the same values, **When** the export runs, **Then** the line is `created 0, updated 0, unchanged 2, failed 0` and no write call was made.
3. **Given** one value changed, **When** the export runs, **Then** one `updated` and the other `unchanged`.
4. **Given** the project holds a key that is not in the file, **When** the export runs, **Then** that key is untouched and no delete call exists in the code path.

### User Story 2 - A wrong source, list or value fails safe (Priority: P1)

A typo, a missing secret, a hostile input or a bad file stops or isolates the failure without a leak.

**Why this priority**: the workflow holds a write token and every Actions secret of one environment.

**Independent Test**: a hostile test with marker strings in the input, the file, the secrets JSON and bws stdout. No marker appears in stdout, stderr, the log, a file or an artifact.

**Acceptance Scenarios**:

1. **Given** a `source` that fails the format check, **When** the workflow starts, **Then** it exits 1 before any bws call or clone, with `[runner] bad arguments`.
2. **Given** a well-formed `source` that names no watch list entry, **When** the export runs, **Then** it exits 1 with `[runner] repository not in the watch list` before any clone or write.
3. **Given** a listed name with no Actions secret, **When** the export runs, **Then** the other names are processed, the line `[export] name P: no value` names only the position P, and the run exits 1.

### User Story 3 - See the effect before writing (Priority: P2)

The owner sets `dry_run` and reads what would change, as counts.

**Independent Test**: dry run with a fake bws that records calls; zero create and edit calls.

**Acceptance Scenarios**:

1. **Given** `dry_run` is true, **When** the export runs, **Then** it prints `dry run: would create N, would update M, unchanged U, failed K` and makes no write call.

## Edge Cases

- `source` empty, 0, 101, `a/b/c`, `owner/..`, `owner/name` with a trailing dot or newline, mixed case, a leading `-`, 141 characters, Unicode, a URL.
- The repo is not found, the token cannot read it, or its default branch is empty.
- `.factory-ci.toml` is missing, is a symlink, is not UTF-8, is over 256 KiB, has invalid TOML, or has an unknown key.
- No `[export]` table, an empty `secrets` list, a list of 50 names (passes), of 51 (refused), a duplicate name, a name of 128 characters (passes), of 129 (refused), a lowercase name, a refused prefix.
- A listed name has no Actions secret. Two JSON keys match one name ignoring case.
- The project already holds two keys with the same name. A write fails halfway through the list. The same run is dispatched twice.
- A value has a line shorter than 4 characters, contains NUL, is multi-line, is over 25,000 characters.
- Bitwarden answers 401 or 403, times out, or returns something that is not a JSON list. A `create` times out after it succeeded.
- `toJSON(secrets)` is missing, not JSON, or larger than the OS allows for one environment variable (the step cannot start).
- The write token is missing, or `FACTORY_CI_BWS_PROJECT_EXPORT` is empty or not a UUID.

## Requirements *(mandatory)*

Each requirement is a check for the engineer and QA. `[E]` marks an error criterion, `[B]` a boundary criterion.

### Trigger and input

- **FR-001**: WHEN the event is anything but `workflow_dispatch` THE SYSTEM SHALL NOT start the workflow (no `schedule`, no `pull_request`, no `pull_request_target`, no `push`). The workflow file contains exactly one trigger, `workflow_dispatch`.
- **FR-002**: WHEN the workflow runs on a ref other than `refs/heads/main` THE SYSTEM SHALL end before the step that reads secrets. [E]
- **FR-003**: THE SYSTEM SHALL expose these inputs: `source` (required, no default), `folder` (default `.`), `dry_run` (boolean, default false). Each reaches the runner through `env:`; no `${{ }}` sits inside a `run:` block, and the lint of 013 style must refuse one.
- **FR-004**: WHEN `source` matches neither `^[1-9][0-9]?$|^100$` (an entry number) nor `^[A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}$` with no `..`, a name part that is `.`, and no leading or trailing `-` in the owner part THE SYSTEM SHALL exit 1 with `[runner] bad arguments` before any `bws` call or clone, and SHALL NOT echo the value. [E][B]
- **FR-005**: WHEN `folder` is not `.` or a name that passes the existing `folder_name_ok` THE SYSTEM SHALL exit 1 with `[runner] bad arguments` before any `bws` call. [E]
- **FR-006**: WHEN `source` is well formed THE SYSTEM SHALL resolve it to one entry of `FACTORY_CI_REPOS` (a number is an entry position; a name matches `repo` case-insensitively), apply the owner rule and require an `id`. WHEN no entry matches, the owner differs from `GITHUB_REPOSITORY_OWNER`, or the entry has no `id` THE SYSTEM SHALL exit 1 with `[runner] repository not in the watch list` before any clone, and before any write call. [E]
- **FR-007**: WHEN a repo is resolved THE SYSTEM SHALL refer to it only as `entry N` in every output, whichever form `source` took.

### Reading the list

- **FR-008**: WHEN the entry resolves THE SYSTEM SHALL fetch only the default branch of that repo into a fresh directory with the read-only repo token, read `<folder>/.factory-ci.toml` with the existing `read_file` (regular file, no symlink, 256 KiB, UTF-8), and delete the directory on every exit path.
- **FR-009**: THE SYSTEM SHALL accept a top-level table `[export]` with one key `secrets` (a list of strings) in `.factory-ci.toml`. THE SYSTEM SHALL keep refusing every other unknown key at the top level and inside `[export]`.
- **FR-010**: WHEN a name fails the name rule of Clarifications, or the list has more than 50 names, or a name repeats THE SYSTEM SHALL refuse the whole list with `[runner] export list refused`, write nothing and name no name; the `[export]` problems it logs say `name P` and a reason only. [E][B]
- **FR-011**: WHEN the file is missing THE SYSTEM SHALL exit 1 with `[runner] no .factory-ci.toml`; WHEN it has no `[export]` table, `[runner] no export table`; WHEN the list is empty, `[runner] export list is empty`. Each writes nothing. [E]
- **FR-012**: WHEN `[export]` is present THE SYSTEM SHALL let the tick's `job` and `run` keep working: the same file still parses for pipeline steps, and `[export]` has no effect on a pipeline run. The existing rule "no steps defined" SHALL NOT block the export of a file that holds `[export]` alone.

### Values

- **FR-013**: THE SYSTEM SHALL read the Actions secrets from standard input, fed by exactly one step (`toJSON(secrets)` in that step's `env:`, piped with a shell builtin, never `-e` into the container), keep only the listed names, and read the input only after the list is known (plan decision D4). Every child starts with a cleared environment plus an allowlist (feature 008, FR-012).
- **FR-014**: WHEN the input is missing, empty, not a JSON object, or the runner cannot read it THE SYSTEM SHALL exit 1 with `[runner] export secrets unreadable` and write nothing. [E]
- **FR-015**: WHEN a listed name has no key in the JSON, or its value is empty THE SYSTEM SHALL count it as failed and print `[export] name P: no value`, process the other names and exit 1 at the end. It SHALL NOT write an empty value and SHALL NOT fall back to a stored value. [E]
- **FR-016**: WHEN two JSON keys equal a listed name ignoring case THE SYSTEM SHALL count the name failed (`[export] name P: ambiguous`). [E][B]
- **FR-017**: WHEN a value has a line under 4 characters or contains NUL THE SYSTEM SHALL count it failed (`[export] name P: too short` or `refused`). WHEN a value is over 25,000 characters it SHALL count it failed (`too long`). 25,000 passes; 25,001 fails. [E][B]
- **FR-018**: THE SYSTEM SHALL never read a key that is not listed, and SHALL never read `github_token`. Names refused by the name rule can never be listed, so no token of the repo can be exported.

### Writing

- **FR-019**: THE SYSTEM SHALL read the target project with one `secret list`, using the write-capable token `BWS_ACCESS_TOKEN_EXPORT` and the project id `FACTORY_CI_BWS_PROJECT_EXPORT` (validated as the existing `valid_project`), and SHALL keep only each key and id from the answer. Values from the answer are compared once and dropped.
- **FR-020**: WHEN exactly one key matches a name exactly (case-sensitive) and the stored value differs THE SYSTEM SHALL run `secret edit` for that id (`updated`). WHEN the value is equal it SHALL NOT write (`unchanged`). WHEN no key matches it SHALL run `secret create` in the target project (`created`).
- **FR-021**: WHEN two or more keys match a name THE SYSTEM SHALL refuse that name (`[export] name P: ambiguous`), count it failed and write nothing for it. [E]
- **FR-022**: THE SYSTEM SHALL contain no call to `secret delete` and no code path that removes or renames a key. A key that is not listed stays as it is.
- **FR-023**: WHEN a write fails THE SYSTEM SHALL count that name failed (`[export] name P: write failed`), keep going, and exit 1 after the last name. Names already written stay written. [E]
- **FR-024**: WHEN `dry_run` is true THE SYSTEM SHALL make the one list call and no create or edit call, and print `dry run: would create N, would update M, unchanged U, failed K`. A dry run exits 0 only when K is 0.
- **FR-025**: WHEN the run ends THE SYSTEM SHALL print exactly one count line, `[export] created N, updated M, unchanged U, failed K`, where the four numbers sum to the number of listed names. WHEN K is greater than 0 the exit code is 1; otherwise 0. [B]

### Timeouts and retries

- **FR-026**: Each `bws` call SHALL time out after 30 seconds. The list calls SHALL retry once (the `store::fetch_json` rule of 010), and SHALL NOT retry a 400, 401 or 403 (`[runner] secret store rejected the access token`). A failed retry gives `[runner] secret store unreachable`. The backoff window and `FACTORY_CI_FETCH_WINDOW` belong to the tick's shell scripts, not to the runner (plan decision D6). [E]
- **FR-027**: WHEN an `edit` fails transiently THE SYSTEM SHALL retry it once. WHEN a `create` fails transiently THE SYSTEM SHALL retry only after a fresh `secret list` shows the key still absent, so a create that succeeded on the server is never repeated. [E]
- **FR-028**: THE SYSTEM SHALL stop after the job timeout of 10 minutes (workflow `timeout-minutes: 10`).

### Output and secrecy

- **FR-029**: Every printed line SHALL pass the closed grammar of `log.rs` (`Log::fault` and `public_form`), which gains only: the count line, the dry-run line, `[export] name P: <reason>` with reasons `no value`, `ambiguous`, `too short`, `too long`, `refused`, `repeated`, `write failed`, an `[export] entry N` line, and the fixed faults of FR-004, FR-006, FR-010, FR-011, FR-014 and FR-026. No line holds a name, a value, a repo, a folder or a project id.
- **FR-030**: THE SYSTEM SHALL seed the redactor with every kept value, `BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_EXPORT` and the repo token, with their base64 forms, before any other work. `bws` stdout and stderr SHALL be captured and discarded, never forwarded.
- **FR-031**: THE SYSTEM SHALL write no value to disk, set no value in a file, cache, artifact, job summary, output or `GITHUB_ENV`, and the workflow SHALL have no `actions/upload-artifact`, no `actions/cache` and no `set -x`. The value reaches `bws` as an argument (T4) and nowhere else.
- **FR-032**: THE SYSTEM SHALL run in the environment `factory-ci-export`, with `permissions: {}` (or `contents: read` only if a checkout step needs it; none is planned), a concurrency group `factory-ci-export` with `cancel-in-progress: false`, and pinned actions as the lint of 013 requires.

### Tests and docs

- **FR-033**: Each criterion above SHALL have a Rust unit test under `cargo test --lib` or a shell test run by the selftest workflow. The shell test SHALL assert: one trigger; `toJSON(secrets)` appears once, in one step's `env:`, and nowhere else in `.github/workflows/`; the existing lint rule that forbids it in the tick stays; the new workflow names the `factory-ci-export` environment; no artifact or cache step.
- **FR-034**: `README.md` and `rust-ci-runner/README.md` SHALL describe the `[export]` table, the workflow inputs, the owner actions, the argv limit and the leak of `source`, and the GitHub repository description SHALL be checked against them. This is the last task.

## Key Entities

- **Export list**: the `secrets` array of `[export]`. Names only. Private.
- **Source**: one watch list entry, chosen by `source`.
- **Secrets JSON**: the value of `toJSON(secrets)` for the `factory-ci-export` environment, alive in one step.
- **Target project**: the Bitwarden project named by `FACTORY_CI_BWS_PROJECT_EXPORT`.

## Interfaces

- New subcommand: `rust-ci-runner export-secrets --entry N | --repo OWNER/NAME [--folder PATH] [--dry-run]` (the workflow passes inputs through `env:`; the flags carry them in the process). It follows the `ci` argument rules: no repeated flag, no value starting with `--`.
- Pipeline file: `[export]` with `secrets = [...]`, parsed by `pipeline.rs` `File` (new optional field, `deny_unknown_fields` on both levels).
- Workflow: `.github/workflows/factory-ci-export.yml`, one job, runs the runner image like `factory-ci-manual`, with `BWS_ACCESS_TOKEN` for reading (the clone token comes from Bitwarden), `BWS_ACCESS_TOKEN_EXPORT` for writing, and `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_EXPORT`, `GITHUB_REPOSITORY_OWNER`.

## Owner actions

1. Create the GitHub Environment `factory-ci-export` in `sudtanj/infrastructure`. Deployment branches: `main` only. No required reviewer is needed; add yourself as one if you want a click before each run.
2. Add every value to export as a secret of that Environment, not to the repo or the organization. Keep repo-level and organization-level secrets empty, because `toJSON(secrets)` also holds those.
3. Add `BWS_ACCESS_TOKEN` (read) to that Environment, the same value the `factory-ci` Environment holds. The clone token is read from Bitwarden (`FACTORY_CI_TOKEN`) as `ci` does, so no repo token is added here (plan decision D5).
4. In Bitwarden, create a machine account with write access to the target project only. Store its token as the Environment secret `BWS_ACCESS_TOKEN_EXPORT`. Set the variable `FACTORY_CI_BWS_PROJECT_EXPORT` to the project id.
5. Pick the target project: the default project (shared keys are read from there) or the docker project. The free plan allows 3 machine accounts; this is the third.
6. Confirm the Bitwarden value limit (013 T002, only an SDK figure of 25,000 characters is known).
7. Add `owner/private-repo` to the watch list with an `id` if it is not there.
8. Add the `[export]` table to the project's `.factory-ci.toml`, with names only.

## Threat notes

- **T1, repo input**: `source` is attacker-shaped text on a public run page. It is checked by pattern before any call, passed through `env:`, never echoed, and resolved against the watch list. A repo name typed there is public for good. Use the entry number for private repos. Folder names leak the same way (accepted, 013 L5); use `.` when the folder name is private.
- **T2, one JSON of every secret**: `toJSON(secrets)` holds every secret the job can see, tokens included. Mitigations: dedicated Environment holding only exportable values and three tokens; no repo-level secrets; the runner keeps listed names only; the name rule makes the tokens unlistable; the variable is removed before any child starts; redaction covers it. A reviewer who sees the lint rule for the tick (`to-json-secrets`) must not weaken it.
- **T3, who picks the names**: anyone who can push the source repo's default branch chooses which names leave the Environment. Mitigation: only watch list repos; the Environment holds only exportable values. Branch protection on the source repo is the owner's.
- **T4, argv**: `bws secret create` and `edit` take the value as an argument, so it sits in the process list of the VM for under 30 seconds. The job has no untrusted step, no checkout of untrusted code and no pipeline container. The VM is GitHub-hosted and discarded. Accepted risk. A later switch to an SDK call removes it.
- **T5, write token**: the token can write the whole target project, including the shared keys a pipeline reads. It lives in one Environment bound to `main`.
- **T6, fork and PR**: no PR trigger, so forks never get secrets.
- **T7, log leak by timing**: the count line reveals how many names were listed. Accepted.
- **T8, names are private**: the list of names is the owner's data. No output holds one.

## Edge case answers

- Inputs: handled (FR-004, FR-005, FR-010, FR-017 boundaries 50/51, 128/129, 25,000/25,001; Unicode refused by the patterns).
- State: handled for first run (FR-020 create), rerun (FR-025 idempotent), partial failure (FR-023, FR-027), older files (FR-012, the table is optional for the pipeline).
- Time and concurrency: handled (FR-026 to FR-028, FR-032 concurrency; a dispatch while a run is pending queues).
- Resources: the secrets JSON can exceed the OS limit for one environment variable (about 128 KiB); the step then fails to start without printing anything. The Environment stays small to avoid it. At most 50 writes per run. Nothing grows.
- Permissions: handled (FR-002, FR-006, FR-018, FR-032, T1 to T6).
- UI: N/A, the surface is one workflow form; empty `source` is refused by GitHub (required) and by FR-004.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: Hypothesis check. After the first week the owner adds or rotates a step secret by the workflow, with no Bitwarden UI session, in at least 3 of 3 cases. Measured by the owner's note and the run history.
- **SC-002**: The second dispatch with unchanged values prints `created 0, updated 0, unchanged N, failed 0` and the fake `bws` records zero write calls.
- **SC-003**: A hostile test with marker strings in `source`, folder, file, secrets JSON and bws output finds zero markers in stdout, stderr, files and artifacts.
- **SC-004**: With 50 names, one run ends in under 10 minutes on a normal run.
- **SC-005**: A scan of `.github/workflows/` shows one `toJSON(secrets)`, in the export workflow, and the tick lint still refuses it.
- **SC-006**: Unit tests, the shell tests, the lint and its self-test pass before merge. No build runs on the low-memory VM that wrote this spec.

## Assumptions

- Feature 013 is merged: the watch list lives in `FACTORY_CI_REPOS`, `ci --entry N` and `check_owner` exist. If it is not, this feature waits.
- The runner image has `git` and `bws` (README "The image"); no docker engine is needed here.
- The default branch name comes from the GitHub API call `ci` already makes for the repo id.
- A GitHub secret cannot be empty; `toJSON(secrets)` keys are upper case (unverified: matching ignores case to be safe).
- The upsert key is the secret's name alone (the shared-key form `NAME`), never `owner/name/NAME`.
- The branch `014-secrets-exporter` was numbered from the local refs of the infrastructure clone (last fetched state: highest is 013, no 014 ref). Not re-checked against origin/main.

## Out of Scope

- Deleting, renaming or moving a secret, or an "export everything" mode.
- Exporting from a repo outside the watch list.
- A schedule, a push trigger, or an export during the tick.
- Reading values from Bitwarden into GitHub (the other direction).
- Per-repo keys (`owner/name/NAME`), notes, or a project other than the one variable.
- A Loki log of the export, an artifact, or a job summary.
- A new secret store or an SDK integration (T4 names it as the later fix).
- Changing the three existing workflows.
