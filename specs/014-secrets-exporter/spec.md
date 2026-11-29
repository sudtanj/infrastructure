# Feature Specification: Secrets exporter, from GitHub Actions secrets into Bitwarden

**Feature Branch**: `014-secrets-exporter`

**Created**: 2026-11-29

**Status**: Draft (revision 3: owner and lead decisions of 2026-11-29 applied; devops, security and critic reviews folded in)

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

Paste each value once as a GitHub Actions secret named `EXPORT_01` to `EXPORT_50` in the `factory-ci-export` environment of `sudtanj/infrastructure`. In a project's `.factory-ci.toml` in the private repo, add `[export]` and map a slot to the Bitwarden name it should get: `EXPORT_01 = "NAME_ONE"`. List the same name in that repo's watch entry `secrets`. Run the workflow `factory-ci-export` by hand, give the watch list entry number and the folder, and the runner copies each mapped slot into the project the pipelines read: it creates what is missing and updates what differs, always. Empty slots are skipped and counted, nothing is deleted, and the public log shows slot names and counts only, never a Bitwarden name. A dry-run input shows what would change, as counts, without writing.

## Clarifications

### Owner decisions, 2026-11-29 (final)

- The file in the private repo holds names only, never values. Values come from GitHub Actions secrets of `sudtanj/infrastructure`. The copy runs only when the owner dispatches the workflow, never on the tick or a schedule. A name not in the file is never deleted.
- The workflow asks which repo per run. The source is a watch list entry number (1 to 100). A typed `owner/name` is cut: it shows on the public run page (013, accepted leak L5), and the number already means "from the watch list".
- Opaque slots, not `toJSON(secrets)`: GitHub prints a step's evaluated `env:` block in the public log, so a context dump would list every secret name. The values live in secrets `EXPORT_01` to `EXPORT_50`, each its own `env:` entry. The file maps slot to Bitwarden name. Empty slots are skipped and counted.
- Always upsert. An existing key with a different value is updated. There is no overwrite input. Every value passes the pipeline reader's `usable_secret` (minimum line length 8).
- The workflow runs `:latest`, no digest pin. It still checks that the pulled image lists `export-secrets` before any secret reaches a container.

### Lead decisions, 2026-11-29 (after the critic review)

- Target project: the project pipelines read. `FACTORY_CI_BWS_PROJECT`, or `FACTORY_CI_BWS_PROJECT_DOCKER` when the source entry has `allow_docker`. There is no separate export project and no variable for one. The exporter still refuses `FACTORY_CI*`, `BWS_` and every other reserved name (`valid_secret_name`), so it cannot write the watch list or the clone token.
- The exporter refuses a mapped name that the source entry does not list in `secrets`, because a pipeline would fail with "step secret not allowed". New names are added to the entry first.
- Cut: runner deadline and circuit breaker (the job `timeout-minutes: 10` stays), retries of writes (a rerun is safe), the mutation self-test and most workflow lint checks, `FACTORY_CI_EXPORT_SLOTS` (solo owner, no outside writers), the unrelated GHCR README fix.
- No pull-request ruleset on `main` (the owner merges directly after green CI). The Environment reviewer, the `main`-only branch policy and tag protection stay.
- Feature 013 is on `main`. This branch contains it.

### Product calls

- Only repos in the watch list (`FACTORY_CI_REPOS`) are accepted.
- Bitwarden names pass `valid_secret_name` (reserved names and prefixes) plus `^[A-Z_][A-Z0-9_]{0,127}$`. One function, so every exported name is usable as a step secret.
- `[export]` is checked by the strict pipeline parser. A bad `[export]` refuses the whole list. Per-slot isolation applies to values and writes only.
- The `bws` CLI takes the value as an argument (no stdin, file or env option; source of `bitwarden/sdk-sm` read on 2026-11-29, not run). See T4.
- The workflow is a new file, so the write token and the slot values never share a job with the pipeline runner. No existing workflow changes. The standing note "no workflow YAML edits, toml only" (2026-11-28) is set aside for this one file by the owner's explicit brief.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Copy mapped slots into Bitwarden (Priority: P1)

The owner maps slots in `.factory-ci.toml`, adds the values as Actions secrets, runs the workflow and sees `created N, updated M, unchanged U, skipped S, failed K`.

**Independent Test**: runner unit tests with a fake `bws` and a fake slot JSON; a Rust test of the workflow file.

**Acceptance Scenarios**:

1. **Given** two mapped slots with values and neither name in the project, **When** the export runs, **Then** `created 2, updated 0, unchanged 0, skipped 0, failed 0` and exit 0.
2. **Given** the same run again, **Then** `created 0, updated 0, unchanged 2, skipped 0, failed 0` and no write call was made.
3. **Given** one value changed, **Then** one `updated` and one `unchanged`, with no flag.
4. **Given** the project holds a key that no slot maps to, **Then** that key is untouched and no delete call exists in the code path.
5. **Given** the source entry has `allow_docker`, **Then** the target is the docker project; otherwise the default project.

### User Story 2 - A wrong source, list or value fails safe (Priority: P1)

**Independent Test**: a hostile test with marker strings in the input, the file, the slot JSON and bws output. No marker appears in stdout, stderr, the log, a file or an artifact.

**Acceptance Scenarios**:

1. **Given** a `source` that is not an entry number, or a `folder` that is bad, **Then** exit 1 with `[runner] bad arguments` before any bws call or clone.
2. **Given** an entry number with no watch list entry, **Then** exit 1 with `[runner] repository not in the watch list` before any clone or write.
3. **Given** a mapped slot with an empty value, **Then** `[export] slot 03: empty`, counted `skipped`, others processed, exit 0 when nothing failed.
4. **Given** a value of 7 characters, with a trailing newline, or with a tab, **Then** that slot counts failed (`too short` or `refused`), nothing is written for it, the others go on.
5. **Given** a mapped name that the entry does not list in `secrets`, **Then** exit 1 with `[runner] export list refused`, `slot NN: not allowed`, nothing written.

### User Story 3 - See the effect before writing (Priority: P2)

**Acceptance Scenario**: **Given** `dry_run` is true, **Then** `[export] dry run: would create N, would update M, unchanged U, skipped S, failed K`, one list call, no write call.

## Edge Cases

- `source` empty, 0, 101, `01`, a name, a URL, a newline, Unicode, 141 characters.
- `folder` `..`, `/abs`, `a/b`, empty, newline, a leading `-`.
- The repo is not found or its default branch is empty. `.factory-ci.toml` is missing, a symlink, not UTF-8, over 256 KiB, invalid TOML, or has an unknown key.
- `[export]` absent, empty, with a key that is not `EXPORT_01`..`EXPORT_50` (`EXPORT_00`, `EXPORT_51`, `EXPORT_1`, lowercase), a non-string value, two slots with one name, a lowercase name, a reserved prefix, 128 characters (passes), 129 (refused). All 50 slots mapped passes.
- A mapped slot is empty or unset. An unmapped slot holds a value (never read).
- The project holds two keys with one name. A write fails halfway. A dispatch while another runs.
- A value has a line under 8 characters (7 fails, 8 passes), a tab, a trailing newline, surrounding whitespace, NUL, over 25,000 characters.
- Bitwarden answers 401 or 403, times out or returns something that is not a JSON list.
- The slot JSON is missing, not JSON, over 1 MiB, or the step cannot start because the environment is too large.
- A token is missing, or the project variable is missing or not a UUID. The entry has `allow_docker` but `FACTORY_CI_BWS_PROJECT_DOCKER` is unset.

## Requirements *(mandatory)*

`[E]` marks an error criterion, `[B]` a boundary criterion.

### Trigger and input

- **FR-001**: THE SYSTEM SHALL start the workflow only on `workflow_dispatch` (no `schedule`, `pull_request`, `pull_request_target`, `push`, `workflow_run`).
- **FR-002**: WHEN the ref is not `refs/heads/main` THE SYSTEM SHALL end before the step that reads secrets. [E]
- **FR-003**: THE SYSTEM SHALL expose exactly the inputs `source` (required, no default), `folder` (default `.`), `dry_run` (boolean, default false), each reaching the runner through `env:`; no `${{ }}` sits inside a `run:` block.
- **FR-004**: WHEN `source` does not match `^[1-9][0-9]?$|^100$` THE SYSTEM SHALL exit 1 with `[runner] bad arguments` before any `bws` call or clone, without echoing the value. [E][B]
- **FR-005**: WHEN `folder` is not `.` and does not pass the existing `folder_name_ok` (no `..`, no `/`, no leading `-`, not empty, no newline) THE SYSTEM SHALL exit 1 with `[runner] bad arguments` before any `bws` call. [E][B]
- **FR-006**: WHEN `source` is a number THE SYSTEM SHALL resolve it to that entry of `FACTORY_CI_REPOS`, apply the owner rule and require an `id`. WHEN there is no such entry, the owner differs from `GITHUB_REPOSITORY_OWNER`, or the entry has no `id` THE SYSTEM SHALL exit 1 with `[runner] repository not in the watch list` before any clone or write. [E]
- **FR-007**: THE SYSTEM SHALL refer to the repo only as `entry N` (`[export] entry N`).

### Reading the list

- **FR-008**: THE SYSTEM SHALL fetch only the default branch of that repo into a fresh directory with the read-only repo token, read `<folder>/.factory-ci.toml` with the existing `read_file` (regular file, no symlink, 256 KiB, UTF-8), and delete the directory on every exit path.
- **FR-009**: THE SYSTEM SHALL accept a top-level table `[export]` whose keys are `EXPORT_01`..`EXPORT_50` (two digits, upper case) and whose values are Bitwarden names (strings). The parser accepts up to 50 slots, but the watch entry's `secrets` holds at most 20 names (`watch.rs` MAX_LIST) and every mapped name must be listed there, so a real run exports at most 20 names. Any other key is refused. The pipeline parser keeps refusing every other unknown top-level key.
- **FR-010**: WHEN a key is not a slot name, a value is not a string, a name fails the name rule, or two slots map to one name THE SYSTEM SHALL refuse the whole list with `[runner] export list refused`, write nothing and print no Bitwarden name; problem lines say `slot NN` and a reason (`bad name`, `repeated name`). A key that is not a slot name is never printed. [E][B]
- **FR-011**: WHEN the file is missing THE SYSTEM SHALL exit 1 with `[runner] no .factory-ci.toml`; with no `[export]` table, `[runner] no export table`; with an empty table, `[runner] export list is empty`. Each writes nothing. [E]
- **FR-012**: THE SYSTEM SHALL keep `job` and `run` working: the file still parses for steps and `[export]` has no effect on a pipeline run. A file with `[export]` alone SHALL NOT fail with `no steps defined` in the export.
- **FR-013**: WHEN a mapped name is not in the resolved entry's `secrets` THE SYSTEM SHALL refuse the whole list (`[runner] export list refused`, `[export] slot NN: not allowed` per slot) and write nothing, so a green export never gives a pipeline that errors with "step secret not allowed". [E]

### Values

- **FR-014**: THE SYSTEM SHALL read the slot values from standard input, a JSON object of string values built by one workflow step from the fifty `EXPORT_NN` entries, after the list is known, and keep only mapped slots. Every child starts with a cleared environment plus an allowlist (feature 008). WHEN the input is missing, empty, over 1 MiB, not an object, has a non-string value or a repeated key THE SYSTEM SHALL exit 1 with `[runner] export secrets unreadable` and write nothing. [E]
- **FR-015**: WHEN a mapped slot has no key or an empty value THE SYSTEM SHALL count it `skipped`, print `[export] slot NN: empty`, process the others, write nothing for it. A skipped slot does not make the exit 1.
- **FR-016**: THE SYSTEM SHALL never read an unmapped slot, `github_token` or any other key.
- **FR-017**: A kept value SHALL pass `store::usable_secret` (the pipeline reader's rule: control characters refused, no surrounding whitespace on a single line, at most 32,768 bytes, every non-blank line at least 8 characters trimmed), and SHALL be at most 25,000 characters with no NUL. A failing value counts failed with `[export] slot NN: too short` (a line under 8), `too long` (over 25,000 characters or 32,768 bytes) or `refused` (anything else, including a trailing newline). 8 passes, 7 fails, per line. [E][B]

### Writing

- **FR-018**: THE SYSTEM SHALL choose the target project from the source entry: `FACTORY_CI_BWS_PROJECT`, or `FACTORY_CI_BWS_PROJECT_DOCKER` when the entry has `allow_docker`. A missing or invalid project id for that choice exits 1 with `[runner] export project unusable` before any write. One target per run; no input chooses it.
- **FR-019**: THE SYSTEM SHALL read the watch list and the clone token with `BWS_ACCESS_TOKEN` (read) from `FACTORY_CI_BWS_PROJECT`, and list, create and edit in the target project with `BWS_ACCESS_TOKEN_EXPORT` (write); no `bws` call carries both tokens (contract table). Rows keep key, id and value for one comparison.
- **FR-020**: WHEN exactly one key matches a name exactly (case-sensitive) and the stored value differs THE SYSTEM SHALL run `secret edit` (`updated`); when equal, write nothing (`unchanged`); when none matches, `secret create` in the target project (`created`). `secret edit` keeps one project link only; the list cannot show others, so the quickstart says to keep each key in one project and the first-run check confirms it.
- **FR-021**: WHEN two or more keys match a name THE SYSTEM SHALL count it failed (`[export] slot NN: ambiguous`) and write nothing for it. [E]
- **FR-022**: THE SYSTEM SHALL contain no call to `secret delete` and no path that removes or renames a key.
- **FR-023**: WHEN a write fails THE SYSTEM SHALL count that slot failed (`[export] slot NN: write failed`), keep going, and exit 1 after the last slot. Written slots stay written. [E]
- **FR-024**: WHEN `dry_run` is true THE SYSTEM SHALL make the one list call and no create or edit call, and print `[export] dry run: would create N, would update M, unchanged U, skipped S, failed K`. Exit 0 only when K is 0. The list uses the write token (the comparison needs the values), so a dry run is no safer for the token, only for the data.
- **FR-025**: THE SYSTEM SHALL print exactly one count line, `[export] created N, updated M, unchanged U, skipped S, failed K`, the five numbers summing to the mapped slots. K above 0 gives exit 1. [B]

### Limits

- **FR-026**: Each `bws` call SHALL time out after 30 seconds. A 400, 401 or 403 gives `[runner] secret store rejected the access token`; a failed list gives `[runner] secret store unreachable`. Writes are not retried.
- **FR-027**: THE SYSTEM SHALL NOT retry a failed write. The slot counts failed and a rerun converges (upsert is idempotent).
- **FR-028**: THE SYSTEM SHALL rely on the workflow `timeout-minutes: 10` as the only run limit. No runner deadline, no circuit breaker. A killed job leaves written slots written and prints no count line; the rerun finishes the rest.

### Output and secrecy

- **FR-029**: Every printed line SHALL pass the closed grammar of `log.rs` (`Log::fault`, `public_form`), which gains only: `[export] entry N`, `[export] slot NN: <reason>` (`empty`, `ambiguous`, `too short`, `too long`, `refused`, `bad name`, `repeated name`, `not allowed`, `write failed`; `NN` two digits), the count line, the dry-run line, and the fixed faults of FR-004, FR-006, FR-010, FR-011, FR-014, FR-018, FR-026. No line holds a Bitwarden name, value, repo, folder or project id. Slot names are public by design.
- **FR-030**: THE SYSTEM SHALL print slot numbers and counts only, so a value never reaches the output because no line outside the closed grammar prints. The redactor is seeded with both tokens and the repo token as a second guard; values are not seeded, since a value equal to a grammar word would mask a count line. `bws` stdout and stderr are captured and discarded. A file read error maps to a fixed fault, never passing the OS text on.
- **FR-031**: THE SYSTEM SHALL write no value to disk, cache, artifact, job summary, output or `GITHUB_ENV`. The value reaches `bws` as an argument (T4) and nowhere else.
- **FR-032**: THE SYSTEM SHALL run in the environment `factory-ci-export`, `permissions: {}` at both levels, concurrency group `factory-ci-export` with `cancel-in-progress: false`, pinned actions (none planned).
- **FR-033**: THE SYSTEM SHALL run the container with `--user`, `--cap-drop ALL`, `--security-opt no-new-privileges`, `--read-only`, a 256 MiB tmpfs on `/tmp`, `--ulimit core=0`, `--memory 1g`, `--pids-limit 128` and only named `-e` variables. A reviewer reads this in one file; the lint does not check it.
- **FR-034**: THE SYSTEM SHALL have a workflow test (`tests/export_workflow.rs`) that asserts, case-insensitively: one trigger; the `secrets` context only as `secrets.BWS_ACCESS_TOKEN`, `secrets.BWS_ACCESS_TOKEN_EXPORT` and `secrets.EXPORT_01`..`50`, each once, and no `toJSON(secrets` in any file of `.github/workflows/`; `environment: factory-ci-export`, the `main` guard, `permissions: {}` and `timeout-minutes: 10`; no docker socket, artifact, cache or `set -x`; exactly two steps, secrets only in the last, none in the first's `env:`; no `${{` in a `run:` block.
- **FR-035**: THE SYSTEM SHALL preflight the image in a first step with no secret: pull `:latest` (or the pinned digest when `RUNNER_IMAGE_DIGEST` is set), resolve it to `ghcr.io/...@sha256:<64 hex>` as the tick does, and require `help` to list `export-secrets`, else fail with "runner image has no export-secrets; wait for release 0.6.0 or clear RUNNER_IMAGE_DIGEST". Step 2 runs the digest that was checked. Without the check an old image only prints usage, but both tokens would already sit in its environment. [E]

### Tests and docs

- **FR-036**: Each criterion above SHALL have a Rust unit or integration test run by the selftest workflow (`cargo test --lib`, `cargo test --test '*'`; the `list` job has the whole checkout).
- **FR-037**: `README.md` and `rust-ci-runner/README.md` SHALL describe the `[export]` slot table, the workflow inputs, the owner steps (name first in the entry's `secrets`), the argv limit, that values with a line under 8 characters or a trailing newline are refused, and that an `allow_docker` entry exports to the docker project; the GitHub repository description is checked. Last task.

## Key Entities

- **Slot**: a GitHub secret `EXPORT_NN`, 01 to 50. Opaque.
- **Export map**: the `[export]` table, slot to Bitwarden name. Private.
- **Source**: one watch list entry, chosen by number.
- **Slot JSON**: the object of slot values on the runner's stdin, for one run.
- **Target project**: the entry's pipeline project (default or docker).

## Interfaces

- `rust-ci-runner export-secrets --entry N [--folder PATH] [--dry-run] --work DIR`, strict like `ci` (no repeat, no value starting with `--`).
- Pipeline file: `[export]` with `EXPORT_NN = "NAME"` pairs.
- Workflow `.github/workflows/factory-ci-export.yml`, two steps. Environment secrets `BWS_ACCESS_TOKEN` (read), `BWS_ACCESS_TOKEN_EXPORT` (write), `EXPORT_01`..`EXPORT_50`. Variables `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_DOCKER`, optional `FACTORY_CI_BWS_SERVER_URL`.

## Owner actions

0. Count Bitwarden machine accounts (free plan 3; `BWS_ACCESS_TOKEN` and `BWS_ACCESS_TOKEN_DOCKER` use 2). Create the export account as the third, or delete one you do not use. Never add a second token to an existing account.
1. Back up the project(s) the export will write (Bitwarden export). The upsert has no undo.
2. Give the export account "Can read, write" on the default project, and on the docker project if an `allow_docker` entry will export. Token with a 30 day expiry.
3. Create the Environment `factory-ci-export`: deployment branches `main` only, the owner as required reviewer; read the settings back.
4. Add the Environment secrets `BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_EXPORT`, `EXPORT_01`... and the variables (the same project ids `factory-ci` uses). Keep repo-level and organization-level secrets free of anything a branch outside the Environment should not see.
5. For each new name: add it to the entry's `secrets` in `FACTORY_CI_REPOS` and set `secret_branches` (a Bitwarden edit), then add it to `[export]`.
6. Tag protection for `rust-ci-runner-v*`. No `main` ruleset is required (owner decision).
7. Confirm the Bitwarden value limit (SDK figure 25,000 characters).

## Threat notes

- **T1, `source`**: attacker-shaped text on a public page. Now digits only, checked before any call. The step header also prints `SOURCE`, `FOLDER`, `DRY_RUN` and the project variables (not secret; accepted).
- **T2, header**: no `toJSON(secrets)`; the step names fifty slots and two tokens. The first dry run reads the header back.
- **T3, mapping**: the source repo's writer picks slot to name, within names the entry already lists. Reserved names are refused. With outside writers on a watched repo, add a per-entry slot allowance variable (upgrade path, not built).
- **T4, argv**: the value sits in the process list of the VM under 30 s per write. No untrusted step, discarded VM. Accepted. The host step and docker client hold values and tokens for the step; same trust.
- **T5, write token**: it can write every key in the target project, including `FACTORY_CI_REPOS` and `FACTORY_CI_TOKEN` if it leaks; the exporter refuses `FACTORY_CI*` names, the Environment is `main`-only with a reviewer and a 30 day token, and the read token already reads `FACTORY_CI_TOKEN`. Both tokens share the container; each `bws` call holds one. Anyone who can push `main` can edit the workflow: no ruleset by owner decision.
- **T6, fork and PR**: no PR trigger.
- **T7, counts**: the count line shows how many slots are mapped; `slot NN: empty` shows which positions hold a value. Accepted.
- **T8, always upsert has no undo**: a stale GitHub value replaces a newer Bitwarden one; the dry run shows counts, not which name. Controls: backup, dry run first, reviewer.
- **T9, image**: `:latest` with both tokens (owner decision); the FR-035 preflight and tag protection compensate.

## Edge case answers

- Inputs: handled (FR-004, FR-005, FR-009, FR-010, FR-017, boundaries 7/8, 25,000/25,001, 50 slots, 128/129).
- State: handled (create, rerun quiet, partial failure by rerun, older files, old image).
- Time and concurrency: handled (30 s per call, 10 minute job, one running and one pending dispatch; wait for each run).
- Resources: step environment of up to fifty values is limited by the OS (about 2 MiB); keep the total under 512 KiB; stdin cap 1 MiB.
- Permissions: handled (FR-002, FR-006, FR-013, FR-016, FR-032, T1 to T9).
- UI: N/A.

## Success Criteria *(mandatory)*

- **SC-001**: After the first week the owner rotates a listed step secret by the workflow with no Bitwarden UI session in 3 of 3 cases. A new name needs one watch-list edit first (Owner actions 5). Measured by the owner's note and run history.
- **SC-002**: A second dispatch with unchanged values prints `created 0, updated 0, unchanged N, skipped 0, failed 0` and the fake `bws` records zero write calls.
- **SC-003**: A hostile test with markers in `source`, folder, file, slot JSON and bws output finds zero markers in stdout, stderr, files and artifacts.
- **SC-005**: No `.github/workflows/` file contains `toJSON(secrets`, and the export workflow uses `secrets` only as FR-034 allows.
- **SC-006**: Unit tests, integration tests and the lint pass before merge. No build runs on the low-memory VM that wrote this spec.

## Assumptions

- Feature 013 is on `main` and in this branch: the watch list, `ci --entry N`, `WatchEntry.secrets` and `allow_docker` exist.
- The runner image has `git` and `bws`; the hosted VM has `jq` (preinstalled on `ubuntu-24.04`; not run).
- An unset GitHub secret reaches `env:` as an empty string. A Bitwarden secret has one project (not verified live).
- The upsert key is the shared-key form `NAME`, never `owner/name/NAME`.

## Out of Scope

- Deleting, renaming or moving a secret; "export everything"; exporting from a repo outside the watch list.
- A schedule, a push trigger, or an export during the tick.
- Reading values from Bitwarden into GitHub.
- Per-repo keys, notes, a separate export project, a typed `owner/name` source.
- An `overwrite` input; a digest pin; retries, a deadline or a circuit breaker; a slot allowance variable.
- A Loki log, artifact or job summary; an SDK integration.
- Changing the other four workflows or any `.github/scripts/*.sh`.
