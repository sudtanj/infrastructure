---

description: "Task list for the secrets exporter"
---

# Tasks: Secrets exporter, from GitHub Actions secrets into Bitwarden

**Input**: `specs/014-secrets-exporter/` (spec.md, plan.md, research.md, data-model.md, contracts/export-cli.md, contracts/export-workflow.md, quickstart.md, devops-review.md, security-review.md)

**Prerequisites**: plan.md, spec.md. The full brief of each task is in plan.md under "Ordered steps and engineer briefs"; IDs match. This branch is stacked on `013-bitwarden-watch-list` (013 code is in its history). Tasks marked `[013]` edit or call code that 013 owns: rebase on `main` once 013 merges, and the pull request merges only after 013 does.

**Tests**: required (constitution Principle V). Tests first in every code task; a test that waits for code carries `#[ignore = "test-first"]`, and the marker comes off with the code.

**Rules for everyone**:

- No cargo, docker, build or test on the agent VM (low RAM). Tests run in the selftest and the `rust-ci-runner` pipeline. Git and file reads only.
- Never write a secret value, token, Bitwarden name or real repo name anywhere: files, logs, commits, messages, fixtures. Use `SECRETMARK_*` markers, `owner/name`, `NAME_ONE`, `EXPORT_01`.
- No agent calls `bws` or `bw`, reads a Bitwarden token or creates a Bitwarden key. Every Bitwarden action is the owner's.
- `export.rs` must not contain `bws` or `bitwarden` (`rust-ci-runner/tests/no_vendor.rs`); `store.rs` owns every `bws` call.
- Do not touch any `.github/scripts/*.sh` or any workflow but the new one.
- Nothing that holds a token or a value derives `Debug`. No `#[allow(clippy::...)]`.

## Format: `[ID] [P?] [Story] Description`

`[P]` can run in parallel with its wave. Story: US1 copy, US2 fail safe, US3 dry run.

## Phase 0: Owner setup (no code, any time)

- [ ] T001 [Owner] Bitwarden: count machine accounts and projects (free plan: 3 each; two accounts and two projects are in use); create or free the slot; pick the target project (quickstart step 1, plan D15, R10); back it up; create a machine account with "Can read, write" on the target only, token with a 30 day expiry; confirm the value limit (SDK figure 25,000 characters). Accept: the token exists, scoped to one project, with an expiry; the backup file exists; the limit is noted in the plan's R7. Quickstart steps 0 to 3 and 9.
- [ ] T002 [Owner] GitHub: create the Environment `factory-ci-export` (custom branch policy `main` only, owner as required reviewer); add the secrets `BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_EXPORT` and `EXPORT_01`..; add the variables `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_EXPORT` (UUID), `FACTORY_CI_EXPORT_SLOTS`. Accept: quickstart steps 4 to 6 done. Depends on T001.
- [ ] T003 [Owner] The private repo is in `FACTORY_CI_REPOS` with an `id`; note its entry number, which `FACTORY_CI_EXPORT_SLOTS` uses. Accept: `plan --check` of the list is clean (the owner's own command). Quickstart step 10.
- [ ] T016 [Owner] Protections: read back the Environment branch policy and reviewer; confirm the `main` ruleset (pull request, code-owner review for `.github/**`, `rust-ci-runner/**`, `.specify/**`, no force-push, no deletion) and tag protection for `rust-ci-runner-v*`; list repository and organization secrets and confirm nothing unexpected. Accept: each confirmed in the owner's note before the first run. Quickstart steps 4, 7, 8. Security S2.

## Phase 1: Wave A, parallel (disjoint files)

- [ ] T004 [P] [US2] `rust-ci-runner/src/pipeline.rs`: `File.export` map, `parse_export`, `MAX_EXPORT = 50`, `valid_export_name`, slot grammar. Test first, inline: pairs sorted by slot; no table, empty table, `EXPORT_00`, `EXPORT_51`, `EXPORT_1`, `export_01`, `OTHER` key, non-string value, lowercase name, 129 characters, `BWS_X`, `PATH`, `1BAD`, two slots with one name each refuse (messages hold `slot NN` only, never a non-slot key or a name); 50 slots and 128 characters pass; top-level `extra = 1` refused; export-only file passes `parse_export`, fails `parse` with `no steps defined`; a file with steps and `[export]` parses to the same steps as without (I10). Covers FR-009 to FR-012, I5, I10.
- [ ] T005 [P] [US1] `rust-ci-runner/src/store.rs` and `store_tests.rs`: `usable_secret` to `pub(crate)`, `Row`, `list_rows`, `create_secret`, `edit_secret`, `WriteError`, one retry after a pause (0 in tests), never on 400/401/403. Test first with the stub-`bws` style of `store_tests.rs`: argv shapes of the contract (`create -o none -- KEY VALUE PROJECT`, `edit --value=VALUE -o none -- ID`); a value starting with `-` is one argv entry; cleared environment plus `PATH`, `HOME`, the one token passed in, valid `BWS_SERVER_URL`; a target list sends the token it was given and no other token variable (devops blocker 2); 30 s cap; output dropped; 401/403 words give `Rejected`; non-array list answer is `Unreachable`; retry count and pause; existing `usable_secret` tests unchanged; a grep test shows `store.rs` has no `secret delete`. Confirm the argv shapes against the pinned `bws` source by reading. Covers FR-019, FR-022, FR-026, FR-027 (store half), I2, I12 (store half).
- [ ] T006 [P] [US2] `rust-ci-runner/src/log.rs`: the new `FAULTS` texts and the `who == "export"` arm of `public_form` (grammar in contracts/export-cli.md). Test first, inline: every accepted line (slot 01 to 50, all nine reasons, both count lines with `skipped`); markers, long text, newline, `slot 1`, `slot 51`, non-digit counts give `None`; `runner` lines unchanged. Covers FR-029, I3 (grammar half), I13.
- [ ] T007 [P] [US2] [013] `rust-ci-runner/src/ci.rs`, `ci_tests.rs`: `identity` returns `default_branch` (empty or non-ref-shaped is an error); `fetch_ref(repo, git_ref, run_id, work, token, s)`; both `pub(crate)`. Test first: default branch returned; missing or `../x` default branch refused; every existing `ci_tests` case unchanged. Covers FR-008 (branch half).
- [ ] T008 [P] [US1] `rust-ci-runner/src/export.rs` (core, pure), `export_tests.rs`, `lib.rs` (`pub mod export;`, `mod export_tests;`): `Source::parse`, `Allowance`, `value_problem` (calls `store::usable_secret`), `pick_values`, `decide`, `Counts` and the exact lines. Test first: source boundaries 0/1/100/101/01, `a/b/c`, `owner/..`, 141 characters, Unicode, URL, newline; allowance grammar and check; values 7 and 8 per line (single and multi-line with one 7-character line), NUL, tab, trailing newline, surrounding whitespace, 25,000/25,001 characters, over 32,768 bytes, empty; unmapped keys and `github_token` never read; `decide` for 0, 1 equal, 1 different, 2 rows; counts sum with `skipped` (I1), I8. Covers FR-004, FR-013 to FR-018, FR-020, FR-021, FR-025.
- [ ] T012 [P] [US2] `rust-ci-runner/tests/export_workflow.rs` (`#[ignore = "test-first"]` until T013): the 13 checks of contracts/export-workflow.md including the mutation self-test (lower-case `tojson(secrets)`, `format(... secrets)`, `secrets[`, third step, print command, `pipefail`, missing `--ulimit core=0`). Covers FR-001 to FR-003, FR-031 to FR-035, SC-005, I14.
- [ ] T014 [P] `.specify/memory/constitution.md`: Principle II carve-out for the export Environment, version 1.3.0, Sync Impact comment, `Last Amended`. Accept: grep finds `1.3.0` and the new bullet; the bullet says exportable values and two tokens (one read, one write-scoped), own Environment, `main` only with a required reviewer, named `env:` entries never `toJSON(secrets)`, values go to Bitwarden and nowhere else. The pull request text states the reason and lists the workflow and runner parts that comply.

## Phase 2: Wave B

- [ ] T009 [US1] [US2] [US3] [013] `rust-ci-runner/src/export.rs` (orchestration `run`), `export_tests.rs`. Test first with fake `bws`, `git` and API: US1.1 to US1.4; US2.1 to US2.5; US3.1; SC-002; edit retried once after a pause; create retried only after a fresh list shows the key absent (I6); one write fails and the rest go on, exit 1; 401 on list gives `secret store rejected the access token`, no write; source off the list stops before any `git` call (I11); dry run makes one list call and no write (I7); checkout directory gone on every path (I9); a skipped slot keeps exit 0; the count sum holds after the 8-minute deadline (clock seam), three consecutive transient failures and a rejected token mid-run (I1); token per call, the watch-list call has only the read token and every target call only the write token (I12); file read error text never reaches output; no entry line for `--repo`. Depends on T004, T005, T006, T007, T008. Covers FR-006 to FR-008, FR-013, FR-014 to FR-016, FR-019 to FR-028, FR-030.
- [ ] T010 [US2] [013] `rust-ci-runner/src/main.rs`, `job_tests.rs`, `rust-ci-runner/tests/cli.rs`: the `export-secrets` arm, usage, both tokens read once and removed, `silence_panics()`, bws cap 30 s, pause 2 s, deadline 8 minutes. Test first: the arm test in `job_tests.rs` demands `silence_panics()` in the new arm; `tests/cli.rs`: no flag, repeated flag, `--entry 0`, `--entry 101` give `[runner] bad arguments` and nothing else; `help` lists `export-secrets`. Depends on T009.
- [ ] T011 [US2] `export_tests.rs`: hostile marker test (SC-003, I3, I13): markers in `source`, folder, file text (a Bitwarden-name marker and a non-slot key included), mapped and unmapped slot values, `bws` stdout and stderr, git stderr, API body; stdout, stderr, work directory and its files hold none, base64 forms included; an unchanged value never reaches argv. Depends on T009; parallel with T010.

## Phase 3: Wave C

- [ ] T013 [US1] [013] `.github/workflows/factory-ci-export.yml` as in contracts/export-workflow.md (two steps, 52 named secrets, image preflight, container flags); remove the `ignore` from T012. Accept: T012 passes by reading the file; no existing workflow changed. Depends on T010, T012.
- [ ] T015 `rust-ci-runner/Cargo.toml` and `Cargo.lock` root package to `0.6.0`: `sed -i '/^name = "rust-ci-runner"$/{n;s/^version = .*/version = "0.6.0"/}' rust-ci-runner/Cargo.lock` and the `Cargo.toml` version line (no cargo). Accept: both say `0.6.0`, only the root package block of the lock file changed. Depends on T010.

## Phase 4: Docs, last

- [ ] T017 `README.md`, `rust-ci-runner/README.md`, and the GitHub repository description (`gh repo edit sudtanj/infrastructure --description ...`, run by the lead). Content per plan T017: `[export]` slot table, workflow inputs, 50 slots, `FACTORY_CI_EXPORT_SLOTS`, owner actions, argv limit, public leak of a typed `source`, always-upsert with no undo and the backup, new secret and variable names in the root README tables, the rule not to add `[export]` before 0.6.0 is `latest`, one running and one pending dispatch, rollback order; fix the stale README line "Optional: make the GHCR package public and drop the login step"; change "a project that holds only the four keys" if the owner picks target (a). Accept: grep of both READMEs finds `factory-ci-export`, `[export]` and `BWS_ACCESS_TOKEN_EXPORT`; the description matches. Depends on every other task.

## Dependencies and order

- Owner tasks T001 to T003 and T016 any time; T002 needs T001. T016 gates the first real run, not the code.
- Wave A in parallel: T004, T005, T006, T007, T008, T012, T014.
- Wave B: T009 after T004 to T008; then T010 and T011 in parallel.
- Wave C: T013 after T010 and T012; T015 after T010.
- T017 last. Task count: 17 (T001 to T017), 4 owner tasks.
- Merge gate: 013 on `main`, rebase, selftest green. Then tag `git tag rust-ci-runner-v0.6.0 <merge-commit-on-main> && git push origin rust-ci-runner-v0.6.0` (owner or lead), then the quickstart first run.

## Coverage

FR-001 to FR-003 T012; FR-004, FR-005 T008, T010; FR-006, FR-007 T009; FR-008 T007, T009; FR-009 to FR-012 T004; FR-013 T008, T009; FR-014 to FR-018 T008, T009; FR-019 to FR-025 T005, T008, T009; FR-026 to FR-028 T005, T009, T013 (timeout); FR-029 T006; FR-030 T009, T011; FR-031, FR-032 T012, T013; FR-033 T012, T013; FR-034 T012; FR-035 T010, T012, T013; FR-036 every code task; FR-037 T017. SC-001 the owner run; SC-002 T009; SC-003 T011; SC-004 quickstart; SC-005 T012; SC-006 CI. Owner actions 0 to 9: T001, T002, T003, T016.
