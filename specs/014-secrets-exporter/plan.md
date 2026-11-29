# Implementation Plan: Secrets exporter

**Branch**: `014-secrets-exporter` | **Date**: 2026-11-29 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `specs/014-secrets-exporter/spec.md`

## Summary

One new runner subcommand, `export-secrets`, and one new manual workflow, `factory-ci-export.yml`. The workflow pipes `toJSON(secrets)` of the Environment `factory-ci-export` into a container running the subcommand. The runner resolves `source` against the watch list, fetches the default branch of that repo, reads `[export] secrets` from its `.factory-ci.toml`, keeps only the listed values, and upserts each into one Bitwarden project with the pinned `bws` binary. Output is counts only.

The branch is stacked on `013-bitwarden-watch-list` (the 013 code is already in this branch's history, tip `38b4db9`). The pull request cannot merge before 013 does; rebase on `main` after 013 lands.

## Technical Context

**Language/Version**: Rust 2021, toolchain pinned by `rust-ci-runner/rust-toolchain.toml`; bash for one workflow step.

**Primary Dependencies**: none added. Existing: `serde`, `serde_json`, `toml`, `ureq`. The `bws` binary at `/usr/local/bin/bws` (image) and `git`.

**Storage**: none. Bitwarden project named by `FACTORY_CI_BWS_PROJECT_EXPORT` is the target.

**Testing**: `cargo test --lib`, `cargo test --test '*'` (both run by `factory-ci-selftest.yml`, job `list`). No cargo or docker on the agent VM.

**Target Platform**: the runner image on a GitHub-hosted `ubuntu-24.04` VM.

**Project Type**: CLI plus one workflow file.

**Performance Goals**: 50 names, one run under 10 minutes (SC-004). Worst case is 1 list + 50 writes + retries, each call capped at 30 s.

**Constraints**: public repo (no name, value or repo name in any output); `.github/scripts/*.sh` untouched; no existing workflow edited; `no_vendor.rs` keeps the words `bws` and `bitwarden` out of every source file except `pipeline.rs`, `store.rs`, `ci.rs`, `engine.rs`, `main.rs`, `log.rs`.

**Scale/Scope**: at most 50 names per run, 25,000 characters per value.

## Constitution Check

Gate result: passes after one amendment (T014).

| Principle | Check |
| --- | --- |
| I One home | New workflow is under `.github/workflows/`; runner code under `rust-ci-runner/`. Pass. |
| II Secrets source | Text says GitHub holds bootstrap secrets only and a manual workflow holds "only the Bitwarden access token". The export Environment holds the write token and the values to export. This is a new carve-out. Fix: amend Principle II, MINOR 1.2.0 to 1.3.0, T014, same pull request. |
| III Nothing private in public logs | Closed grammar in `log.rs`, count lines only, repo shown as `entry N`, hostile marker test (T011). Pass. |
| IV Simplicity | No dependency, no SDK, one new module. Complexity table below lists the three extras. |
| V Tested changes | Each FR maps to a test (see Test plan); tests run in the selftest `list` job. Pass. |
| VI Spec-driven | Spec, plan, tasks under `specs/014-secrets-exporter/`. `/speckit-analyze` runs before `/speckit-implement` (the lead runs it). Pass. |

Re-check after design: unchanged, still one amendment.

## Architecture decision

Add `rust-ci-runner/src/export.rs`. It holds the logic and the orchestration and never names the vendor. `store.rs` gains the only new `bws` calls (rows, create, edit). `ci.rs` gives two small helpers a `pub(crate)` signature. `main.rs` gets the `export-secrets` arm.

Why a runner subcommand and not shell in the workflow: constitution I and the owner decision prefer Rust; the redactor, the closed log grammar, the name rule and the strict parser already exist there; shell tests of secret handling are weaker than unit tests with a fake `bws`.

Why a new workflow and not an `export` input on `factory-monorepo-ci`: the write token and `toJSON(secrets)` must never share a job with the pipeline runner and docker socket (spec, Clarifications).

### Decisions

- **D1 Module split.** `export.rs` does not contain the strings `bws` or `bitwarden`. `store.rs` owns every vendor call. `main.rs` owns env names. Keeps `no_vendor.rs` unchanged.
- **D2 `[export]` parse.** `pipeline.rs` `File` gains `export: Option<Export>` with `deny_unknown_fields` on `Export`. `pipeline::parse` ignores it, so `job` and `run` are unchanged. A new `pipeline::parse_export(text)` parses the same `File`, does not call `validate()` (so a file with `[export]` alone passes, FR-012), and checks the list (50 max, no repeat, `valid_secret_name` plus `^[A-Z_][A-Z0-9_]{0,127}$`). Steps with a bad shape still fail serde, so a typo is still refused.
- **D3 T4, the argv problem.** Chosen: keep the `bws` CLI, value on argv, with five limits: writes are serial (one value on argv at a time); unchanged values are never written; each call is capped at 30 s; the child has a cleared environment; the job has no untrusted step and the VM is discarded. The value never starts an option: edit uses `--value=<VALUE>`, create puts `--` before the positionals. Rejected:
  - *Bitwarden SDK crate in the runner.* Removes argv, but adds a large dependency tree to a binary built for two musl targets, replaces a pinned and smoke-tested binary, conflicts with Principle IV, and cannot be built or run on the agent VM. Upgrade path if the owner wants it: a separate spec.
  - *Direct REST calls from Rust with `ureq`.* Secrets are end-to-end encrypted (AES-CBC with HMAC under an organization key unwrapped from the access token). That is hand-written crypto plus a token format nobody here can test against the live API.
  - *Hide the process list (`hidepid`, own PID namespace).* The only other process owner on the VM is the runner user that also owns `bws`; the container PID namespace already hides it from other containers. No gain.
  - *Wrapper that rewrites argv.* Argv is in the kernel from `exec`; a wrapper does not remove it.

  Residual risk: any process of the same user on the VM can read the value from `/proc/<pid>/cmdline` for under 30 s per write. Nothing untrusted runs there. Needs the owner's acknowledgment (Q1).
- **D4 Values arrive on stdin, not in a container env var.** The workflow step holds `toJSON(secrets)` in `env:` and runs `printf '%s' "$SECRETS_JSON" | env -u SECRETS_JSON docker run -i ...`. `printf` is a builtin, so no argv. The container never gets the JSON in its environment, so `docker inspect` and `/proc/1/environ` do not show it. The runner reads at most 1 MiB, after the list is known, keeps only listed values, drops the rest. Amends FR-013 and FR-014 (spec edited).
- **D5 Clone token from Bitwarden.** Like `ci`, the runner reads `FACTORY_CI_TOKEN` from the store with `BWS_ACCESS_TOKEN` (one list call also brings `FACTORY_CI_REPOS`). The Environment then holds only `BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_EXPORT` and the exportable values, so `toJSON(secrets)` carries fewer tokens. Amends owner action 3 (spec edited).
- **D6 Retry rule.** Reuse `store::fetch_json` (one retry, rejected token final). `FACTORY_CI_FETCH_WINDOW` and the 1-2-4-8 backoff do not exist in the runner; they are tick shell settings. Spec FR-026 edited. Writes follow FR-027 as written.
- **D7 Reuse of `ci` code.** `ci::identity` returns the repo's `default_branch` (it already reads the body). `ci::fetch_ref` takes `repo`, `git_ref`, `work` instead of `&Args`. Both `pub(crate)`. `job::project_dir` and `pipeline::read_file` are reused for the folder and the file. The watch-list chain (`watch_text`, `parse_lenient`, `keep_owner`) is repeated in three lines in `export.rs`, not extracted.
- **D8 Work directory.** `/tmp` of the container, on a `--tmpfs /tmp:rw,size=256m`. A guard struct deletes the checkout on every exit path. No docker engine is needed, so no socket is mounted.
- **D9 Output lines.** Public form for `who == "export"`: `[export] entry N`, `[export] name P: <reason>`, `[export] created N, updated M, unchanged U, failed K`, `[export] dry run: would create N, would update M, unchanged U, failed K` (the spec sentence with the `[export]` prefix every line carries). Faults go through `FAULTS` in `log.rs`.
- **D10 Version.** Bump `rust-ci-runner/Cargo.toml` and the root package entry of `Cargo.lock` to `0.6.0`: the release workflow refuses a tag that differs from `Cargo.toml`, and the workflow pulls `:latest`, which moves only after a release.
- **D11 Shell test.** The workflow check is a Rust integration test (`tests/export_workflow.rs`) reading the YAML, not a new `.github/scripts/*.sh`. It runs in the selftest `list` job with no edit to `factory-ci-selftest.yml` (its path filters already match).
- **D12 Value rule.** Spec FR-017 stands: every non-blank line at least 4 characters, no NUL, at most 25,000 characters, empty is `no value`. Blank lines inside a multi-line value pass. Known gap: step secrets later need 8 characters per line (`usable_secret`), so a 4 to 7 character value exports and then fails in a step as `unusable value`. Recorded as risk R3; the redactor derives forms from lines of 4 or more, which is why 4 is the floor.

### Alternatives rejected for the whole feature

- Export inside the tick or the existing manual `ci`: puts the write token next to untrusted pipeline code. Rejected by the spec.
- `export-secrets --values-from-env`: leaves 100+ KB of every secret in the container environment. D4.
- Shell script in `.github/scripts/`: forbidden for this feature and weaker on tests.

## Files

| File | Change |
| --- | --- |
| `rust-ci-runner/src/pipeline.rs` | `Export` struct, `File.export`, `pub fn parse_export`, `pub const MAX_EXPORT: usize = 50`, `pub fn valid_export_name`. Tests inline in its test module. |
| `rust-ci-runner/src/store.rs` | `Row {id, key}` plus value compare helper, `list_rows`, `create_secret`, `edit_secret`, `WriteError`. Tests in `store_tests.rs`. |
| `rust-ci-runner/src/log.rs` | New fault texts in `FAULTS`; `public_form` arm for `who == "export"`. Tests inline. |
| `rust-ci-runner/src/ci.rs` | `identity` returns the default branch; `fetch_ref` loses `&Args`; both `pub(crate)`. `ci_tests.rs` stays green, plus one new case. |
| `rust-ci-runner/src/export.rs` (new) | `Source`, `value_problem`, `pick_values`, `decide`, `Counts`, `run`. |
| `rust-ci-runner/src/export_tests.rs` (new) | Unit and hostile tests with fake `bws`, `git` and GitHub API. |
| `rust-ci-runner/src/lib.rs` | `pub mod export;` and `#[cfg(test)] mod export_tests;`. |
| `rust-ci-runner/src/main.rs` | `export-secrets` arm, usage text, token removal, panic hook silenced. |
| `rust-ci-runner/src/job_tests.rs` | The test about the panic-hook arms (near line 549) lists the new arm. |
| `rust-ci-runner/tests/cli.rs` | Black-box cases: bad flags exit 1 with `[runner] bad arguments`; `help` shows the command. |
| `rust-ci-runner/tests/export_workflow.rs` (new) | FR-033 checks on the YAML. |
| `rust-ci-runner/Cargo.toml`, `Cargo.lock` | Version `0.6.0`. |
| `.github/workflows/factory-ci-export.yml` (new) | The workflow. |
| `.specify/memory/constitution.md` | Principle II carve-out, version 1.3.0, sync impact comment. |
| `README.md`, `rust-ci-runner/README.md` | Last task. |

Not touched: every `.github/scripts/*.sh`, the other four workflows, `docker/`, `no_vendor.rs`.

## Contracts

See `contracts/export-cli.md` (flags, stdin, env, output grammar, exit codes, `bws` argv) and `contracts/export-workflow.md` (workflow shape and the checks). Entities in `data-model.md`.

## Ordered steps and engineer briefs

Rules for every brief: no cargo, docker, build or test on the VM; git, cat, grep only. Never run `bws` or `bw`. Never write a value, token or real repo name anywhere (use `SECRETMARK_*`, `owner/name`, `NAME_ONE`). Tests first; a test that waits for code carries `#[ignore = "test-first"]`, removed with the code. No `#[allow(clippy::...)]`. Nothing that holds a token or a value derives `Debug`. Read the file you change before you change it, and follow its style. Task IDs are in `tasks.md`.

### Wave 0, owner (parallel with everything, no code)

T001, T002, T003. Quickstart lists the clicks.

### Wave A, parallel (disjoint files)

**T004 `pipeline.rs` `[export]`.** Goal: parse `[export] secrets` strictly. Files: `rust-ci-runner/src/pipeline.rs`. Acceptance: `parse_export` returns the names in order; table missing gives `no export table`; empty list gives `export list is empty`; 51 names, a repeat, a lowercase name, a 129-character name, `BWS_X`, `PATH`, `1BAD` refuse the whole list with `name P` problems only (no name in the text); 50 names and a 128-character name pass; `[export] extra = 1` and top-level `extra = 1` still fail; a file with only `[export]` passes `parse_export` but `parse` still says `no steps defined`; a file with steps and `[export]` parses through `parse` with the same steps as before. Constraints: do not call `validate()` in `parse_export`; do not change `parse`'s result type; reuse `valid_secret_name`.

**T005 `store.rs` write calls.** Goal: list rows of the target project and write one name. Files: `rust-ci-runner/src/store.rs`, `rust-ci-runner/src/store_tests.rs`. Acceptance: `list_rows(bws, token, server, limit, project)` wraps `fetch_json` and returns `Vec<Row>` (id, key, value kept only for compare); a non-array answer is `Unreachable`; `create_secret` runs `bws secret create -o none -- KEY VALUE PROJECT`; `edit_secret` runs `bws secret edit --value=VALUE -o none -- ID` (confirm both shapes against the pinned `bws` source, `crates/bws/src/cli.rs`, by reading only; the stub test pins them); child has `env_clear` plus `PATH`, `HOME`, the token, `BWS_SERVER_URL` when valid; 30 s cap; stdout and stderr dropped; a value starting with `-` stays one argv entry after `--` or in `--value=`; errors are `WriteError::{Rejected, Failed}` with no text from `bws`; a rejected token (401/403 words, existing `rejected`) is `Rejected`. Retry rule of FR-027 stays in `export.rs`. Constraints: no `secret delete` anywhere in the file (a test greps `store.rs` for it); reuse `valid_project`.

**T006 `log.rs` grammar.** Goal: the new public lines. Files: `rust-ci-runner/src/log.rs`. Acceptance: `FAULTS` gains `repository not in the watch list`, `export list refused`, `no .factory-ci.toml`, `no export table`, `export list is empty`, `export secrets unreadable`; `public_form("export", t)` accepts exactly `entry N`, `name P: <reason>` for reasons `no value`, `ambiguous`, `too short`, `too long`, `refused`, `repeated`, `write failed`, the created line, the dry-run line (digits only in every number) and nothing else; `public_form("runner", ...)` unchanged. A test feeds markers, a long line and a newline and gets `None`. Constraints: closed grammar, digits parsed, no free text.

**T007 `ci.rs` helpers.** Goal: reuse, not copy. Files: `rust-ci-runner/src/ci.rs`, `rust-ci-runner/src/ci_tests.rs`. Acceptance: `identity(repo, want, token, s) -> Result<String, String>` returns `default_branch`; a missing, empty or non-ref-shaped default branch is an error; `ci` behavior and every existing `ci_tests` case unchanged; `fetch_ref(repo, git_ref, run_id, work, token, s)` pub(crate); a new test covers the default branch. Constraints: no behavior change for `ci`; fixed error strings stay.

**T008 `export.rs` core (pure).** Goal: the decisions, no I/O. Files: `rust-ci-runner/src/export.rs`, `rust-ci-runner/src/export_tests.rs`, `rust-ci-runner/src/lib.rs`. Acceptance, each one a test: `Source::parse` accepts `1`, `100`, `owner/name`; refuses `0`, `101`, `01`, empty, `a/b/c`, `owner/..`, trailing dot-less `.` name part, leading or trailing `-` in owner, 141 characters, Unicode, URL, newline, mixed case is accepted and compared case-insensitively later; `value_problem` gives `None`, `no value`, `refused` (NUL), `too short`, `too long` with 25,000 passing and 25,001 failing; `pick_values(json, names)` keeps listed names only, flags `ambiguous` for two keys equal ignoring case, `no value` for missing or empty, never reads `github_token` or any unlisted key; `decide(rows, name, value)` gives `Create`, `Edit(id)`, `Same` or `Ambiguous` (two or more exact-key rows); `Counts` prints the exact count and dry-run lines and `created+updated+unchanged+failed == names`. Constraints: no `bws` or `bitwarden` in this file; no `Debug` on value-holding types; no delete variant.

### Wave B (after A)

**T009 `export.rs` orchestration.** Goal: `pub fn run(args, tokens, stdin, env, seams, out, err) -> i32`. Files: `export.rs`, `export_tests.rs`. Order inside `run`: check flags (`--entry N | --repo OWNER/NAME`, optional `--folder`, `--dry-run`; no repeat, no value starting with `--`) and `valid_project` of the export project before any call; read watch list with the read token and `FACTORY_CI_BWS_PROJECT`, apply the owner rule, find the entry with an `id`, print `[export] entry N`; clone token from the store; `ci::identity`, `ci::fetch_ref` into a guarded temp dir under `--work`; `job::project_dir`, `pipeline::read_file`, `parse_export`; read stdin (cap 1 MiB, JSON object); `pick_values`; `log.add_secrets` with every kept value, both tokens and the clone token; one `list_rows` with the export token; per name `decide`, write or count; one count line; exit 1 when any failed or the dry run has failed names. Test harness: copy the stub style of `ci_tests.rs` (`bws.sh`, `git.sh`, a fake API on `api_base`); if a helper must be shared, make it `pub(crate)` and change nothing else in `ci_tests.rs`. Acceptance: scenarios US1.1 to US1.4, US2.1 to US2.3, US3.1, SC-002 (second run: zero create/edit calls recorded), FR-027 (edit retried once; create retried only after a fresh list shows the key absent), FR-023 (write fails, others continue, exit 1), 401 on list gives `secret store rejected the access token` and no write, `source` not on the list gives `repository not in the watch list` before any `git` call, directory removed on every exit path, no `secret delete` call, dry run makes one list call and no write. Constraints: no `bws` or `bitwarden` words in `export.rs`; token strings come in as parameters; a panic must not print (the caller silences the hook).

**T010 `main.rs` arm.** Files: `rust-ci-runner/src/main.rs`, `rust-ci-runner/src/job_tests.rs`, `rust-ci-runner/tests/cli.rs`. Acceptance: `export-secrets` reads `BWS_ACCESS_TOKEN` and `BWS_ACCESS_TOKEN_EXPORT` once and removes both from the process environment; `silence_panics()` first; reads `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_EXPORT`, `FACTORY_CI_BWS_SERVER_URL`, `GITHUB_REPOSITORY_OWNER` through the `env` closure; production `Seams` with the bws cap set to 30 s for this command; usage text lists the command and the new variables; the arm test in `job_tests.rs` demands `silence_panics()` in the new arm; `tests/cli.rs` shows a missing flag, a repeated flag and `--entry 0` exit 1 with `[runner] bad arguments` and no other output. Depends on T009.

**T011 hostile test.** Files: `export_tests.rs`. Acceptance (SC-003): markers in `source`, folder, file text, secrets JSON (listed and unlisted), `bws` stdout and stderr, git stderr and the API body; captured stdout, stderr, the work directory and every file under it hold none of them, base64 forms included. Also: a value equal to the stored one never reaches argv. Depends on T009; runs parallel with T010.

### Wave C

**T012 workflow test (first).** File: `rust-ci-runner/tests/export_workflow.rs`, `#[ignore = "test-first"]` until T013. Acceptance: see `contracts/export-workflow.md` "Checks". Parallel with wave A.

**T013 workflow.** File: `.github/workflows/factory-ci-export.yml`. Acceptance: T012 passes; shape per the contract. Depends on T010, T012.

**T014 constitution.** File: `.specify/memory/constitution.md`. Add to Principle II one bullet: a manual export workflow may hold exportable values and one write-scoped Bitwarden token in its own Environment, limited to `main`, and nothing else; the values go to Bitwarden, never to a log or file. Bump to 1.3.0 (MINOR), update the Sync Impact comment, `Last Amended`. Parallel with wave A. Acceptance: grep shows version 1.3.0 and the bullet.

**T015 version.** `Cargo.toml`, `Cargo.lock` to `0.6.0` (edit the root package entry with `sed`; no cargo). Acceptance: both files say 0.6.0 and the release workflow's tag check reads the same string. Depends on T010.

**T016 docs and description (last).** Files: `README.md`, `rust-ci-runner/README.md`. Acceptance: both describe the `[export]` table, the workflow inputs and what the owner does, the argv limit (T4), the public leak of a typed `source`, the Environment secrets and variables (`BWS_ACCESS_TOKEN_EXPORT`, `FACTORY_CI_BWS_PROJECT_EXPORT`), the rule not to add `[export]` before 0.6.0 is `latest`; the root README secrets and variables tables list every new name; the repo description is checked with `gh repo edit sudtanj/infrastructure --description ...`, run by the lead; grep of both READMEs finds `factory-ci-export`. Depends on every other task.

Parallel map: A = T004 T005 T006 T007 T008 T012 T014; B = T009 then T010 and T011; C = T013 and T015; last = docs. A task that touches the same file as another is never in the same wave (`export.rs` is T008 then T009; `export_tests.rs` is T008, T009, T011 in order).

## Test plan (qa runs these)

| Requirement | Test | Where |
| --- | --- | --- |
| FR-001, FR-002, FR-003, FR-032, FR-033, SC-005 | workflow checks | `tests/export_workflow.rs` |
| FR-004, FR-005 | `Source::parse`, folder check, no `bws` or `git` call recorded | `export_tests.rs` |
| FR-006, FR-007 | resolve by number and name, owner rule, no `id`, output names only `entry N` | `export_tests.rs` |
| FR-008 | fake git, link and size and UTF-8 refusals, directory removed | `export_tests.rs` |
| FR-009 to FR-012 | `parse_export` cases | `pipeline.rs` tests |
| FR-013 to FR-018 | `pick_values`, `value_problem`, stdin cases | `export_tests.rs` |
| FR-019 to FR-025 | `decide`, scripted `bws`, counts | `export_tests.rs`, `store_tests.rs` |
| FR-026 to FR-028 | stub timing and exit codes; 401 final; create retry after fresh list | `store_tests.rs`, `export_tests.rs` |
| FR-029 to FR-031, SC-003 | `public_form`, hostile markers, no `secret delete` text | `log.rs` tests, `export_tests.rs`, `store_tests.rs` |
| FR-034 | grep of both READMEs for `[export]`, `factory-ci-export`, the argv limit | docs task acceptance |
| SC-001, SC-004 | owner run, run history | quickstart |
| SC-006 | selftest green | CI |

QA reads: nothing in the test run needs a live Bitwarden. The first live check is the owner's (quickstart), on a throwaway name.

## Data and API contracts

Summarized here; full text in `contracts/` and `data-model.md`.

- CLI: `rust-ci-runner export-secrets (--entry N | --repo OWNER/NAME) [--folder PATH] [--dry-run] --work DIR`; stdin holds the secrets JSON; env: `BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_EXPORT`, `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_EXPORT`, `FACTORY_CI_BWS_SERVER_URL`, `GITHUB_REPOSITORY_OWNER`. `--work` is added to the spec's flag list because `fetch_ref` needs a canonical existing directory; the workflow passes `/tmp`.
- File: `[export]` `secrets = [..]`.
- Workflow: inputs `source`, `folder`, `dry_run`.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
| --- | --- | --- | --- | --- |
| Workflow start | not main, wrong event | `if:` and trigger list | job skipped | T012 |
| Input check | bad `source`, `folder`, repeated flag | `Source::parse`, `folder_name_ok` | `[runner] bad arguments`, exit 1, no call | T008, T010 |
| Watch list read | store down, token rejected, list missing | `store::fetch_json` errors | fixed fault, exit 1, no clone | T009 |
| Resolve | no match, other owner, no `id` | list scan | `repository not in the watch list` | T009 |
| Identity and clone | API 404, id differs, branch empty, git fails | `ci::identity`, `fetch_ref` | `repository identity check failed` or `clone failed`; detail dropped (no Loki here) | T007, T009 |
| Read file | missing, link, over 256 KiB, not UTF-8, bad TOML | `read_file`, `parse_export` | `no .factory-ci.toml`, `no export table`, `export list is empty`, `export list refused`; nothing written | T004, T009 |
| Read stdin | missing, empty, not an object, over 1 MiB | `serde_json` | `export secrets unreadable`; nothing written | T009 |
| Pick values | missing, empty, ambiguous, short, long, NUL | `pick_values` | name failed, others go on, exit 1 | T008 |
| List target | 401/403, timeout, not a list | `list_rows` | rejected or unreachable fault, nothing written | T005, T009 |
| Write | edit or create fails | `WriteError` | `name P: write failed`, go on; edit retried once; create retried only after fresh list shows it absent | T009 |
| Create timed out but succeeded | duplicate key | fresh list before retry | no second create (invariant I6) | T009 |
| Cleanup | panic or early return | guard struct `Drop` | directory removed | T009 |
| Job | over 10 minutes | `timeout-minutes: 10` | job killed; names already written stay | workflow test |

## Pre-mortem

Assume it shipped and broke. Five likeliest causes:

1. **A value or name reached the public log.** Prevented by the closed grammar (`public_form`), no `Debug` on value types, the redactor seeded with every kept value, `bws` output dropped, hostile marker test (T011), and a panic hook silenced in `main.rs` (T010 test).
2. **The write token or an unlisted secret left the Environment.** Prevented by the name rule (T004, `BWS_` and `GITHUB_` refused, uppercase only), keeping only listed keys, never reading `github_token`, one `toJSON(secrets)` in the whole `.github/workflows/` tree (T012), no repo or org-level secrets (owner action 2, quickstart check).
3. **The first live write used the wrong `bws` argv.** The shapes come from reading source, never run here. Prevented by pinning the shape in the stub tests, the dry run first, and the quickstart's throwaway-name write before real names. A wrong shape fails the call, counts `write failed`, and writes nothing.
4. **A value beginning with `-` broke or changed the call.** Prevented by `--value=` and `--` (T005 test with a leading-dash value).
5. **The workflow ran before the image had the subcommand.** `:latest` moves only after a release. Prevented by the version bump (T015) and the rollout order: merge, tag `rust-ci-runner-v0.6.0`, smoke test, then the first dispatch. Before that the container prints the usage and exits 1: nothing written.

Runner-ups: a second dispatch racing the first (concurrency group, serial); a typo in `[export]` silently ignored (strict parser, T004).

## Invariants (qa turns these into property tests)

- I1 `created + updated + unchanged + failed == names listed`, for any mix of outcomes.
- I2 No `bws` call has the word `delete` in its argv, ever; no source line has `secret delete`.
- I3 For any input, stdout and stderr hold no substring of any value, token or listed name, and no base64 form of them.
- I4 Same input twice, same stored state: the second run makes zero create and zero edit calls.
- I5 A name that fails `valid_secret_name` or the uppercase rule never reaches a write; the list is refused whole.
- I6 A `create` is never repeated unless a fresh list shows the key absent.
- I7 Dry run makes no create or edit call, whatever the input.
- I8 Every kept value is at most 25,000 characters, has no NUL and no non-blank line under 4 characters.
- I9 The checkout directory does not exist after `run` returns, on every path.
- I10 `parse` of any file is equal with and without an `[export]` table (steps unchanged).
- I11 Resolve is monotonic: a source that is not on the list never reaches `git` or a write.

## Edge-case checklist (feiyi-edge-cases), answered for the plan

- **Inputs**: empty, boundary and hostile covered by T008 (source), T004 (names 50/51, 128/129, repeats, case, reserved), T008 (value 25,000/25,001, NUL, short line, multi-line). Unicode refused by the patterns. Value starting with `-` handled (T005).
- **State**: first run creates, rerun is quiet (I4), partial failure keeps what was written (FR-023), two stored keys of one name is `ambiguous` and untouched, a repo with no `[export]` yet fails with a fixed line, an older file without `[export]` still runs its pipeline (I10).
- **Time and concurrency**: concurrency group serializes dispatches; 30 s per `bws` call; 10 minute job; a create that timed out is checked by a fresh list (I6).
- **Resources**: stdin cap 1 MiB; env limit of the step (about 128 KiB) makes the step fail to start with no output (accepted, quickstart says keep the Environment small); at most 51 `bws` calls; checkout on a 256 MiB tmpfs, cleaned on drop.
- **Permissions**: main-only guard, Environment limited to `main`, `permissions: {}`, watch-list gate, write token scoped to one project by the owner, no PR trigger (threats T1 to T8 in the spec).
- **UI**: N/A, one dispatch form; a required `source` is also checked by the runner.

## Devops infrastructure assessment

The lead handed no assessment. Mine, from the code: no new infrastructure. Runtime needs only what the image has (`git`, `bws`). Owner-side: one Environment, one machine account (the free plan allows 3; this is the third, T001), one Environment secret and one variable. Image: needs release `rust-ci-runner-v0.6.0` before first use. Observability: none by design (no Loki, no artifact); run history and the count line are the record. Cost: one 10-minute-max job per manual dispatch.

## Security assessment

The lead handed no assessment. Mine: the spec's T1 to T8 stand. Plan-level additions: (a) the container never receives the secrets JSON in its environment (D4); (b) the Environment holds one fewer token (D5); (c) `source` as a repo name shows on the public run page for good, so the entry number is the form for private repos (spec T1); (d) argv exposure is the accepted T4 (D3, Q1); (e) the only reader of `/proc/<pid>/cmdline` is the same user on a throwaway VM. Not assessed: GitHub's handling of masking for values that reach `toJSON(secrets)`; the runner redacts its own output regardless.

## Complexity Tracking

| Addition | Why needed | Simpler alternative rejected because |
| --- | --- | --- |
| New `export.rs` module (about 400 lines) | holds the logic away from `ci.rs`, keeps `no_vendor.rs` untouched | growing `ci.rs` past 1000 lines mixes two commands |
| Stdin for the JSON (D4) | keeps 100+ KB of secrets out of the container environment | `-e` is one flag shorter and leaves the JSON in `docker inspect` |
| Constitution amendment (T014) | Principle II forbids the Environment's contents | writing the workflow without it breaks a NON-NEGOTIABLE rule's review |

## Rollout and rollback

Order:
1. Owner tasks T001 to T003 (anytime).
2. 013 merges to `main`. Rebase `014-secrets-exporter` on `main`; selftest green.
3. Merge 014 (workflow and runner together; the workflow does nothing until dispatched).
4. Tag `rust-ci-runner-v0.6.0`; the release workflow builds, smoke-tests and moves `latest`.
5. Owner adds `[export]` to the private repo's `.factory-ci.toml` (names only).
6. First dispatch with `dry_run` true. Read the counts.
7. First real run with one throwaway name; check it in the Bitwarden web app.
8. Real names.

Rollback: delete or disable the workflow (`gh workflow disable factory-ci-export`); revoke `BWS_ACCESS_TOKEN_EXPORT` in Bitwarden (the sure stop); remove the Environment. A written secret stays: delete it in the Bitwarden web app (the feature never deletes). Runner rollback: set `RUNNER_IMAGE_DIGEST` to a 0.5.0 digest; the other commands are unchanged, so nothing else depends on 0.6.0. The `[export]` table is ignored by older runners only if they accept it: 0.5.0 refuses an unknown key, so a private repo's pipeline run through 0.5.0 would fail with `invalid TOML`. Do not add `[export]` to a repo until 0.6.0 is `latest`, and remove it before pinning an older digest.

## Open risks

- R1 argv exposure (T4), accepted pending Q1.
- R2 `bws` argv shapes unverified (never run). Dry run does not exercise writes; the throwaway write is the real check.
- R3 4 to 7 character values export but fail later in a step (D12).
- R4 `toJSON(secrets)` over about 128 KiB: step fails to start.
- R5 013 is unmerged and may change `ci.rs`, `main.rs`, `log.rs` or `watch.rs` before it lands; T007 and T010 conflict first. Rebase and rerun the selftest.
- R6 Old runners refuse `[export]` (see Rollback): the order in Rollout matters.
- R7 The Bitwarden value limit is only known from the SDK (25,000); owner confirms (T001).
- R8 Standing note "no workflow YAML edits, toml only" (2026-11-28): this feature adds one file by the owner's explicit decision for this brief; no existing workflow changes.
- R9 Spec `/speckit-analyze` has not run after the spec edits made here; the lead runs it before implement.
