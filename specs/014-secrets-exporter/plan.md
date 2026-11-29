# Implementation Plan: Secrets exporter

**Branch**: `014-secrets-exporter` | **Date**: 2026-11-29 (revision 3) | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `specs/014-secrets-exporter/spec.md`

## Summary

One new runner subcommand, `export-secrets`, and one new manual workflow, `factory-ci-export.yml`. The workflow passes fifty opaque secrets `EXPORT_01`..`EXPORT_50` as explicit `env:` entries, turns them into one JSON object with `jq`, and pipes it into a container running the subcommand. The runner takes a watch list entry number, fetches that repo's default branch, reads `[export]` (slot to Bitwarden name) from its `.factory-ci.toml`, requires every mapped name to be listed in the entry's `secrets`, keeps only mapped values, and always upserts each into the project the pipelines read (the docker project for an `allow_docker` entry) with the pinned `bws` binary. Output is slot names and counts only.

Feature 013 is on `main` and in this branch's history (tip `38b4db9`); there is no rebase step and no merge gate on it.

## Technical Context

**Language/Version**: Rust 2021, toolchain pinned by `rust-ci-runner/rust-toolchain.toml`; bash for one workflow step.

**Primary Dependencies**: none added (`serde`, `serde_json`, `toml`, `ureq`; `bws` and `git` in the image; `jq` on the hosted VM).

**Storage**: none. The target is the entry's pipeline project in Bitwarden.

**Testing**: `cargo test --lib`, `cargo test --test '*'` (both run by `factory-ci-selftest.yml`, job `list`). No cargo or docker on the agent VM.

**Target Platform**: the runner image on a GitHub-hosted `ubuntu-24.04` VM.

**Constraints**: public repo (no Bitwarden name, value or repo name in any output); `.github/scripts/*.sh` untouched; no existing workflow edited; `no_vendor.rs` keeps `bws` and `bitwarden` out of every source file except `pipeline.rs`, `store.rs`, `ci.rs`, `engine.rs`, `main.rs`, `log.rs`.

**Scale/Scope**: at most 50 slots per run, 25,000 characters per value, job limit 10 minutes.

## Constitution Check

Gate result: passes after one amendment (T014).

| Principle | Check |
| --- | --- |
| I One home | Workflow under `.github/workflows/`, runner under `rust-ci-runner/`. Pass. |
| II Secrets source | Text allows a manual workflow "only the Bitwarden access token". The export Environment holds two tokens and the slot values. Fix: amend Principle II, MINOR 1.3.0, T014, same pull request. |
| III Nothing private in public logs | Closed grammar, slot names and counts only, no Bitwarden name, repo as `entry N`, hostile marker test (T011). Pass. |
| IV Simplicity | No dependency, no SDK, one new module. Complexity table below. |
| V Tested changes | Each FR maps to a test (Test plan). Pass. |
| VI Spec-driven | Spec, plan, tasks in `specs/014-secrets-exporter/`; `/speckit-analyze` run. Pass. |

## Architecture decision

Add `rust-ci-runner/src/export.rs` with the logic and orchestration, never naming the vendor. `store.rs` gains the only new `bws` calls and makes `usable_secret` `pub(crate)`. `ci.rs` gives two helpers a `pub(crate)` signature. `main.rs` gets the `export-secrets` arm.

Why a runner subcommand: the redactor, closed log grammar, name rule and strict parser already live in Rust; shell tests of secret handling are weaker than unit tests with a fake `bws`. Why a new workflow: the write token and slot values must not share a job with the pipeline runner and docker socket. Why slots: GitHub prints a step's evaluated `env:` block in the public log, so `toJSON(secrets)` would list every secret name; fifty explicit entries leak slot names only.

### Decisions

- **D1 Module split.** `export.rs` has no `bws` or `bitwarden` string; `store.rs` owns vendor calls; `main.rs` owns env names.
- **D2 `[export]` parse.** `File` gains `export: Option<BTreeMap<String, toml::Value>>`; the strict check is manual (keys `EXPORT_01`..`EXPORT_50`, string values). `parse` ignores it, so `job` and `run` are unchanged. `parse_export` skips `validate()` so an export-only file passes.
- **D3 argv (T4).** Keep the `bws` CLI, value on argv, serial writes, unchanged values never written, 30 s cap, cleared child environment, discarded VM. Edit uses `--value=`, create uses `--`. Rejected: the SDK crate (dependency tree, unpinned build, cannot test here), hand-written REST crypto, hiding the process list or rewriting argv. Residual risk accepted.
- **D4 stdin.** Step 2 runs `jq -n 'env | with_entries(select(.key | test("^EXPORT_[0-9][0-9]$")))' | docker run -i ...`: only slot keys reach stdin, never a token; the container gets the JSON on stdin, not in its environment. The step sets `pipefail`.
- **D5 Token per call.** Watch list and clone token: read token, `FACTORY_CI_BWS_PROJECT`. Target list, create, edit: write token, target project. Each child holds one token; the table is in `contracts/export-cli.md`.
- **D6 No retry, no deadline.** The runner keeps the 30 s cap and the 401/403 message. A failed write counts failed; upsert is idempotent, so a rerun converges. `timeout-minutes: 10` is the only run limit. A killed job prints no count line (accepted, FR-028).
- **D7 Reuse of `ci`.** `ci::identity` returns `default_branch`; `ci::fetch_ref` takes `repo`, `git_ref`, `work`; both `pub(crate)`. `job::project_dir` and `pipeline::read_file` are reused.
- **D8 Work directory.** `/tmp` of the container on a 256 MiB tmpfs; a guard deletes the checkout on every path.
- **D9 Value rule.** `value_problem` calls `store::usable_secret` after the reason checks; minimum line 8; 25,000 characters cap.
- **D10 Version.** `0.6.0` via the exact `sed` in T015; tag step after the merge.
- **D11 Target project.** The entry's pipeline project: `FACTORY_CI_BWS_PROJECT`, or `FACTORY_CI_BWS_PROJECT_DOCKER` when `allow_docker`. No export-project variable. The export account needs read and write on both when both are used. The write token can overwrite any key there (spec T5); the exporter refuses `FACTORY_CI*`, `BWS_` and the other reserved names.
- **D12 Entry's `secrets` gate.** Every mapped name must be in `WatchEntry.secrets`, else the whole list is refused. A pipeline can only use a listed name, so a green export never yields "step secret not allowed". New names are a Bitwarden edit first (quickstart step 9).
- **D13 No slot allowance.** `FACTORY_CI_EXPORT_SLOTS` was cut: solo owner, no outside writers. Upgrade path if a watched repo gets outside writers: a per-entry slot allowance variable (`ENTRY:SLOTS;...`) checked before stdin is read.
- **D14 Always upsert.** No overwrite input. Controls: the value rule, backup, dry run first, a required reviewer. `secret edit` keeps one project link; documented, and the first-run check confirms the key stays.
- **D15 `:latest`.** No digest pin. Step 1 resolves the digest and checks `help` lists `export-secrets` before step 2; without it an old image only prints usage, but both tokens would already sit in its environment.
- **D16 Protections (owner task T016).** Environment branch policy `main` only, required reviewer, read-back, tag protection `rust-ci-runner-v*`, repo and org secrets checked. No `main` ruleset (owner merges directly after green CI), so anyone who can push `main` can change the workflow; recorded in spec T5.
- **D17 Lint scope.** `tests/export_workflow.rs` has seven checks (contract). Container flags are reviewed in one file, not linted. No mutation self-test.

### Alternatives rejected

- Export inside the tick or the manual `ci`: puts the write token next to untrusted pipeline code.
- `toJSON(secrets)` with a name allowlist: names leak in the public header.
- `--values-from-env`: values stay in `docker inspect`.
- A separate export project: pipelines cannot read it (they read their own project only).
- A typed `owner/name` source, an `overwrite` input, a digest pin, retries, a deadline, a circuit breaker, a slot allowance variable: cut by owner or lead decision.

## Files

| File | Change |
| --- | --- |
| `rust-ci-runner/src/pipeline.rs` | `File.export` map, `parse_export`, `MAX_EXPORT`, `valid_export_name`, slot grammar. Tests inline. |
| `rust-ci-runner/src/store.rs` | `usable_secret` to `pub(crate)`; `Row`, `list_rows`, `create_secret`, `edit_secret`, `WriteError`. Tests in `store_tests.rs`. |
| `rust-ci-runner/src/log.rs` | New `FAULTS`; `public_form` arm for `who == "export"`. Tests inline. |
| `rust-ci-runner/src/ci.rs` | `identity` returns the default branch; `fetch_ref` loses `&Args`; both `pub(crate)`. |
| `rust-ci-runner/src/export.rs` (new) | `parse_entry`, `value_problem`, `pick_values`, `decide`, `check_listed`, `target_project`, `Counts`, `run`. |
| `rust-ci-runner/src/export_tests.rs` (new) | Unit, hostile and folder tests with fake `bws`, `git`, API. |
| `rust-ci-runner/src/lib.rs` | `pub mod export;`, `#[cfg(test)] mod export_tests;`. |
| `rust-ci-runner/src/main.rs`, `job_tests.rs`, `tests/cli.rs` | `export-secrets` arm, usage, token removal, silenced panic hook; arm test; black-box flag cases. |
| `rust-ci-runner/tests/export_workflow.rs` (new) | The seven workflow checks. |
| `rust-ci-runner/Cargo.toml`, `Cargo.lock` | Version `0.6.0`. |
| `.github/workflows/factory-ci-export.yml` (new) | The workflow. |
| `.specify/memory/constitution.md` | Principle II carve-out, 1.3.0. |
| `README.md`, `rust-ci-runner/README.md` | Last task. |

Not touched: every `.github/scripts/*.sh`, the other four workflows, `docker/`, `no_vendor.rs`.

## Contracts

`contracts/export-cli.md` (flags, stdin, env, `[export]` grammar, value rule, target project, output grammar, `bws` argv and token per call), `contracts/export-workflow.md` (shape and seven checks), `data-model.md` (entities, flow).

## Ordered steps and engineer briefs

Rules for every brief: no cargo, docker, build or test on the VM; git, cat, grep only. Never run `bws` or `bw`. Never write a value, token, Bitwarden name or real repo name (use `SECRETMARK_*`, `owner/name`, `NAME_ONE`). Tests first; a waiting test carries `#[ignore = "test-first"]`, removed with the code. No `#[allow(clippy::...)]`. Nothing holding a token or value derives `Debug`. Read a file before changing it and follow its style. Full task text is in `tasks.md`; this lists goal, files and dependencies.

- **Wave 0, owner** (parallel with all): T001, T002, T003, T016.
- **Wave A, parallel, disjoint files**:
  - T004 `pipeline.rs` `[export]` slot map. T005 `store.rs` write calls plus `usable_secret` visibility. T006 `log.rs` grammar. T007 `ci.rs` helpers. T008 `export.rs` pure core: entry parse, value rule, picks, decide, `check_listed`, `target_project`, counts. T012 `tests/export_workflow.rs` (ignored until T013). T014 constitution.
- **Wave B**: T009 `export.rs` `run` (order: flags and `folder` check before any call; watch list with the read token; owner rule and `id`; `[export] entry N`; clone token; `identity`, `fetch_ref` into a guarded dir; `read_file`, `parse_export`; `check_listed`; target project; read stdin after the list is accepted; `pick_values`; `add_secrets` with both tokens and the clone token (values are not seeded: only the closed grammar prints); target list with the write token; per slot `value_problem`, `decide`, write or count; one count line; exit 1 when any failed). Then T010 (`main.rs` arm) and T011 (hostile test) in parallel; then T017 (bad `folder` tests, same file as T011).
- **Wave C**: T013 workflow (after T010, T012), T015 version (after T010).
- **Last**: T018 docs and repo description.

A task that touches the same file as another never shares its wave: `export.rs` is T008 then T009; `export_tests.rs` is T008, T009, T011, T017 in order.

## Test plan (qa runs these)

| Requirement | Test | Where |
| --- | --- | --- |
| FR-001 to FR-003, FR-031, FR-032, FR-034, SC-005 | seven workflow checks | `tests/export_workflow.rs` |
| FR-004 | entry parse boundaries, no `bws` or `git` call | `export_tests.rs`, `tests/cli.rs` |
| FR-005 | `..`, `/abs`, `a/b`, empty, newline, `-x`: bad arguments, zero calls | `export_tests.rs` (T017) |
| FR-006, FR-007 | resolve by number, owner rule, no `id`, `entry N` only | `export_tests.rs` |
| FR-008 | fake git, link, size, UTF-8 refusals, directory removed | `export_tests.rs` |
| FR-009 to FR-012 | `parse_export` cases | `pipeline.rs` tests |
| FR-013 | name not in the entry's `secrets` refuses the list before stdin | `export_tests.rs` |
| FR-014 to FR-017 | stdin cases, `pick_values`, `value_problem` (7/8, tab, trailing newline) | `export_tests.rs` |
| FR-018 | default versus docker project, missing docker id | `export_tests.rs` |
| FR-019 to FR-025 | `decide`, scripted `bws`, token per call, counts | `export_tests.rs`, `store_tests.rs` |
| FR-026 to FR-028 | 30 s cap, 401 final, one call per failed write | `store_tests.rs`, `export_tests.rs` |
| FR-029 to FR-031, SC-003 | `public_form`, hostile markers, no `secret delete` | `log.rs`, `export_tests.rs`, `store_tests.rs` |
| FR-037 | grep of both READMEs | T018 acceptance |
| SC-001 | owner rotation note | quickstart |
| SC-006 | selftest green | CI |

Nothing in the test run needs a live Bitwarden. The first live check is the owner's, on a throwaway name.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
| --- | --- | --- | --- | --- |
| Workflow start | not main, wrong event, reviewer declines | `if:`, trigger, Environment | skipped or waiting | T012 |
| Image preflight | `latest` older than 0.6.0, pin to 0.5.0 | `help` lacks `export-secrets` | step 1 fails, no secret in a container | T012 |
| Input check | bad `source` or `folder` | `parse_entry`, `folder_name_ok` | `bad arguments`, exit 1, no call | T008, T010, T017 |
| Watch list, resolve | store down, token rejected, no entry, no `id` | `fetch_json`, list scan | fixed fault, no clone | T009 |
| Identity, clone | API 404, id differs, branch empty, git fails | `identity`, `fetch_ref` | fixed fault, detail dropped | T007, T009 |
| Read file | missing, link, over 256 KiB, not UTF-8, bad TOML | `read_file`, `parse_export` | fixed fault, nothing written | T004, T009 |
| Name check | name not in the entry's `secrets` | `check_listed` | `export list refused`, nothing written | T008, T009 |
| Target project | id missing or not a UUID | `valid_project` | `export project unusable` | T009 |
| Stdin | missing, empty, over 1 MiB, bad JSON, repeated key | `serde_json` | `export secrets unreadable`, nothing written | T009 |
| Step start | environment over the OS limit, `jq` missing | step exit before runner output | job red | quickstart row |
| Value | short line, tab, trailing newline, NUL, too long | `value_problem` | slot failed, others go on, exit 1 | T008 |
| List target | 401/403, timeout, not a list | `list_rows` | rejected or unreachable fault, nothing written | T005, T009 |
| Write | create or edit fails | `WriteError` | `write failed`, others go on, no retry, rerun converges | T009 |
| Create timed out but succeeded | key exists on rerun | list shows the key | rerun reads `unchanged` or `updated` | T009 |
| Job | over 10 minutes | `timeout-minutes` | killed, written slots stay, no count line | T012 |
| Stale GitHub value | older value replaces newer | dry run `would update` above expectation | owner stops; backup restores | quickstart |
| Multi-linked secret edited | extra project links dropped | not detectable | documented, first-run check | quickstart |
| Cleanup | panic or early return | guard `Drop` | directory removed | T009 |

## Pre-mortem

Five likeliest causes of a broken ship, and what prevents each:

1. **A Bitwarden name or value reached the public log.** No `toJSON(secrets)` (T012), slot names as the only identifiers, closed grammar, no `Debug` on value types, redactor seeded, `bws` output dropped, hostile test with a name marker (T011), silenced panic hook (T010), header read-back on the first dry run.
2. **A green run, then a pipeline errors "step secret not allowed" or reads stale data.** `check_listed` refuses unlisted names (T008, T009); quickstart step 9 puts the name in the entry first.
3. **Values land in a project the pipeline does not read.** The target is derived from the entry (`allow_docker`), tests T008 and T009; no separate project exists.
4. **An upsert replaced a good value.** Same value rule as the reader, backup, dry run first, reviewer. No undo remains.
5. **The first live write used the wrong `bws` argv or token.** Argv shapes pinned by stub tests and confirmed by the throwaway write; token per call tested (I12).

Runner-ups: a second dispatch racing the first (concurrency group; a third cancels the pending one, wait); an old image (step 1); a typo in `[export]` (strict parser).

## Invariants (qa turns these into property tests)

- I1 `created + updated + unchanged + skipped + failed == mapped slots`, for any mix of outcomes.
- I2 No `bws` call has `delete` in its argv; no source line has `secret delete`.
- I3 stdout and stderr hold no substring of any value, token or Bitwarden name, and no base64 form.
- I4 Same input twice, same stored state: the second run makes zero create and zero edit calls.
- I5 A name failing `valid_secret_name` or the uppercase rule, a key that is not a slot, a repeated name, or a name the entry does not list never reaches a write; the list is refused whole.
- I6 No write is repeated within a run (no retry).
- I7 Dry run makes no create or edit call.
- I8 Every written value passes `store::usable_secret`, has at most 25,000 characters and no NUL.
- I9 The checkout directory does not exist after `run` returns, on every path.
- I10 `parse` of any file is equal with and without an `[export]` table.
- I11 An entry that is not on the list never reaches `git` or a write.
- I12 Every `bws` call carries exactly one token: watch list the read token, target calls the write token.
- I13 No output line contains a Bitwarden name; slot names (two digits, 01 to 50) are the only identifiers.
- I14 The workflow file refers to `secrets` only as the 52 named ones, and no workflow file has `toJSON(secrets`.
- I15 The target project is `FACTORY_CI_BWS_PROJECT` unless the entry has `allow_docker`.

## Edge-case checklist (feiyi-edge-cases)

- **Inputs**: handled. Entry 0/1/100/101/01 and non-numbers T008; `folder` `..`, `/abs`, `a/b`, empty, newline, `-x` T017; slot keys, names (128/129), repeats, case, reserved prefixes T004; values 7/8 per line, 25,000/25,001, NUL, tab, trailing newline, empty T008; value starting with `-` T005.
- **State**: handled. First run creates, rerun is quiet (I4), partial failure by rerun, two stored keys of one name is `ambiguous`, no `[export]` fails fixed, older files unaffected (I10), old image caught by step 1, unset slot skipped.
- **Time and concurrency**: handled. Concurrency group (one running, one pending); 30 s per call; 10-minute job; no retry or deadline by decision, rerun is safe.
- **Resources**: handled. Stdin cap 1 MiB; env size limit stops the step with no runner line (quickstart row, keep values under 512 KiB); at most 51 `bws` calls; 256 MiB tmpfs; `--memory 1g --pids-limit 128 --ulimit core=0`.
- **Permissions**: handled. Main-only guard, Environment on `main` with reviewer, `permissions: {}`, watch-list gate, `secrets` gate, token per call, tag protection. No `main` ruleset by decision (spec T5).
- **UI**: N/A, one dispatch form.

## Review assessments (devops, security, critic)

One table. Source files: `devops-review.md` (131a964), `security-review.md` (75e9946), `critic-review.md` (bdf31aa). Devops verdict: no new infrastructure beyond one Environment, one machine account and a few secrets and variables; GitHub-hosted runner, at most 10 minutes per dispatch; no observability by design (run history and the count line are the record).

| Item | Result | Where |
| --- | --- | --- |
| Devops 1, min length 8 | applied | D9, FR-017, T008 |
| Devops 2, token per call | applied | D5, contract table, I12, T005, T009 |
| Devops 3, target project | decided by lead: the pipeline project | D11, FR-018 |
| Devops should-fix 1, no undo | backup, dry run first, reviewer | quickstart, spec T8 |
| Devops 2 (image preflight) | applied | D15, FR-035 |
| Devops 3 and 4, deadline, breaker, backoff | cut by lead; job timeout and rerun | D6, FR-027, FR-028 |
| Devops 5 to 10 (concurrency, expiry, account count, reviewer, release commands, rollback order) | applied | quickstart, D10, T015, T016 |
| Security B1, names in the header | opaque slots, no `toJSON(secrets)` | Architecture, FR-034 |
| Security B2, upsert replaces a good value | always upsert by owner decision; reader value rule; multi-link documented | D9, D14, FR-017, FR-020 |
| Security S1, allowlist | cut by lead (solo owner); `secrets` gate instead; upgrade path noted | D12, D13 |
| Security S2, ruleset and protections | Environment protections and tag protection kept; `main` ruleset not required by owner | D16, T016 |
| Security S3, `:latest` | owner decision, closed | D15 |
| Security S4, container limits | applied (reviewed, not linted) | FR-033 |
| Security S5, lint bypass | essential checks only; no mutation test (lead) | D17, contract |
| Security S6, both tokens in one container | accepted; one token per call | spec T5, I12 |
| Security nits N1 to N9 | entry line has no typed name now; N7 moot; N8 hostile test; N9 fixed file-error mapping | T009, T011 |
| Critic B1, unlisted names | applied | D12, FR-013 |
| Critic B2, target project | applied (a) | D11 |
| Critic B3, stale 013 gate | removed; `[013]` marks gone | Summary, tasks |
| Critic B4, folder tests | added | T017 |
| Critic should-fix 3, 4 (short values, trailing newline) | README hints and quickstart row | T018, quickstart |
| Critic cuts 1 to 7 | all applied | spec Out of Scope |
| Not covered by any review | GitHub masking of multi-line slot values in the header; Bitwarden limits and rate behaviour; `jq` on the VM; self-approval by a sole required reviewer | R9, first dry run |

## Complexity Tracking

| Addition | Why needed | Simpler alternative rejected because |
| --- | --- | --- |
| New `export.rs` (about 400 lines) | keeps logic out of `ci.rs`, keeps `no_vendor.rs` untouched | growing `ci.rs` mixes two commands |
| Stdin for the JSON via `jq` (D4) | keeps values out of the container environment | `-e` for fifty slots leaves them in `docker inspect` |
| Fifty explicit `env:` entries | no name in the public header | any context-wide expression lists every name |
| Constitution amendment (T014) | Principle II forbids the Environment's contents | writing the workflow without it breaks a NON-NEGOTIABLE rule |

## Rollout and rollback

Order:
1. Owner tasks T001 to T003 and T016.
2. Selftest green on the branch; the owner merges to `main` directly.
3. Tag: `git tag rust-ci-runner-v0.6.0 <merge-commit-on-main> && git push origin rust-ci-runner-v0.6.0`; the release workflow builds, smoke-tests and moves `latest`.
4. Owner adds the names to the entry's `secrets`, then `[export]` to the private repo's file.
5. Back up. First dispatch with `dry_run`; read the step header and counts.
6. Throwaway write, check in the web app, delete.
7. Real names.

Rollback, in order: (1) `gh workflow disable factory-ci-export`; (2) revoke the export token and delete its machine account; (3) read the last count line; (4) restore overwritten values from the backup; (5) only then clear `RUNNER_IMAGE_DIGEST` or re-pin. A written secret stays: delete it in the web app. A pin to 0.5.0 breaks the export (step 1) and fails the `ci` run of any repo whose file has `[export]` (0.5.0 refuses an unknown key): do not add `[export]` before 0.6.0 is `latest`, and remove it before pinning.

## Open risks

- R1 argv exposure (T4), accepted.
- R2 `bws` argv shapes unverified (never run); the throwaway write is the check.
- R3 A killed job (10-minute limit) prints no count line; written slots stay, rerun finishes.
- R4 Step environment over the OS limit: the step fails to start. Keep values under 512 KiB.
- R5 Old runners refuse `[export]`: the Rollout order matters.
- R6 The Bitwarden value limit is only known from the SDK (25,000); the owner confirms.
- R7 Standing note "no workflow YAML edits, toml only" (2026-11-28): one new file by the owner's brief.
- R8 The write token can overwrite every key in the target project, and with no `main` ruleset anyone who can push `main` can change the workflow. Accepted by owner and lead.
- R9 Unverified assumptions: `jq` on `ubuntu-24.04`, GitHub masks every line of a multi-line slot value, a sole required reviewer can approve their own run, a Bitwarden secret has one project.
- R10 An `allow_docker` entry exports to the docker project only; one run has one target.
