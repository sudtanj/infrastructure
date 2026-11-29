---

description: "Task list for the secrets exporter"
---

# Tasks: Secrets exporter, from GitHub Actions secrets into Bitwarden

**Input**: `specs/014-secrets-exporter/` (spec.md, plan.md, research.md, data-model.md, contracts/export-cli.md, contracts/export-workflow.md, quickstart.md)

**Prerequisites**: plan.md, spec.md. The full brief of each task is in plan.md under "Ordered steps and engineer briefs"; IDs match. This branch is stacked on `013-bitwarden-watch-list` (013 code is in its history). Tasks marked `[013]` edit or call code that 013 owns: rebase on `main` once 013 merges, and the pull request merges only after 013 does.

**Tests**: required (constitution Principle V). Tests first; a test that waits for code carries `#[ignore = "test-first"]`, and the marker comes off with the code.

**Rules for everyone**:

- No cargo, docker, build or test on the agent VM (low RAM). Tests run in the selftest and the `rust-ci-runner` pipeline. Git and file reads only.
- Never write a secret value, token or real repo name anywhere: files, logs, commits, messages, fixtures. Use `SECRETMARK_*` markers, `owner/name` and `NAME_ONE`.
- No agent calls `bws` or `bw`, reads a Bitwarden token or creates a Bitwarden key. Every Bitwarden action is the owner's.
- `export.rs` must not contain `bws` or `bitwarden` (`rust-ci-runner/tests/no_vendor.rs`); `store.rs` owns every `bws` call.
- Do not touch any `.github/scripts/*.sh` or any workflow but the new one.
- Nothing that holds a token or a value derives `Debug`. No `#[allow(clippy::...)]`.

## Format: `[ID] [P?] [Story] Description`

`[P]` can run in parallel with its wave. Story: US1 copy, US2 fail safe, US3 dry run.

## Phase 0: Owner setup (no code, any time)

- [ ] T001 [Owner] Bitwarden: create a machine account with write access to the target project only; keep its token for T002; confirm the Bitwarden value limit (the SDK figure is 25,000 characters). Accept: the token exists, scoped to one project; the limit is noted in the plan's R7. Quickstart steps 1 and 6.
- [ ] T002 [Owner] GitHub: create the Environment `factory-ci-export` (branches: `main` only); add the secrets `BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_EXPORT` and one per value to export; add the variable `FACTORY_CI_BWS_PROJECT_EXPORT` (and `FACTORY_CI_BWS_PROJECT` if not repo-level); check repo-level and organization-level secrets are empty or acceptable to export. Accept: quickstart steps 2 to 5 done. Depends on T001.
- [ ] T003 [Owner] The private repo is in `FACTORY_CI_REPOS` with an `id`; note its entry number. Accept: `plan --check` of the list is clean (the owner's own command). Quickstart step 7.

## Phase 1: Wave A, parallel (disjoint files)

- [ ] T004 [P] [US2] `rust-ci-runner/src/pipeline.rs`: `Export` struct (`deny_unknown_fields`), `File.export`, `MAX_EXPORT = 50`, `valid_export_name` (`valid_secret_name` plus `^[A-Z_][A-Z0-9_]{0,127}$`), `parse_export` (no `validate()`). Tests first, inline in `pipeline.rs`: names kept in order; no table, empty list, 51 names, repeat, lowercase, 129 characters, `BWS_X`, `PATH`, `1BAD` each refuse (messages hold `name P` only); 50 names and 128 characters pass; `[export] extra = 1` and top-level `extra = 1` refused; export-only file passes `parse_export`, fails `parse` with `no steps defined`; a file with steps and `[export]` parses to the same steps as without (I10). Covers FR-009 to FR-012, I5, I10.
- [ ] T005 [P] [US1] `rust-ci-runner/src/store.rs` and `store_tests.rs`: `Row`, `list_rows`, `create_secret`, `edit_secret`, `WriteError`. Tests first with the stub-`bws` style of `store_tests.rs`: argv shapes of the contract (`create -o none -- KEY VALUE PROJECT`, `edit --value=VALUE -o none -- ID`); a value starting with `-` is one argv entry in both; cleared environment plus `PATH`, `HOME`, token, valid `BWS_SERVER_URL`; 30 s cap; output dropped; 401/403 words give `Rejected`; non-array list answer is `Unreachable`; a grep test shows `store.rs` has no `secret delete`. Confirm the argv shapes against the pinned `bws` source by reading. Covers FR-019, FR-022, FR-026, FR-027 (store half), I2.
- [ ] T006 [P] [US2] `rust-ci-runner/src/log.rs`: the new `FAULTS` texts and the `who == "export"` arm of `public_form` (grammar in contracts/export-cli.md). Tests first, inline: every accepted line; markers, long text, newline, non-digit counts give `None`; `runner` lines unchanged. Covers FR-029, I3 (grammar half).
- [ ] T007 [P] [US2] [013] `rust-ci-runner/src/ci.rs`, `ci_tests.rs`: `identity` returns `default_branch` (empty or non-ref-shaped is an error); `fetch_ref(repo, git_ref, run_id, work, token, s)`; both `pub(crate)`. Tests first: default branch returned; missing or `../x` default branch refused; every existing `ci_tests` case unchanged. Covers FR-008 (branch half).
- [ ] T008 [P] [US1] `rust-ci-runner/src/export.rs` (core, pure), `export_tests.rs`, `lib.rs` (`pub mod export;`, `mod export_tests;`): `Source::parse`, `value_problem`, `pick_values`, `decide`, `Counts` and the exact lines. Tests first: all cases in plan T008 (source boundaries 0/1/100/101/01, `a/b/c`, `owner/..`, 141 characters, Unicode, URL, newline; values 25,000/25,001, NUL, short line, multi-line, empty; ambiguous keys; unlisted and `github_token` never read; `decide` for 0, 1 equal, 1 different, 2 rows; counts sum, I1, I8). Covers FR-004, FR-013 to FR-018, FR-020, FR-021, FR-025.
- [ ] T012 [P] [US2] `rust-ci-runner/tests/export_workflow.rs` (`#[ignore = "test-first"]` until T013): the nine checks of contracts/export-workflow.md. Covers FR-001 to FR-003, FR-031 to FR-033, SC-005.
- [ ] T014 [P] `.specify/memory/constitution.md`: Principle II carve-out for the export Environment, version 1.3.0, Sync Impact comment, `Last Amended`. Accept: grep finds `1.3.0` and the new bullet; the bullet says values and one write-scoped token, own Environment, `main` only, values go to Bitwarden and nowhere else. Governance: the pull request text states the reason and lists the workflow and runner parts that comply.

## Phase 2: Wave B

- [ ] T009 [US1] [US2] [US3] [013] `rust-ci-runner/src/export.rs` (orchestration `run`), `export_tests.rs`. Tests first with fake `bws`, `git` and API: US1.1 to US1.4; US2.1 to US2.3; US3.1; SC-002 (second run, zero create or edit calls); edit retried once; create retried only after a fresh list shows the key absent (I6); one write fails and the rest go on, exit 1 (FR-023); 401 on list gives `secret store rejected the access token`, no write; source off the list stops before any `git` call (I11); dry run makes one list call and no write (I7); checkout directory gone on every path including a forced error (I9); count sum (I1). Depends on T004, T005, T006, T007, T008. Covers FR-006 to FR-008, FR-019 to FR-028, FR-030.
- [ ] T010 [US2] [013] `rust-ci-runner/src/main.rs`, `job_tests.rs`, `rust-ci-runner/tests/cli.rs`: the `export-secrets` arm, usage, both tokens read once and removed, `silence_panics()`, bws cap 30 s. Tests first: the arm test in `job_tests.rs` demands `silence_panics()` in the new arm; `tests/cli.rs`: no flag, repeated flag, `--entry 0`, `--entry 101` give `[runner] bad arguments` and nothing else; `help` lists the command. Depends on T009.
- [ ] T011 [US2] `export_tests.rs`: hostile marker test (SC-003, I3): markers in `source`, folder, file text, listed and unlisted JSON values, `bws` stdout and stderr, git stderr, API body; stdout, stderr, work directory and its files hold none, base64 forms included; an unchanged value never reaches argv. Depends on T009; parallel with T010.

## Phase 3: Wave C

- [ ] T013 [US1] [013] `.github/workflows/factory-ci-export.yml` as in contracts/export-workflow.md; remove the `ignore` from T012. Accept: T012 passes by reading the file; no existing workflow changed. Depends on T010, T012.
- [ ] T015 `rust-ci-runner/Cargo.toml` and `Cargo.lock` root package to `0.6.0` (edit with `sed`, no cargo). Accept: both say `0.6.0`. Depends on T010.

## Phase 4: Docs, last

- [ ] T016 `README.md`, `rust-ci-runner/README.md`, and the GitHub repository description (`gh repo edit sudtanj/infrastructure --description ...`, run by the lead). Content per plan T016: `[export]`, workflow inputs, owner actions, the argv limit, the public leak of a typed `source`, new secret and variable names in the root README tables, the rule not to add `[export]` before 0.6.0 is `latest`, the "no export before the release" rollback note. Accept: grep of both READMEs finds `factory-ci-export`, `[export]` and `BWS_ACCESS_TOKEN_EXPORT`; the description matches. Depends on every other task.

## Dependencies and order

- T001 to T003 (owner) any time; T002 needs T001.
- Wave A in parallel: T004, T005, T006, T007, T008, T012, T014.
- Wave B: T009 after T004 to T008; then T010 and T011 in parallel.
- Wave C: T013 after T010 and T012; T015 after T010.
- T016 last. Task count: 16 (T001 to T016), 3 owner tasks.
- Merge gate: 013 on `main`, rebase, selftest green. Then tag `rust-ci-runner-v0.6.0` (owner or lead), then the quickstart first run.

## Coverage (read-only check, `/speckit-analyze` still to run)

FR-001 to FR-003 T012; FR-004, FR-005 T008, T010; FR-006, FR-007 T009; FR-008 T007, T009; FR-009 to FR-012 T004; FR-013 to FR-018 T008, T009; FR-019 to FR-025 T005, T008, T009; FR-026 to FR-028 T005, T009, T013 (timeout); FR-029 T006; FR-030 T009, T011; FR-031, FR-032 T012, T013; FR-033 T012; FR-034 T016. SC-001 the owner run in the quickstart; SC-002 T009; SC-003 T011; SC-004 quickstart; SC-005 T012; SC-006 CI.
