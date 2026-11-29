# Feature Specification: Secrets exporter, from GitHub Actions secrets into Bitwarden

**Feature Branch**: `014-secrets-exporter`

**Created**: 2026-11-29

**Status**: Draft (revision 2: opaque slots, always upsert, `:latest`; devops and security reviews folded in)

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

Paste each value once as a GitHub Actions secret named `EXPORT_01` to `EXPORT_50` in the `factory-ci-export` environment of `sudtanj/infrastructure`. In a project's `.factory-ci.toml` in the private repo, add `[export]` and map a slot to the Bitwarden name it should get: `EXPORT_01 = "NAME_ONE"`. Run the workflow `factory-ci-export` by hand, name the source (use its watch list entry number) and the folder, and the runner copies each mapped slot into one Bitwarden project: it creates what is missing and updates what differs, always. Empty slots are skipped and counted, nothing is deleted, and the public log shows slot names and counts only, never a Bitwarden name. A dry-run input shows what would change, as counts, without writing.

## Clarifications

### Session 2026-11-29 (owner decisions, final)

- Q: What does the file in the private repo hold? -> A: Secret names only, never values (revision 2: slot to name map).
- Q: Where do values come from? -> A: GitHub Actions secrets the owner adds to `sudtanj/infrastructure`.
- Q: When does the copy happen? -> A: When the owner runs the workflow by hand. Never on the tick or a schedule.
- Q: What happens on a name clash? -> A: Upsert. An existing secret of that name is updated. A name not in the file is never deleted.

### Session 2026-11-29 (coordinator follow-up, repo input)

- Q: Which repo does the export read? -> A: The manual workflow takes a required input that names the source repo, as `owner/name`. The runner reads `[export]` from that repo's `.factory-ci.toml` on its default branch. Values and upsert are unchanged.


### Session 2026-11-29 (owner decisions, revision 2, final; they replace the matching lines above)

- Q: Does the public log show the names of the secrets? -> A: No. Opaque slots instead of `toJSON(secrets)`. The values live in GitHub secrets `EXPORT_01` to `EXPORT_50`, each passed to the export step as its own `env:` entry. The file in the private repo maps slot to Bitwarden name (`EXPORT_01 = "NAME_ONE"`). The public log shows slot names only. The count is 50: the same ceiling as the old list limit, and a larger count only lengthens the workflow file.
- Q: Empty slots? -> A: Skipped and counted (`skipped S`), not a failure.
- Q: Overwrite? -> A: Always upsert. A key that exists with a different value is updated. There is no `overwrite` input. The value check of the pipeline reader (`usable_secret`, minimum line length 8) applies to every value, so an export never writes what a step then refuses.
- Q: Image pin? -> A: `:latest`, no digest pin, as for every other runner workflow (owner decision, security review S3 closed). The workflow still checks that the pulled image lists `export-secrets` before any secret reaches a container.

### Session 2026-11-29 (product calls, no owner answer needed)

- The `source` input also accepts a watch list entry number (1 to 100), because a repo name typed into a dispatch input shows on the public run page (013, accepted leak L5). The owner uses the number for private repos. The name form stays as asked.
- Only repos in the watch list (`FACTORY_CI_REPOS`, 013) are accepted. An own-account repo outside the list is not.
- Bitwarden names are refused by `valid_secret_name` in `pipeline.rs` (covers `BWS_`, `FACTORY_CI`, `GITHUB_`, `ACTIONS_`, `RUNNER_`, `BITWARDEN`) plus `^[A-Z_][A-Z0-9_]{0,127}$`. One function decides, so every exported name is usable as a step secret, and the exporter can never write `FACTORY_CI_REPOS` or `FACTORY_CI_TOKEN`.
- The infra owner, not the source repo's writer, decides which slots a source may use: variable `FACTORY_CI_EXPORT_SLOTS` (security review S1, adapted to slots). Any mapped slot outside the allowance refuses the whole list.
- `[export]` is checked by the strict pipeline parser, not a new one. A bad `[export]` refuses the whole list (nothing is written). Per-slot isolation applies after that, to values and writes only.
- The `bws` CLI takes the value as an argument. Its `secret create` and `secret edit` have no stdin, file or environment option (source of `bitwarden/sdk-sm`, read on 2026-11-29; not run). See Threat notes T4.
- The count line gains `unchanged U` and `skipped S`. A value equal to the stored one is not written.
- The workflow is a new file, not an input on the manual `ci` workflow, so the write token and the slot values never share a job with the pipeline runner.
- The workflow is one new YAML file. The standing note "no workflow YAML edits, toml only" (2026-11-28) conflicts with a workflow-only trigger. This brief names a manual workflow in `sudtanj/infrastructure`, so the new file is in scope, and no existing workflow file changes.
- The target project is the single id in `FACTORY_CI_BWS_PROJECT_EXPORT`: no workflow input, no per-repo choice. See Owner actions 5 for the separate-project question.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Copy mapped slots into Bitwarden (Priority: P1)

The owner maps slots in the project's `.factory-ci.toml`, adds the values as Actions secrets, runs the workflow and sees `created N, updated M, unchanged U, skipped S, failed K`.

**Why this priority**: it is the whole request.

**Independent Test**: runner unit tests with a fake `bws` and a fake slot JSON; a Rust test of the workflow file.

**Acceptance Scenarios**:

1. **Given** two mapped slots with values and neither name in the project, **When** the export runs, **Then** the line is `created 2, updated 0, unchanged 0, skipped 0, failed 0` and exit 0.
2. **Given** the same run again with the same values, **When** the export runs, **Then** `created 0, updated 0, unchanged 2, skipped 0, failed 0` and no write call was made.
3. **Given** one value changed, **When** the export runs, **Then** one `updated` and the other `unchanged`. The update needs no flag.
4. **Given** the project holds a key that no slot maps to, **When** the export runs, **Then** that key is untouched and no delete call exists in the code path.

### User Story 2 - A wrong source, list or value fails safe (Priority: P1)

A typo, a missing slot, a hostile input or a bad file stops or isolates the failure without a leak.

**Why this priority**: the workflow holds a write token and every exportable value.

**Independent Test**: a hostile test with marker strings in the input, the file, the slot JSON and bws output. No marker appears in stdout, stderr, the log, a file or an artifact.

**Acceptance Scenarios**:

1. **Given** a `source` that fails the format check, **When** the workflow starts, **Then** it exits 1 before any bws call or clone, with `[runner] bad arguments`.
2. **Given** a well-formed `source` that names no watch list entry, **When** the export runs, **Then** it exits 1 with `[runner] repository not in the watch list` before any clone or write.
3. **Given** a mapped slot with an empty value, **When** the export runs, **Then** the other slots are processed, the line `[export] slot 03: empty` appears, `skipped` counts it, and the exit is 0 when nothing failed.
4. **Given** a slot value of 7 characters, with a trailing newline, or with a tab, **When** the export runs, **Then** that slot counts failed (`too short` or `refused`), nothing is written for it and the others go on.
5. **Given** a mapped slot outside the allowance of `FACTORY_CI_EXPORT_SLOTS` for this source, **When** the export runs, **Then** it exits 1 with `[runner] export list refused` before any write.

### User Story 3 - See the effect before writing (Priority: P2)

The owner sets `dry_run` and reads what would change, as counts.

**Independent Test**: dry run with a fake bws that records calls; zero create and edit calls.

**Acceptance Scenarios**:

1. **Given** `dry_run` is true, **When** the export runs, **Then** it prints `[export] dry run: would create N, would update M, unchanged U, skipped S, failed K` and makes no write call.

## Edge Cases

- `source` empty, 0, 101, `a/b/c`, `owner/..`, `owner/name` with a trailing dot or newline, mixed case, a leading `-`, 141 characters, Unicode, a URL.
- The repo is not found, the token cannot read it, or its default branch is empty.
- `.factory-ci.toml` is missing, is a symlink, is not UTF-8, is over 256 KiB, has invalid TOML, or has an unknown key.
- `[export]` is absent, empty, has a key that is not `EXPORT_01` to `EXPORT_50` (`EXPORT_00`, `EXPORT_51`, `EXPORT_1`, lowercase), maps a slot to a non-string, maps two slots to one name, uses a lowercase name, a refused prefix, a name of 128 characters (passes) or 129 (refused). All 50 slots mapped passes.
- A mapped slot is empty or unset. An unmapped slot holds a value (ignored, never read).
- The project already holds two keys with the same name. A write fails halfway. A dispatch while another is running.
- A value has a line under 8 characters (7 fails, 8 passes), a tab, a trailing newline, surrounding whitespace, NUL, is multi-line, is over 25,000 characters.
- Bitwarden answers 401 or 403, times out, answers 429 or returns something that is not a JSON list. A `create` times out after it succeeded. Three transient write failures in a row. The 8-minute deadline passes mid-run.
- The slot JSON is missing, not JSON, over 1 MiB, or the step cannot start because the environment is too large.
- A token or `FACTORY_CI_BWS_PROJECT_EXPORT` is missing or not a UUID, or `FACTORY_CI_EXPORT_SLOTS` is missing or malformed.
- A Bitwarden secret that is linked to more than one project and is edited (see FR-020).

## Requirements *(mandatory)*

Each requirement is a check for the engineer and QA. `[E]` marks an error criterion, `[B]` a boundary criterion.

### Trigger and input

- **FR-001**: WHEN the event is anything but `workflow_dispatch` THE SYSTEM SHALL NOT start the workflow (no `schedule`, `pull_request`, `pull_request_target`, `push`, `workflow_run`). The file contains exactly one trigger, `workflow_dispatch`.
- **FR-002**: WHEN the workflow runs on a ref other than `refs/heads/main` THE SYSTEM SHALL end before the step that reads secrets. [E]
- **FR-003**: THE SYSTEM SHALL expose exactly these inputs: `source` (required, no default), `folder` (default `.`), `dry_run` (boolean, default false). Each reaches the runner through `env:`; no `${{ }}` sits inside a `run:` block. The workflow has no `run-name`.
- **FR-004**: WHEN `source` matches neither `^[1-9][0-9]?$|^100$` (an entry number) nor `^[A-Za-z0-9-]{1,39}/[A-Za-z0-9._-]{1,100}$` with no `..`, a name part that is `.`, and no leading or trailing `-` in the owner part THE SYSTEM SHALL exit 1 with `[runner] bad arguments` before any `bws` call or clone, and SHALL NOT echo the value. [E][B]
- **FR-005**: WHEN `folder` is not `.` or a name that passes the existing `folder_name_ok` THE SYSTEM SHALL exit 1 with `[runner] bad arguments` before any `bws` call. [E]
- **FR-006**: WHEN `source` is well formed THE SYSTEM SHALL resolve it to one entry of `FACTORY_CI_REPOS` (a number is an entry position; a name matches `repo` case-insensitively), apply the owner rule and require an `id`. WHEN no entry matches, the owner differs from `GITHUB_REPOSITORY_OWNER`, or the entry has no `id` THE SYSTEM SHALL exit 1 with `[runner] repository not in the watch list` before any clone, and before any write call. [E]
- **FR-007**: THE SYSTEM SHALL refer to a resolved repo only as `entry N`, and SHALL print the line `[export] entry N` only when the source was given as an entry number, so a typed name is never tied to its list position on the public page.

### Reading the list

- **FR-008**: WHEN the entry resolves THE SYSTEM SHALL fetch only the default branch of that repo into a fresh directory with the read-only repo token, read `<folder>/.factory-ci.toml` with the existing `read_file` (regular file, no symlink, 256 KiB, UTF-8), and delete the directory on every exit path.
- **FR-009**: THE SYSTEM SHALL accept a top-level table `[export]` in `.factory-ci.toml` whose keys are slot names `EXPORT_01` to `EXPORT_50` (two digits, upper case) and whose values are Bitwarden names (strings). Any other key, at any level, is refused. The pipeline parser keeps refusing every other unknown top-level key.
- **FR-010**: WHEN a key is not a slot name, a value is not a string, a name fails the name rule of Clarifications, or two slots map to one name THE SYSTEM SHALL refuse the whole list with `[runner] export list refused`, write nothing and print no Bitwarden name; the problem lines say `slot NN` and a reason only (`bad name`, `repeated name`, `not allowed`). A key that is not a slot name is never printed. [E][B]
- **FR-011**: WHEN the file is missing THE SYSTEM SHALL exit 1 with `[runner] no .factory-ci.toml`; WHEN it has no `[export]` table, `[runner] no export table`; WHEN the table is empty, `[runner] export list is empty`. Each writes nothing. [E]
- **FR-012**: THE SYSTEM SHALL keep the tick's `job` and `run` working: the same file still parses for pipeline steps, and `[export]` has no effect on a pipeline run. The rule "no steps defined" SHALL NOT block the export of a file that holds `[export]` alone.
- **FR-013 (security S1)**: THE SYSTEM SHALL read the variable `FACTORY_CI_EXPORT_SLOTS`, form `ENTRY:SLOTS` groups separated by `;`, where `SLOTS` is a comma list of two-digit slot numbers or ranges `NN-NN` (example `3:01-10;5:11-12`). The mapped slots must all lie in the group of the resolved entry. WHEN the variable is missing, empty or malformed THE SYSTEM SHALL exit 1 with `[runner] export allowlist unusable`; WHEN the entry has no group or a mapped slot lies outside it, `[runner] export list refused` with `slot NN: not allowed` lines. Nothing is written. The infra owner sets the variable; the source repo cannot. [E]

### Values

- **FR-014**: THE SYSTEM SHALL read the slot values from standard input, a JSON object of string values built by one workflow step from the fifty `EXPORT_NN` env entries, read the input only after the list is known, and keep only the mapped slots. Every child starts with a cleared environment plus an allowlist (feature 008, FR-012). WHEN the input is missing, empty, over 1 MiB, not a JSON object or has a non-string value THE SYSTEM SHALL exit 1 with `[runner] export secrets unreadable` and write nothing. [E]
- **FR-015**: WHEN a mapped slot has no key in the JSON or its value is empty THE SYSTEM SHALL count it `skipped`, print `[export] slot NN: empty`, process the others and SHALL NOT write an empty value or fall back to a stored one. A skipped slot does not make the exit code 1.
- **FR-016**: THE SYSTEM SHALL never read a slot that is not mapped. WHEN the input repeats a key (a malformed input) THE SYSTEM SHALL treat the input as unreadable (FR-014).
- **FR-017**: A kept value SHALL pass the pipeline reader's own rule, the same function `store::usable_secret` (control characters refused, no surrounding whitespace on a single line, at most 32,768 bytes, every non-blank line at least 8 characters after trimming), and SHALL be at most 25,000 characters and hold no NUL. WHEN a value fails THE SYSTEM SHALL count it failed with `[export] slot NN: too short` (a non-blank line under 8 characters), `too long` (over 25,000 characters or 32,768 bytes) or `refused` (anything else). 8 characters passes, 7 fails, per line. [E][B]
- **FR-018**: THE SYSTEM SHALL never read `github_token` or any key but a mapped slot.

### Writing

- **FR-019**: THE SYSTEM SHALL read the target project with `secret list`, using the write-capable token `BWS_ACCESS_TOKEN_EXPORT` and the project id `FACTORY_CI_BWS_PROJECT_EXPORT` (validated as `valid_project`), and SHALL keep only each key, id and value from the answer for one comparison. The watch list and the clone token come from `FACTORY_CI_BWS_PROJECT` with `BWS_ACCESS_TOKEN`. No `bws` call carries both tokens and no call uses the other call's token (see the contract table).
- **FR-020**: WHEN exactly one key matches a Bitwarden name exactly (case-sensitive) and the stored value differs THE SYSTEM SHALL run `secret edit` for that id (`updated`), with no flag. WHEN the value is equal it SHALL NOT write (`unchanged`). WHEN no key matches it SHALL run `secret create` in the target project (`created`). `secret edit` keeps one project link only (the old secret's `project_id`); the list answer cannot show other links, so the exporter cannot detect them. Decision: document, do not guess. The quickstart says to keep every exported key linked to the target project alone, and the first-run check confirms the key stayed in the project after an `updated`.
- **FR-021**: WHEN two or more keys match a name THE SYSTEM SHALL refuse that name (`[export] slot NN: ambiguous`), count it failed and write nothing for it. [E]
- **FR-022**: THE SYSTEM SHALL contain no call to `secret delete` and no code path that removes or renames a key.
- **FR-023**: WHEN a write fails THE SYSTEM SHALL count that slot failed (`[export] slot NN: write failed`), keep going, and exit 1 after the last slot. Written slots stay written. [E]
- **FR-024**: WHEN `dry_run` is true THE SYSTEM SHALL make the one list call and no create or edit call, and print `[export] dry run: would create N, would update M, unchanged U, skipped S, failed K`. A dry run exits 0 only when K is 0.
- **FR-025**: WHEN the run ends THE SYSTEM SHALL print exactly one count line, `[export] created N, updated M, unchanged U, skipped S, failed K`, where the five numbers sum to the number of mapped slots. This holds on every path after the list is accepted, including a deadline, an abort and a rejected token (the slots not reached count failed). WHEN K is greater than 0 the exit code is 1; otherwise 0. [B]

### Timeouts, retries, limits

- **FR-026**: Each `bws` call SHALL time out after 30 seconds. Every `bws` call is retried once, after a fixed 2 second pause, when it fails transiently. A 400, 401 or 403 is never retried and gives `[runner] secret store rejected the access token`. A failed retry on a list gives `[runner] secret store unreachable`. [E]
- **FR-027**: WHEN a `create` fails transiently THE SYSTEM SHALL retry only after a fresh `secret list` of the target project shows the key still absent. [E]
- **FR-028**: THE SYSTEM SHALL keep one deadline of 8 minutes from the start of the run (one `Instant`). Past it, and after 3 consecutive transient write failures, and after a rejected token, every slot not yet written counts failed (`write failed`), the count line prints, and the exit is 1. The workflow `timeout-minutes: 10` stays as the outer limit.

### Output and secrecy

- **FR-029**: Every printed line SHALL pass the closed grammar of `log.rs` (`Log::fault` and `public_form`), which gains only: the count line, the dry-run line, `[export] slot NN: <reason>` with reasons `empty`, `ambiguous`, `too short`, `too long`, `refused`, `bad name`, `repeated name`, `not allowed`, `write failed` and `NN` a two-digit slot, the `[export] entry N` line, and the fixed faults of FR-004, FR-006, FR-010, FR-011, FR-013, FR-014, FR-026. No line holds a Bitwarden name, a value, a repo, a folder or a project id. Slot names are public by design.
- **FR-030**: THE SYSTEM SHALL seed the redactor with every kept value, both Bitwarden tokens and the repo token, with their base64 forms, before any other work. `bws` stdout and stderr SHALL be captured and discarded. Error text from the file read SHALL map to a fixed fault, never passing the OS text on.
- **FR-031**: THE SYSTEM SHALL write no value to disk, set no value in a file, cache, artifact, job summary, output or `GITHUB_ENV`. The workflow has no `actions/upload-artifact`, no `actions/cache` and no `set -x`. The value reaches `bws` as an argument (T4) and nowhere else.
- **FR-032**: THE SYSTEM SHALL run in the environment `factory-ci-export`, with `permissions: {}` at both levels, a concurrency group `factory-ci-export` with `cancel-in-progress: false`, and every `uses:` pinned (none planned).
- **FR-033**: THE SYSTEM SHALL run the container with `--user`, `--cap-drop ALL`, `--security-opt no-new-privileges`, `--read-only`, a 256 MiB tmpfs on `/tmp`, `--ulimit core=0`, `--memory 1g`, `--pids-limit 128`, no backtrace or log-level variable, and only the named `-e` variables.
- **FR-034**: The workflow lint (`tests/export_workflow.rs`) SHALL assert, case-insensitively: one trigger; the `secrets` context is used only as `secrets.BWS_ACCESS_TOKEN`, `secrets.BWS_ACCESS_TOKEN_EXPORT` and `secrets.EXPORT_01` to `secrets.EXPORT_50`, each once, so `toJSON`, `toJson`, `format`, `join`, `secrets[` and any bare `secrets` fail; no `toJSON(secrets)` anywhere in `.github/workflows/`; exactly two steps, the exporting step last; the exporting step has no print command (the list is in the workflow contract), no `set -x`, no `::add-mask`, no `pipefail`; the image step has no secret in its `env:`; no `ACTIONS_STEP_DEBUG`, `ACTIONS_RUNNER_DEBUG`, `continue-on-error`, `run-name`, `always()`; no artifact, cache, summary or docker socket; the container flags of FR-033.
- **FR-035**: THE SYSTEM SHALL preflight the image in a first step that holds no secret: pull `:latest` (or the pinned digest when `RUNNER_IMAGE_DIGEST` is set), resolve it to `ghcr.io/...@sha256:<64 hex>` as the tick does, and require that `help` lists `export-secrets`. WHEN it does not, the job fails with "runner image has no export-secrets; wait for release 0.6.0 or clear RUNNER_IMAGE_DIGEST" before any secret reaches a container. The second step runs the digest that was checked. [E]

### Tests and docs

- **FR-036**: Each criterion above SHALL have a Rust unit test under `cargo test --lib` or an integration test under `cargo test --test '*'` run by the selftest workflow.
- **FR-037**: `README.md` and `rust-ci-runner/README.md` SHALL describe the `[export]` slot table, the workflow inputs, the owner actions, the argv limit and the leak of `source`; the stale README sentence about making the GHCR package public is fixed; the GitHub repository description is checked against them. This is the last task.

## Key Entities

- **Slot**: a GitHub secret `EXPORT_NN`, `NN` 01 to 50. Opaque: the secret's name says nothing about the Bitwarden name.
- **Export map**: the `[export]` table, slot to Bitwarden name. Private (the names).
- **Source**: one watch list entry, chosen by `source`.
- **Slot JSON**: the object of slot values on the runner's stdin, alive for one run.
- **Target project**: the Bitwarden project named by `FACTORY_CI_BWS_PROJECT_EXPORT`.

## Interfaces

- New subcommand: `rust-ci-runner export-secrets --entry N | --repo OWNER/NAME [--folder PATH] [--dry-run] --work DIR`. It follows the `ci` argument rules: no repeated flag, no value starting with `--`.
- Pipeline file: `[export]`, `EXPORT_NN = "NAME"` pairs, parsed by `pipeline.rs`.
- Workflow: `.github/workflows/factory-ci-export.yml`, two steps, runs the runner image. Environment secrets: `BWS_ACCESS_TOKEN` (read), `BWS_ACCESS_TOKEN_EXPORT` (write), `EXPORT_01`..`EXPORT_50`. Variables: `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_EXPORT`, `FACTORY_CI_EXPORT_SLOTS`, optional `FACTORY_CI_BWS_SERVER_URL`.

## Owner actions

0. Bitwarden, Machine accounts: count them. The free plan allows 3 and the repo already uses 2 (`BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_DOCKER`). If there are 3, delete one you do not use, or create the export account only for the run and delete it afterwards. Never add a second token to an existing account: permissions belong to the account. Projects count too (free plan: 3).
1. Back up the target project (Bitwarden export) before the first run.
2. Create a machine account with "Can read, write" on the target project only. Create its token with a 30 day expiry.
3. Create the GitHub Environment `factory-ci-export`: deployment branches `main` only, required reviewer: the owner. Read the settings back and confirm.
4. Add the Environment secrets `BWS_ACCESS_TOKEN` (the read token), `BWS_ACCESS_TOKEN_EXPORT`, and `EXPORT_01`.. for the values. Keep repository-level and organization-level secrets free of anything the export should not carry (the workflow reads only the named ones, but a branch outside the Environment sees repo-level secrets).
5. Target project. Pipelines read exported keys only from `FACTORY_CI_BWS_PROJECT` (or the docker project for `allow_docker`). Two choices, the owner picks:
   - (a) The target is the project pipelines read. Exported values are usable by pipelines. The export token can then overwrite every key there, including `FACTORY_CI_REPOS` and `FACTORY_CI_TOKEN` if it leaks (the exporter itself cannot: `FACTORY_CI*` names are refused). The README sentence "a project that holds only the four keys" changes (T017).
   - (b) A separate export project (devops review recommendation). The write token cannot touch the watch list or the clone token, and pipelines cannot read the exported values until a pipeline project points at it. Use (b) for the first dry runs and the throwaway write.
   There is no workflow input for the project and no per-repo choice.
6. Set the variables, `FACTORY_CI_BWS_PROJECT_EXPORT` as the project id (a UUID, not a name; `valid_project` refuses anything else) and `FACTORY_CI_EXPORT_SLOTS`.
7. Confirm the Bitwarden value limit (013 T002, only an SDK figure of 25,000 characters is known).
8. Add `owner/private-repo` to the watch list with an `id`, and add `[export]` to the project's `.factory-ci.toml` after release 0.6.0 is `latest`.
9. Protections (task T016): a ruleset on `main` (pull request required, force-push and deletion blocked, code-owner review for `.github/**`, `rust-ci-runner/**`, `.specify/**`), tag protection for `rust-ci-runner-v*`. The Environment secrets are only as safe as the workflow file on `main`; check the ruleset is on before the first run.

## Threat notes

- **T1, repo input**: `source` is attacker-shaped text on a public run page. Pattern check before any call, `env:` only, never echoed, resolved against the watch list. A typed repo name is public for good: use the entry number. The step header also prints `SOURCE`, `FOLDER`, `DRY_RUN` and the variables, among them the project id and `FACTORY_CI_EXPORT_SLOTS` (not secret; accepted).
- **T2, which secrets the job can see**: no `toJSON(secrets)`. The step names fifty slots and two tokens, so the repo-wide secret list never exists in the job. The step header shows slot names only (masked values). A first dry run reads the header back as a check.
- **T3, who picks the mapping**: the source repo's writer picks which slot goes to which Bitwarden name, and so can overwrite any name the rules allow. The owner limits this with `FACTORY_CI_EXPORT_SLOTS` per entry, and with branch protection on the source repo. A reordered watch list shifts entry numbers: re-check the variable after any reorder.
- **T4, argv**: `bws secret create` and `edit` take the value as an argument: it sits in the process list of the VM for under 30 seconds. No untrusted step and no pipeline container on the job; the VM is discarded. Accepted. The host bash step and the docker client hold the slot values and tokens for the step, same user, same VM, same trust.
- **T5, write token**: it can write the whole target project (see Owner actions 5). It lives in one Environment bound to `main`, with a required reviewer and a 30 day expiry. Read token and write token share the container; the child's cleared environment gives each `bws` call one token (FR-019, tested). `docker inspect` shows both tokens.
- **T6, fork and PR**: no PR trigger, so forks never get secrets.
- **T7, timing and counts**: the count line reveals how many slots were mapped, and `slot NN: empty` which positions hold a value. Accepted.
- **T8, Bitwarden names are private**: the map is the owner's data. No output holds a Bitwarden name. Slot names are public by design.
- **T9, always upsert has no undo**: Bitwarden Secrets Manager keeps no value history (treat as none). A stale GitHub value replaces a newer Bitwarden one. Controls: the dry run first (a run with `would update` above 0 when nothing was rotated stops the owner), the backup before the first run, the required reviewer.
- **T10, image**: the workflow runs `:latest` with both tokens and the values (owner decision). Compensating controls: tag protection for `rust-ci-runner-v*`, the `main` ruleset, and the preflight of FR-035.

## Edge case answers

- Inputs: handled (FR-004, FR-005, FR-009, FR-010, FR-017 boundaries 7/8 per line and 25,000/25,001; Unicode refused by the patterns).
- State: handled for first run (FR-020 create), rerun (FR-025), partial failure (FR-023, FR-027, FR-028), older files (FR-012), older runner image (FR-035).
- Time and concurrency: handled (FR-026 to FR-028, FR-032: one running and one pending dispatch; a third cancels the pending one, so wait for each run to end).
- Resources: the step environment holds up to fifty values; the OS limit for argument plus environment (about 2 MiB) can stop the step from starting, with no runner line. The stdin cap is 1 MiB. Keep the total of values under 512 KiB. At most 51 `bws` calls plus retries, bounded by the 8-minute deadline.
- Permissions: handled (FR-002, FR-006, FR-013, FR-018, FR-032, T1 to T10).
- UI: N/A, the surface is one workflow form.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: Hypothesis check. After the first week the owner adds or rotates a step secret by the workflow, with no Bitwarden UI session, in at least 3 of 3 cases. Measured by the owner's note and the run history.
- **SC-002**: The second dispatch with unchanged values prints `created 0, updated 0, unchanged N, skipped 0, failed 0` and the fake `bws` records zero write calls.
- **SC-003**: A hostile test with marker strings in `source`, folder, file, slot JSON and bws output finds zero markers in stdout, stderr, files and artifacts.
- **SC-004**: With 50 slots, one run ends before the 8-minute deadline on a normal run.
- **SC-005**: A scan of `.github/workflows/` shows no `toJSON(secrets)` and the export workflow refers to `secrets` only as FR-034 allows.
- **SC-006**: Unit tests, integration tests, the lint and its self-test pass before merge. No build runs on the low-memory VM that wrote this spec.

## Assumptions

- Feature 013 is merged: the watch list lives in `FACTORY_CI_REPOS`, `ci --entry N` and `check_owner` exist. If it is not, this feature waits.
- The runner image has `git` and `bws`; the hosted runner VM has `jq` (preinstalled on `ubuntu-24.04`).
- The default branch name comes from the GitHub API call `ci` already makes for the repo id.
- An unset GitHub secret reaches `env:` as an empty string.
- The upsert key is the secret's name alone (the shared-key form `NAME`), never `owner/name/NAME`.
- A Bitwarden secret belongs to one project (the `bws` source keeps one `project_id`); not verified live.
- The branch `014-secrets-exporter` was numbered from the local refs of the infrastructure clone; not re-checked against origin/main.

## Out of Scope

- Deleting, renaming or moving a secret, or an "export everything" mode.
- Exporting from a repo outside the watch list.
- A schedule, a push trigger, or an export during the tick.
- Reading values from Bitwarden into GitHub.
- Per-repo keys (`owner/name/NAME`), notes, or a project other than the one variable.
- An `overwrite` or `--no-update` input (owner decision: always upsert).
- A digest pin for this workflow (owner decision: `:latest`).
- A Loki log of the export, an artifact, or a job summary.
- An SDK integration (T4 names it as the later fix).
- Changing the other four workflows or any `.github/scripts/*.sh`.
