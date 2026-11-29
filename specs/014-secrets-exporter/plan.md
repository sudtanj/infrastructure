# Implementation Plan: Secrets exporter

**Branch**: `014-secrets-exporter` | **Date**: 2026-11-29 | **Spec**: [spec.md](spec.md)

**Input**: Feature specification from `specs/014-secrets-exporter/spec.md`

## Summary

One new runner subcommand, `export-secrets`, and one new manual workflow, `factory-ci-export.yml`. The workflow passes fifty opaque secrets `EXPORT_01`..`EXPORT_50` as explicit `env:` entries, turns them into one JSON object with `jq`, and pipes it into a container running the subcommand. The runner resolves `source` against the watch list, fetches the default branch of that repo, reads `[export]` (slot to Bitwarden name) from its `.factory-ci.toml`, checks the slots against the owner's allowance, keeps only mapped values, and always upserts each into one Bitwarden project with the pinned `bws` binary. Output is slot names and counts only.

The branch is stacked on `013-bitwarden-watch-list` (the 013 code is already in this branch's history, tip `38b4db9`). The pull request cannot merge before 013 does; rebase on `main` after 013 lands.

## Technical Context

**Language/Version**: Rust 2021, toolchain pinned by `rust-ci-runner/rust-toolchain.toml`; bash for one workflow step.

**Primary Dependencies**: none added. Existing: `serde`, `serde_json`, `toml`, `ureq`. The `bws` binary at `/usr/local/bin/bws` (image) and `git`.

**Storage**: none. Bitwarden project named by `FACTORY_CI_BWS_PROJECT_EXPORT` is the target.

**Testing**: `cargo test --lib`, `cargo test --test '*'` (both run by `factory-ci-selftest.yml`, job `list`). No cargo or docker on the agent VM.

**Target Platform**: the runner image on a GitHub-hosted `ubuntu-24.04` VM.

**Project Type**: CLI plus one workflow file.

**Performance Goals**: 50 slots, one run before the 8-minute runner deadline (SC-004). Worst case is bounded by that deadline, not by the call count.

**Constraints**: public repo (no name, value or repo name in any output); `.github/scripts/*.sh` untouched; no existing workflow edited; `no_vendor.rs` keeps the words `bws` and `bitwarden` out of every source file except `pipeline.rs`, `store.rs`, `ci.rs`, `engine.rs`, `main.rs`, `log.rs`.

**Scale/Scope**: at most 50 slots per run, 25,000 characters per value.

## Constitution Check

Gate result: passes after one amendment (T014).

| Principle | Check |
| --- | --- |
| I One home | New workflow is under `.github/workflows/`; runner code under `rust-ci-runner/`. Pass. |
| II Secrets source | Text says GitHub holds bootstrap secrets only and a manual workflow holds "only the Bitwarden access token". The export Environment holds two tokens and the slot values. New carve-out. Fix: amend Principle II, MINOR 1.2.0 to 1.3.0, T014, same pull request. |
| III Nothing private in public logs | Closed grammar in `log.rs`, count lines only, repo shown as `entry N`, hostile marker test (T011). Pass. |
| IV Simplicity | No dependency, no SDK, one new module. Complexity table below lists the three extras. |
| V Tested changes | Each FR maps to a test (see Test plan); tests run in the selftest `list` job. Pass. |
| VI Spec-driven | Spec, plan, tasks under `specs/014-secrets-exporter/`. `/speckit-analyze` runs before `/speckit-implement` (the lead runs it). Pass. |

Re-check after design: unchanged, still one amendment.

## Architecture decision

Add `rust-ci-runner/src/export.rs`. It holds the logic and the orchestration and never names the vendor. `store.rs` gains the only new `bws` calls (rows, create, edit) and makes `usable_secret` `pub(crate)`. `ci.rs` gives two small helpers a `pub(crate)` signature. `main.rs` gets the `export-secrets` arm.

Why a runner subcommand and not shell in the workflow: constitution I and the owner decision prefer Rust; the redactor, the closed log grammar, the name rule and the strict parser already exist there; shell tests of secret handling are weaker than unit tests with a fake `bws`.

Why a new workflow and not an `export` input on `factory-monorepo-ci`: the write token and the slot values must never share a job with the pipeline runner and docker socket.

Why opaque slots and no `toJSON(secrets)` (owner decision 1, security B1): GitHub prints a step's evaluated `env:` block at the top of the public log, and `toJSON(secrets)` would list the name of every secret in scope. Fifty explicit `env:` entries leak only slot names. Cost: the owner maps slot to name once in the private file.

### Decisions

- **D1 Module split.** `export.rs` does not contain the strings `bws` or `bitwarden`. `store.rs` owns every vendor call. `main.rs` owns env names. Keeps `no_vendor.rs` unchanged.
- **D2 `[export]` parse.** `pipeline.rs` `File` gains `export: Option<BTreeMap<String, toml::Value>>` (a map, since keys are slot names; the strict check is manual: keys `EXPORT_01`..`EXPORT_50`, string values). `pipeline::parse` ignores it, so `job` and `run` are unchanged. `pipeline::parse_export(text)` parses the same `File`, skips `validate()` (so a file with `[export]` alone passes, FR-012), and returns the ordered `(slot, name)` pairs or a refusal whose problems say `slot NN` and a reason only. Steps with a bad shape still fail serde, so a typo is still refused.
- **D3 T4, the argv problem.** Chosen: keep the `bws` CLI, value on argv, with five limits: writes are serial; unchanged values are never written; each call is capped at 30 s; the child has a cleared environment; the job has no untrusted step and the VM is discarded. Edit uses `--value=<VALUE>`, create puts `--` before the positionals. Rejected:
  - *Bitwarden SDK crate in the runner.* Large dependency tree for two musl targets, replaces a pinned smoke-tested binary, conflicts with Principle IV, cannot be built here. Later spec if wanted.
  - *Direct REST calls with `ureq`.* Secrets are end-to-end encrypted: hand-written crypto and a token format nobody can test live.
  - *Hide the process list or rewrite argv.* Same user owns `bws`; argv is in the kernel from `exec`.

  Residual risk: any process of the same user on the VM can read the value from `/proc/<pid>/cmdline` for under 30 s per write. Lead default: accepted (devops and security agree).
- **D4 Values arrive on stdin.** Step 2 holds the fifty slot values and both tokens in `env:` (unavoidable, T4 and N5 trust level) and runs `jq -n 'env | with_entries(select(.key | test("^EXPORT_[0-9][0-9]$")))' | docker run -i ...`. `jq` emits only slot keys, so no token enters the JSON. The container gets the JSON on stdin, never in its environment, so `/proc/1/environ` does not show it; `docker inspect` shows both tokens (S6, accepted). The runner reads at most 1 MiB, after the list is known, keeps only mapped slots. No `pipefail`: the step status is the runner's.
- **D5 Clone token from Bitwarden, token per call.** The runner reads `FACTORY_CI_REPOS` and `FACTORY_CI_TOKEN` from `FACTORY_CI_BWS_PROJECT` with `BWS_ACCESS_TOKEN` (read). Target list, create and edit use `BWS_ACCESS_TOKEN_EXPORT` on `FACTORY_CI_BWS_PROJECT_EXPORT`. Table in `contracts/export-cli.md` (devops blocker 2). Each `bws` child holds one token (S6); a stub test records the token of every call.
- **D6 Retry, backoff, deadline.** `store::fetch_json`'s behaviour for `ci` does not change. The export path gets one retry per `bws` call after a fixed 2 s pause (a `pause` value on the seams, 0 in tests), never on 400/401/403. One `Instant` at start gives an 8-minute deadline; the deadline, 3 consecutive transient write failures, or a rejected token stop further writes: remaining slots count failed, the count line prints, exit 1 (devops should-fix 3 and 4). `timeout-minutes: 10` stays.
- **D7 Reuse of `ci` code.** `ci::identity` returns `default_branch`. `ci::fetch_ref` takes `repo`, `git_ref`, `work` instead of `&Args`. Both `pub(crate)`. `job::project_dir` and `pipeline::read_file` are reused. The watch-list chain is repeated in three lines in `export.rs`, not extracted.
- **D8 Work directory.** `/tmp` of the container on a 256 MiB tmpfs. A guard struct deletes the checkout on every exit path. No docker engine, no socket.
- **D9 Output lines.** Public form for `who == "export"`: `[export] entry N` (number form only), `[export] slot NN: <reason>`, the count line and the dry-run line, both with `skipped S`. Faults go through `FAULTS`.
- **D10 Version.** `rust-ci-runner/Cargo.toml` and the root package entry of `Cargo.lock` to `0.6.0`: `sed -i '/^name = "rust-ci-runner"$/{n;s/^version = .*/version = "0.6.0"/}' rust-ci-runner/Cargo.lock`. The selftest's `cargo build --locked` fails on a wrong lock file, which is the check. Tag step for the owner or lead after the merge: `git tag rust-ci-runner-v0.6.0 <merge-commit-on-main> && git push origin rust-ci-runner-v0.6.0`. The release `verify` job refuses a tag off `main` or differing from `Cargo.toml`.
- **D11 Workflow test.** A Rust integration test (`tests/export_workflow.rs`) reads the YAML; no new `.github/scripts/*.sh`. It runs in the selftest `list` job with no edit to the selftest. The tick lint script does not lint the new file, so this test is its only gate.
- **D12 Value rule.** One rule for exporter and reader: `value_problem` calls `store::usable_secret` (made `pub(crate)`), after reason-specific checks (NUL, 25,000 characters, short line). Minimum line length 8. The old "known gap" is gone. The redactor still derives forms from lines of 4 or more, which is harmless.
- **D13 Allowlist (security S1).** `FACTORY_CI_EXPORT_SLOTS` (`ENTRY:SLOTS;...`) is set by the infra owner; the source repo's writer cannot widen it. Per-entry groups keep repo A from using repo B's slots. Reordering the watch list shifts entry numbers: documented.
- **D14 Always upsert (owner decision 2).** No `overwrite` input. Controls instead: the value rule (D12), the dry-run-first rule and backup in the quickstart, a required reviewer on the Environment. `secret edit` keeps one project link; the list cannot show others, so the plan documents the rule (FR-020) instead of guessing, and the first-run check confirms the key stays in the project.
- **D15 Target project (devops blocker 3).** Single id in `FACTORY_CI_BWS_PROJECT_EXPORT`, no input. The devops recommendation (a separate project) is applied as the safe default for dry runs and the throwaway write. It cannot be the final home of values that pipelines must read, because a pipeline reads `FACTORY_CI_BWS_PROJECT` only (or the docker project). The quickstart gives the owner both cases (a: pipeline project, larger blast radius, README sentence changes; b: separate project). Recorded as open risk R10; the owner decides.
- **D16 `:latest` (owner decision 3).** No digest pin. The image preflight of step 1 (FR-035) pulls, resolves to a digest, and checks that `help` lists `export-secrets` before any secret reaches a container; step 2 runs the checked digest.
- **D17 Environment and repo protection (security S2, devops 8).** Not code. Owner task T016: custom deployment branch policy `main` only, required reviewer, read-back, `main` ruleset, tag protection, repo and org secrets check. The quickstart lists them; the first dry run reads the step header back.

### Alternatives rejected for the whole feature

- Export inside the tick or the existing manual `ci`: puts the write token next to untrusted pipeline code.
- `toJSON(secrets)` with a name allowlist: names leak in the public step header (B1).
- `export-secrets --values-from-env`: leaves every value in the container environment (D4).
- Shell script in `.github/scripts/`: forbidden for this feature and weaker on tests.
- An `overwrite` input or a `--no-update` flag: owner decision, always upsert.
- A digest pin for this workflow: owner decision.

## Files

| File | Change |
| --- | --- |
| `rust-ci-runner/src/pipeline.rs` | `File.export` map, `pub fn parse_export`, `pub const MAX_EXPORT: usize = 50`, `pub fn valid_export_name`, slot grammar. Tests inline. |
| `rust-ci-runner/src/store.rs` | `usable_secret` to `pub(crate)`; `Row {id, key}` plus value compare, `list_rows`, `create_secret`, `edit_secret`, `WriteError`, a retry with pause for the export calls. Tests in `store_tests.rs`. |
| `rust-ci-runner/src/log.rs` | New `FAULTS` texts; `public_form` arm for `who == "export"`. Tests inline. |
| `rust-ci-runner/src/ci.rs` | `identity` returns the default branch; `fetch_ref` loses `&Args`; both `pub(crate)`. |
| `rust-ci-runner/src/export.rs` (new) | `Source`, `Allowance`, `value_problem`, `pick_values`, `decide`, `Counts`, `run`. |
| `rust-ci-runner/src/export_tests.rs` (new) | Unit and hostile tests with fake `bws`, `git` and GitHub API. |
| `rust-ci-runner/src/lib.rs` | `pub mod export;` and `#[cfg(test)] mod export_tests;`. |
| `rust-ci-runner/src/main.rs` | `export-secrets` arm, usage text, token removal, panic hook silenced. |
| `rust-ci-runner/src/job_tests.rs` | The panic-hook arm test lists the new arm. |
| `rust-ci-runner/tests/cli.rs` | Black-box: bad flags exit 1 with `[runner] bad arguments`; `help` shows the command. |
| `rust-ci-runner/tests/export_workflow.rs` (new) | FR-034 checks and mutation self-test. |
| `rust-ci-runner/Cargo.toml`, `Cargo.lock` | Version `0.6.0` (D10). |
| `.github/workflows/factory-ci-export.yml` (new) | The workflow. |
| `.specify/memory/constitution.md` | Principle II carve-out, version 1.3.0, sync impact comment. |
| `README.md`, `rust-ci-runner/README.md` | Last task: new names, the owner steps, the stale GHCR sentence, the "four keys" sentence if (a). |

Not touched: every `.github/scripts/*.sh`, the other four workflows, `docker/`, `no_vendor.rs`.

## Contracts

See `contracts/export-cli.md` (flags, stdin, env, `[export]` and allowance grammar, value rule, output grammar, exit codes, `bws` argv and token per call) and `contracts/export-workflow.md` (workflow shape and checks). Entities in `data-model.md`.

## Ordered steps and engineer briefs

Rules for every brief: no cargo, docker, build or test on the VM; git, cat, grep only. Never run `bws` or `bw`. Never write a value, token or real repo name anywhere (use `SECRETMARK_*`, `owner/name`, `NAME_ONE`). Tests first; a test that waits for code carries `#[ignore = "test-first"]`, removed with the code. No `#[allow(clippy::...)]`. Nothing that holds a token or a value derives `Debug`. Read the file you change before you change it, and follow its style. Task IDs are in `tasks.md`.

### Wave 0, owner (parallel with everything, no code)

T001, T002, T003, T016. Quickstart lists the clicks.

### Wave A, parallel (disjoint files)

**T004 `pipeline.rs` `[export]`.** Goal: parse the slot map strictly. Files: `rust-ci-runner/src/pipeline.rs`. Acceptance: `parse_export` returns `(slot, name)` pairs sorted by slot; no table gives `no export table`; an empty table `export list is empty`; refused whole list (problems say `slot NN` and a reason, never a key that is not a slot, never a name): key `EXPORT_00`, `EXPORT_51`, `EXPORT_1`, `export_01`, `OTHER`; a non-string value; a lowercase name, a 129-character name, `BWS_X`, `PATH`, `1BAD`; two slots with one name. 50 slots and a 128-character name pass. Top-level `extra = 1` still fails. A file with only `[export]` passes `parse_export` but `parse` says `no steps defined`; a file with steps and `[export]` parses to the same steps as without. Constraints: do not call `validate()` in `parse_export`; do not change `parse`'s result type; reuse `valid_secret_name`.

**T005 `store.rs` write calls.** Goal: list rows of the target project, write one name, share the value rule. Files: `rust-ci-runner/src/store.rs`, `rust-ci-runner/src/store_tests.rs`. Acceptance: `usable_secret` is `pub(crate)` and its existing tests are unchanged; `list_rows(bws, token, server, limit, project)` returns `Vec<Row>` (id, key, value kept only for compare), a non-array answer is `Unreachable`; `create_secret` runs `bws secret create -o none -- KEY VALUE PROJECT`; `edit_secret` runs `bws secret edit --value=VALUE -o none -- ID` (confirm against the pinned `bws` source, `crates/bws/src/cli.rs`, by reading); every export call retries once after `pause` (0 in tests) on a transient failure and never on 400/401/403; child has `env_clear` plus `PATH`, `HOME`, the one token passed in, `BWS_SERVER_URL` when valid; 30 s cap; stdout and stderr dropped; a value starting with `-` stays one argv entry; errors are `WriteError::{Rejected, Failed}` with no text from `bws`. Tests: a list of the target project sends the token that was passed in (the write token), a stub shows no other token var is set (devops blocker 2); argv shapes; retry count and pause; a grep test shows `store.rs` has no `secret delete`. Constraints: no behaviour change for `ci` or `fetch_json`; reuse `valid_project`.

**T006 `log.rs` grammar.** Goal: the new public lines. Files: `rust-ci-runner/src/log.rs`. Acceptance: `FAULTS` gains `repository not in the watch list`, `export list refused`, `export allowlist unusable`, `no .factory-ci.toml`, `no export table`, `export list is empty`, `export secrets unreadable`; `public_form("export", t)` accepts exactly `entry N`, `slot NN: <reason>` for reasons `empty`, `ambiguous`, `too short`, `too long`, `refused`, `bad name`, `repeated name`, `not allowed`, `write failed` (`NN` two digits, 01 to 50), the created line and the dry-run line (both with `skipped S`, digits only) and nothing else; `public_form("runner", ...)` unchanged. Tests: every accepted line; markers, a long line, a newline, `slot 1`, `slot 51`, non-digit counts give `None`. Constraints: closed grammar, digits parsed, no free text.

**T007 `ci.rs` helpers.** Goal: reuse, not copy. Files: `rust-ci-runner/src/ci.rs`, `rust-ci-runner/src/ci_tests.rs`. Acceptance: `identity(repo, want, token, s) -> Result<String, String>` returns `default_branch`; a missing, empty or non-ref-shaped default branch is an error; `fetch_ref(repo, git_ref, run_id, work, token, s)` is `pub(crate)`; every existing `ci_tests` case unchanged; one new test covers the default branch. Constraints: no behaviour change for `ci`; fixed error strings stay.

**T008 `export.rs` core (pure).** Goal: the decisions, no I/O. Files: `rust-ci-runner/src/export.rs`, `rust-ci-runner/src/export_tests.rs`, `rust-ci-runner/src/lib.rs`. Acceptance, each a test: `Source::parse` accepts `1`, `100`, `owner/name`; refuses `0`, `101`, `01`, empty, `a/b/c`, `owner/..`, a lone `.` name part, a leading or trailing `-` owner, 141 characters, Unicode, URL, newline; `Allowance::parse` accepts `3:01-10;5:11-12`, refuses empty, `3:00`, `3:51`, `3:10-01`, `0:01`, `x`, a repeated entry; `Allowance::check(entry, slots)` passes inside, fails outside or when the entry has no group; `value_problem`: `None` for 8 characters, `too short` for 7 (single line, and a multi-line value with one 7-character line), 8 passes per line, `refused` for NUL, tab, trailing newline, surrounding whitespace, `too long` for 25,001 characters (25,000 passes) and for over 32,768 bytes; it calls `store::usable_secret`; `pick_values(json, slots)` keeps mapped slots only, missing or empty is `Skip`, never reads an unmapped key or `github_token`; `decide(rows, name, value)` gives `Create`, `Edit(id)`, `Same` or `Ambiguous`; `Counts` prints the exact count and dry-run lines and the five numbers sum to the mapped slots (I1). Constraints: no `bws` or `bitwarden` in this file; no `Debug` on value-holding types; no delete variant.

### Wave B (after A)

**T009 `export.rs` orchestration.** Goal: `pub fn run(args, tokens, stdin, env, seams, out, err) -> i32`. Files: `export.rs`, `export_tests.rs`. Order inside `run`: check flags and `valid_project` of the export project before any call; read the watch list with the read token and `FACTORY_CI_BWS_PROJECT`, apply the owner rule, find the entry with an `id`, print `[export] entry N` for `--entry` only; clone token from the store; `ci::identity`, `ci::fetch_ref` into a guarded temp dir under `--work`; `job::project_dir`, `pipeline::read_file`, `parse_export`; parse the allowance and check it; read stdin (cap 1 MiB, object, no repeated key); `pick_values`; `log.add_secrets` with every kept value, both tokens and the clone token; one `list_rows` with the write token; per slot `value_problem`, `decide`, write or count, with the stop rules of D6; one count line on every path after the list is accepted; exit 1 when any failed. File read errors map to fixed faults. Test harness: copy the stub style of `ci_tests.rs` (`bws.sh`, `git.sh`, fake API on `api_base`); share a helper only by making it `pub(crate)`. Acceptance: US1.1 to US1.4, US2.1 to US2.5, US3.1; SC-002; edit retried once after a pause; create retried only after a fresh list shows the key absent (I6); one write fails and the rest go on, exit 1; 401 on list gives `secret store rejected the access token`, no write; source off the list stops before any `git` call (I11); dry run makes one list call and no write (I7); directory gone on every path (I9); count sum on every path including a stub `bws` that sleeps past the deadline (clock seam), three consecutive failures and a rejected token mid-run (I1); token per call: the watch-list call carries the read token only, every target call the write token only (I12); a skipped slot does not change the exit code; the `read_file` error text never reaches output (N9); no `secret delete` call. Constraints: no `bws` or `bitwarden` words in `export.rs`; token strings come in as parameters; a panic must not print.

**T010 `main.rs` arm.** Files: `rust-ci-runner/src/main.rs`, `rust-ci-runner/src/job_tests.rs`, `rust-ci-runner/tests/cli.rs`. Acceptance: `export-secrets` reads `BWS_ACCESS_TOKEN` and `BWS_ACCESS_TOKEN_EXPORT` once and removes both from the process environment; `silence_panics()` first; reads `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_EXPORT`, `FACTORY_CI_EXPORT_SLOTS`, `FACTORY_CI_BWS_SERVER_URL`, `GITHUB_REPOSITORY_OWNER` through the `env` closure; production seams with bws cap 30 s, pause 2 s, deadline 8 minutes; usage text lists the command and the new variables, and `help` lists `export-secrets` (step 1 of the workflow greps for it); the arm test in `job_tests.rs` demands `silence_panics()`; `tests/cli.rs`: no flag, repeated flag, `--entry 0`, `--entry 101` exit 1 with `[runner] bad arguments` and no other output. Depends on T009.

**T011 hostile test.** Files: `export_tests.rs`. Acceptance (SC-003): markers in `source`, folder, file text (including a Bitwarden name marker and a non-slot key), slot JSON (mapped and unmapped), `bws` stdout and stderr (a stub that seeds a value marker, N8), git stderr and the API body; captured stdout, stderr, the work directory and every file under it hold none of them, base64 forms included; no Bitwarden name marker appears anywhere in output; an unchanged value never reaches argv. Depends on T009; parallel with T010.

### Wave C

**T012 workflow test (first).** File: `rust-ci-runner/tests/export_workflow.rs`, `#[ignore = "test-first"]` until T013. Acceptance: the 13 checks of `contracts/export-workflow.md`, including the mutation self-test (lower-case `tojson(secrets)`, `format('{0}', secrets)`, `secrets['X']`, a third step, a print command, `pipefail`, a missing `--ulimit core=0` each fail the checker). Parallel with wave A.

**T013 workflow.** File: `.github/workflows/factory-ci-export.yml`. Acceptance: T012 passes by reading the file; shape per the contract (two steps, fifty slot entries, image preflight, container flags); no existing workflow changed. Depends on T010, T012.

**T014 constitution.** File: `.specify/memory/constitution.md`. Add to Principle II one bullet: a manual export workflow may hold exportable values and two Bitwarden tokens (one read, one write-scoped) in its own Environment, limited to `main` with a required reviewer, passed as named `env:` entries and never as `toJSON(secrets)`; the values go to Bitwarden, never to a log or file. Bump to 1.3.0, update the Sync Impact comment and `Last Amended`. Parallel with wave A. Acceptance: grep shows `1.3.0` and the bullet.

**T015 version.** `rust-ci-runner/Cargo.toml`, `Cargo.lock` to `0.6.0` with the exact `sed` of D10. Acceptance: both say 0.6.0 for the root package only. Depends on T010.

**T016 owner protections.** Owner (lead can run the `gh` reads): Environment branch policy and reviewer read back; `main` ruleset on; tag protection for `rust-ci-runner-v*`; repo and org secrets list checked. Quickstart steps 4, 7, 8. Accept: each confirmed in the owner's note.

**T017 docs and description (last).** Files: `README.md`, `rust-ci-runner/README.md`. Acceptance: both describe the `[export]` slot table, the workflow inputs, the 50 slots, `FACTORY_CI_EXPORT_SLOTS`, the owner steps, the argv limit, the public leak of a typed `source`, always-upsert with no undo and the backup, new secret and variable names in the root README tables, the rule not to add `[export]` before 0.6.0 is `latest`, the one-running-one-pending dispatch note, the rollback order; the stale line "Optional: make the GHCR package public and drop the login step" is fixed; the sentence "a project that holds only the four keys" is changed when the owner picks target (a); the repo description is checked with `gh repo edit sudtanj/infrastructure --description ...`, run by the lead. Grep of both READMEs finds `factory-ci-export`, `[export]` and `BWS_ACCESS_TOKEN_EXPORT`. Depends on every other task.

Parallel map: A = T004 T005 T006 T007 T008 T012 T014; B = T009 then T010 and T011; C = T013 T015; owner = T001 T002 T003 T016 anytime; last = T017. A task that touches the same file as another is never in the same wave (`export.rs` is T008 then T009; `export_tests.rs` is T008, T009, T011 in order).

## Test plan (qa runs these)

| Requirement | Test | Where |
| --- | --- | --- |
| FR-001 to FR-003, FR-032 to FR-035, SC-005 | workflow checks and mutation self-test | `tests/export_workflow.rs` |
| FR-004, FR-005 | `Source::parse`, folder check, no `bws` or `git` call recorded | `export_tests.rs` |
| FR-006, FR-007 | resolve by number and name, owner rule, no `id`, entry line for number only | `export_tests.rs` |
| FR-008 | fake git, link and size and UTF-8 refusals, directory removed | `export_tests.rs` |
| FR-009 to FR-012 | `parse_export` cases | `pipeline.rs` tests |
| FR-013 | `Allowance` cases, refusal before stdin | `export_tests.rs` |
| FR-014 to FR-018 | `pick_values`, `value_problem` (7/8, tab, trailing newline), stdin cases | `export_tests.rs` |
| FR-019 to FR-025 | `decide`, scripted `bws`, token per call, counts | `export_tests.rs`, `store_tests.rs` |
| FR-026 to FR-028 | pause, retry rules, 401 final, create retry after fresh list, deadline, three failures | `store_tests.rs`, `export_tests.rs` |
| FR-029 to FR-031, SC-003 | `public_form`, hostile markers, no `secret delete` text | `log.rs` tests, `export_tests.rs`, `store_tests.rs` |
| FR-037 | grep of both READMEs | docs task acceptance |
| SC-001, SC-004 | owner run, run history | quickstart |
| SC-006 | selftest green | CI |

QA reads: nothing in the test run needs a live Bitwarden. The first live check is the owner's (quickstart), on a throwaway name.

## Data and API contracts

Full text in `contracts/` and `data-model.md`.

- CLI: `rust-ci-runner export-secrets (--entry N | --repo OWNER/NAME) [--folder PATH] [--dry-run] --work DIR`; stdin holds the slot JSON; env: `BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_EXPORT`, `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_EXPORT`, `FACTORY_CI_EXPORT_SLOTS`, `FACTORY_CI_BWS_SERVER_URL`, `GITHUB_REPOSITORY_OWNER`. `--work` is added to the spec's flag list because `fetch_ref` needs a canonical existing directory.
- File: `[export]` with `EXPORT_NN = "NAME"`.
- Workflow: inputs `source`, `folder`, `dry_run`; 52 named secrets; four variables.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
| --- | --- | --- | --- | --- |
| Workflow start | not main, wrong event, reviewer declines | `if:`, trigger list, Environment | job skipped or waiting | T012 |
| Image preflight | `latest` older than 0.6.0, digest pin to 0.5.0 | `help` lacks `export-secrets` | step 1 fails with the message, no secret in a container | T012, T010 |
| Input check | bad `source`, `folder`, repeated flag | `Source::parse`, `folder_name_ok` | `[runner] bad arguments`, exit 1, no call | T008, T010 |
| Watch list read | store down, token rejected | `store::fetch_json` errors | fixed fault, exit 1, no clone | T009 |
| Resolve | no match, other owner, no `id` | list scan | `repository not in the watch list` | T009 |
| Identity and clone | API 404, id differs, branch empty, git fails | `ci::identity`, `fetch_ref` | `repository identity check failed` or `clone failed`; detail dropped | T007, T009 |
| Read file | missing, link, over 256 KiB, not UTF-8, bad TOML | `read_file`, `parse_export` | fixed fault; nothing written; OS text never passed on | T004, T009 |
| Allowance | variable missing or malformed; slot outside | `Allowance` | `export allowlist unusable` or `export list refused`; nothing written | T008, T009 |
| Read stdin | missing, empty, not an object, over 1 MiB, repeated key | `serde_json` | `export secrets unreadable`; nothing written | T009 |
| Step start | environment over the OS limit, `jq` missing | step exit before runner output | job red; quickstart row | quickstart |
| Pick values | missing or empty | `pick_values` | skipped, counted, exit unchanged | T008 |
| Value rule | short line, tab, trailing newline, NUL, too long | `value_problem` | slot failed, others go on, exit 1 | T008 |
| List target | 401/403, timeout, 429, not a list | `list_rows` | rejected or unreachable fault after one retry with 2 s pause; nothing written | T005, T009 |
| Write | edit or create fails | `WriteError` | `write failed`, go on; one retry after 2 s; create retried only after fresh list shows it absent | T009 |
| Write storm | rate limit or outage | 3 consecutive transient failures | stop, rest failed, count line, exit 1 | T009 |
| Slow run | many slow calls | 8-minute `Instant` | stop, rest failed, count line, exit 1 | T009 |
| Token rejected mid-run | expired or revoked | `Rejected` | stop, rest failed, fault, exit 1 | T009 |
| Create timed out but succeeded | duplicate key | fresh list before retry | no second create (I6) | T009 |
| Stale GitHub value | older value replaces newer Bitwarden one | dry run `would update` above expectation | owner stops; backup restores | quickstart |
| Edit on multi-linked secret | extra project links dropped | not detectable | documented rule, first-run check | quickstart |
| Cleanup | panic or early return | guard struct `Drop` | directory removed | T009 |
| Job | over 10 minutes | `timeout-minutes: 10` after the 8-minute stop | job killed; written slots stay | T012 |

## Pre-mortem

Assume it shipped and broke. Five likeliest causes:

1. **A name or value reached the public log.** Prevented by no `toJSON(secrets)` (T012 mutation tests), slot names as the only public identifiers, the closed grammar (`public_form`), no `Debug` on value types, the redactor seeded with every kept value, `bws` output dropped, the hostile marker test with a Bitwarden-name marker (T011), a silenced panic hook (T010), and the owner's header read-back on the first dry run.
2. **The write token or an unmapped secret left the Environment.** Prevented by the name rule (`BWS_`, `GITHUB_`, `FACTORY_CI` refused), `jq` selecting slot keys only, the runner keeping mapped slots only, the per-entry allowance (T008), one token per `bws` call (T009 test), and the Environment protections (T016).
3. **An upsert replaced a good Bitwarden value with a bad or stale one.** Prevented by the pipeline reader's own value rule (T005, T008), dry run first with the `would update` check, the backup, the required reviewer (quickstart). No undo remains: accepted by the owner's decision.
4. **The first live write used the wrong `bws` argv, or the wrong token reached a call.** Argv shapes are pinned by stub tests and confirmed by the throwaway write; token per call is tested (I12) and in the contract table. A wrong shape counts `write failed` and writes nothing.
5. **The workflow ran with an image that lacks the subcommand, or a hung Bitwarden kept the job past its timeout.** Prevented by the step 1 preflight (T013) and by the 8-minute deadline, 3-failure stop and 2 s pause (T009), under `timeout-minutes: 10`.

Runner-ups: a second dispatch racing the first (concurrency group, serial; a third dispatch cancels the pending one, so wait); a typo in `[export]` silently ignored (strict parser, T004); a reordered watch list shifting entry numbers in `FACTORY_CI_EXPORT_SLOTS` (D13, documented).

## Invariants (qa turns these into property tests)

- I1 `created + updated + unchanged + skipped + failed == mapped slots`, for any mix of outcomes and on every stop path.
- I2 No `bws` call has the word `delete` in its argv, ever; no source line has `secret delete`.
- I3 For any input, stdout and stderr hold no substring of any value, token or Bitwarden name, and no base64 form of them.
- I4 Same input twice, same stored state: the second run makes zero create and zero edit calls.
- I5 A name that fails `valid_secret_name` or the uppercase rule never reaches a write; the list is refused whole. So does a key that is not `EXPORT_01`..`EXPORT_50`, a repeated name and a slot outside the allowance.
- I6 A `create` is never repeated unless a fresh list shows the key absent.
- I7 Dry run makes no create or edit call, whatever the input.
- I8 Every written value passes `store::usable_secret`, has at most 25,000 characters, no NUL, and every non-blank line has at least 8 characters.
- I9 The checkout directory does not exist after `run` returns, on every path.
- I10 `parse` of any file is equal with and without an `[export]` table (steps unchanged).
- I11 A source that is not on the list never reaches `git` or a write.
- I12 Every `bws` call carries exactly one token: the watch-list call the read token, every target call the write token, never both.
- I13 No output line contains a Bitwarden name; slot names are the only identifiers printed (two digits, 01 to 50).
- I14 The workflow file has no `secrets` reference but the 52 named ones, and no spelling of `toJSON(secrets)`.

## Edge-case checklist (feiyi-edge-cases), answered for the plan

- **Inputs**: handled. Source T008; slot keys, names (128/129), repeats, case, reserved prefixes T004; value 7/8 per line, 25,000/25,001, NUL, tab, trailing newline, multi-line, empty T008; allowance grammar T008; value starting with `-` T005; Unicode refused by the patterns.
- **State**: handled. First run creates, rerun is quiet (I4), partial failure keeps what was written, two stored keys of one name is `ambiguous` and untouched, a repo with no `[export]` fails with a fixed line, older files still run (I10), an old image is caught by step 1, an unset slot is skipped. Stale GitHub value and multi-link edit: documented controls, no code can detect them.
- **Time and concurrency**: handled. Concurrency group (one running, one pending; wait), 30 s per call, 2 s pause, 8-minute deadline, 3-failure stop, 10-minute job, create timeout checked by a fresh list (I6).
- **Resources**: handled. Stdin cap 1 MiB; env size limit makes the step fail to start with no runner line (quickstart row, keep values under 512 KiB); at most 51 calls plus retries inside the deadline; checkout on a 256 MiB tmpfs; container `--memory 1g --pids-limit 128 --ulimit core=0`.
- **Permissions**: handled. Main-only guard, Environment on `main` with required reviewer, `permissions: {}`, watch-list gate, per-entry allowance, token per call, write token scoped to one project, no PR trigger, protections T016.
- **UI**: N/A, one dispatch form; a required `source` is also checked by the runner.

## Devops infrastructure assessment

Source: `devops-review.md` (commit 131a964), read in full. Verdict: no new infrastructure beyond one Environment, one machine account and a few secrets and variables; runs on GitHub-hosted `ubuntu-24.04`, image pull of tens of megabytes, at most 10 minutes per dispatch. Folded in:

- Blocker 1 (min length 8): D12, FR-017, I8, T008 boundary cases.
- Blocker 2 (token per call): contract table, D5, T005 and T009 tests, I12.
- Blocker 3 (target project): D15, quickstart step 1; the separate-project advice conflicts with pipelines reading only their own project, so both cases are written and the choice is the owner's (R10).
- Should-fix 1 (overwrite has no undo): quickstart dry-run-first rule and `would update` stop, backup, spec T9; failures table.
- 2 (image preflight): FR-035, step 1, T012 checks 10.
- 3 and 4 (deadline, 3-failure stop, 2 s backoff): D6, FR-026, FR-028, T009.
- 5 (concurrency): quickstart wording; group unchanged.
- 6 (token expiry 30 days, revoke versus delete): quickstart steps 3, rollback.
- 7 (machine-account count): quickstart step 0.
- 8 (Environment protection parity, ruleset): D17, T016.
- 9 (release sed and tag): D10, T015.
- 10 (rollback order, pin to 0.5.0): quickstart "Stop and rollback", Rollout.
- Nits 1 to 5: failure rows, project id is a UUID, run title note, T012 extra checks, T017 stale GHCR sentence.
- Observability: none by design (no Loki, no artifact); the run history and the count line are the record; a red run is the only signal.

## Security assessment

Source: `security-review.md` (commit 75e9946), read in full. Folded in:

- B1 (names in the public step header): owner decision 1, opaque slots, no `toJSON(secrets)`; FR-034 and check 3 refuse every spelling; the first dry run reads the step header back (a masking check in place of the throwaway-repo run, because no secret list is dumped).
- B2 (upsert replaces a good value): owner decision 2, always upsert, no `overwrite` input; the pipeline reader's `usable_secret` is reused (D12); the multi-project link loss is documented (D14, FR-020); backup and dry-run-first in the quickstart. The same-project question is D15.
- S1 (denylist is not enough): D13, `FACTORY_CI_EXPORT_SLOTS`, FR-013.
- S2 (protections are the gate): D17, T016, required reviewer, ruleset, tag protection, read-back.
- S3 (`:latest` with both tokens): owner decision, closed. Compensating controls: tag protection, `main` ruleset, the preflight.
- S4 (container hardening): FR-033, check 11.
- S5 (test bypass by spelling): FR-034, checks 3, 6, 8, 9 and the mutation self-test.
- S6 (both tokens in one container): accepted; the child's cleared environment gives each call one token (I12); D4 states that `docker inspect` shows both tokens.
- Nits: N1 entry line for the number form only (FR-007); N2, N3 accepted; N4 README note; N5 stated in D4 and T4; N7 moot (slots are exact keys, repeated JSON key is refused); N8 hostile test; N9 fixed file-error mapping (T009).
- Not covered by anyone: GitHub masking of multi-line values in the step header (the owner's first dry run checks it); Bitwarden rate limits and value limit (owner's first run); GitHub account hygiene.

## Complexity Tracking

| Addition | Why needed | Simpler alternative rejected because |
| --- | --- | --- |
| New `export.rs` module (about 500 lines) | holds the logic away from `ci.rs`, keeps `no_vendor.rs` untouched | growing `ci.rs` mixes two commands |
| Stdin for the JSON (D4) via `jq` | keeps every value out of the container environment | `-e` for fifty slots leaves the values in `docker inspect` |
| Fifty explicit `env:` entries | no `toJSON(secrets)`, so no name in the public header | any context-wide expression lists every name |
| Allowance variable (D13) | the source repo's writer must not widen what leaves GitHub | a denylist cannot stop repo A using repo B's slot |
| Constitution amendment (T014) | Principle II forbids the Environment's contents | writing the workflow without it breaks a NON-NEGOTIABLE rule's review |

## Rollout and rollback

Order:
1. Owner tasks T001 to T003 and T016 (anytime; the Environment needs the reviewer and branch policy before the first run).
2. 013 merges to `main`. Rebase `014-secrets-exporter` on `main`; selftest green.
3. Merge 014 (workflow and runner together; the workflow does nothing until dispatched). The `main` ruleset must be on.
4. Tag: `git tag rust-ci-runner-v0.6.0 <merge-commit-on-main> && git push origin rust-ci-runner-v0.6.0`; the release workflow builds, smoke-tests and moves `latest`.
5. Owner adds `[export]` to the private repo's `.factory-ci.toml` (slot to name), sets `FACTORY_CI_EXPORT_SLOTS`.
6. Back up the target project. First dispatch with `dry_run` true; read the step header and the counts.
7. First real run with one throwaway name; check it, update it, delete it in the Bitwarden web app.
8. Real names.

Rollback, in order: (1) `gh workflow disable factory-ci-export`; (2) revoke the export token and delete its machine account; (3) read the last count line to see what changed; (4) restore overwritten values by hand from the backup (always-upsert has no undo); (5) only then clear `RUNNER_IMAGE_DIGEST` or re-pin it, and remove the Environment if retiring the feature. A written secret stays: delete it in the web app (the feature never deletes). A pin to 0.5.0 breaks the export (step 1 fails early) and fails the `ci` run of any repo whose file has `[export]`, because 0.5.0 refuses an unknown key (`invalid TOML`): do not add `[export]` before 0.6.0 is `latest`, and remove it before pinning an older digest.

## Open risks

- R1 argv exposure (T4), accepted by the lead default.
- R2 `bws` argv shapes unverified (never run). The throwaway write is the real check.
- R4 Slot values over the OS limit for argument plus environment: the step fails to start. Keep total under 512 KiB.
- R5 013 is unmerged and may change `ci.rs`, `main.rs`, `log.rs` or `watch.rs`; T007 and T010 conflict first. Rebase and rerun the selftest.
- R6 Old runners refuse `[export]`: the order in Rollout matters.
- R7 The Bitwarden value limit is only known from the SDK (25,000); the owner confirms.
- R8 Standing note "no workflow YAML edits, toml only" (2026-11-28): one new file by the owner's explicit decision; no existing workflow changes.
- R10 Target project conflict (D15): pipelines read only `FACTORY_CI_BWS_PROJECT` (or the docker project), so a separate export project holds values pipelines cannot read, and the pipeline project gives the write token power over `FACTORY_CI_REPOS` and `FACTORY_CI_TOKEN`. The owner decides before the first real run.
- R11 `secret edit` drops extra project links; the exporter cannot see them (assumption: a secret has one project).
- R12 Entry numbers in `FACTORY_CI_EXPORT_SLOTS` shift when the watch list is reordered.
- R13 Whether GitHub masks every line of a multi-line slot value in the step header is unverified; the first dry run checks.
- R14 `jq` on the hosted runner is assumed (preinstalled on `ubuntu-24.04`); a missing `jq` fails the step before the runner starts.
