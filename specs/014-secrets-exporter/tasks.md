---

description: "Task list for the secrets exporter"
---

# Tasks: Secrets exporter, from GitHub Actions secrets into Bitwarden

**Input**: `specs/014-secrets-exporter/` (spec.md, plan.md, research.md, data-model.md, contracts/export-cli.md, contracts/export-workflow.md, quickstart.md; reviews: devops-review.md, security-review.md, critic-review.md)

**Prerequisites**: plan.md, spec.md. The full brief of each task is in plan.md under "Ordered steps and engineer briefs"; IDs match. Feature 013 is on `main` and in this branch's history.

**Tests**: required (constitution Principle V). Tests first in every code task; a test that waits for code carries `#[ignore = "test-first"]`, and the marker comes off with the code.

**Rules for everyone**:

- No cargo, docker, build or test on the agent VM (low RAM). Tests run in the selftest and the `rust-ci-runner` pipeline. Git and file reads only.
- Never write a secret value, token, Bitwarden name or real repo name anywhere. Use `SECRETMARK_*` markers, `owner/name`, `NAME_ONE`, `EXPORT_01`.
- No agent calls `bws` or `bw`, reads a Bitwarden token or creates a Bitwarden key. Every Bitwarden action is the owner's.
- `export.rs` must not contain `bws` or `bitwarden` (`rust-ci-runner/tests/no_vendor.rs`); `store.rs` owns every `bws` call.
- Do not touch any `.github/scripts/*.sh` or any workflow but the new one.
- Nothing that holds a token or a value derives `Debug`. No `#[allow(clippy::...)]`.

## Format: `[ID] [P?] [Story] Description`

`[P]` can run in parallel with its wave. Story: US1 copy, US2 fail safe, US3 dry run.

## Phase 0: Owner setup (no code, any time)

- [ ] T001 [Owner] Bitwarden: count machine accounts (free plan 3, two in use); back up the default project (and the docker project if an `allow_docker` entry will export); create the export machine account with "Can read, write" on those projects and a 30 day token; confirm the value limit (SDK figure 25,000 characters). Accept: token exists with an expiry; backup file exists; limit noted in plan R7. Quickstart steps 0 to 2, 8.
- [ ] T002 [Owner] GitHub: create the Environment `factory-ci-export` (custom branch policy `main` only, owner as required reviewer); add secrets `BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_EXPORT`, `EXPORT_01`..; add variables `FACTORY_CI_BWS_PROJECT`, `FACTORY_CI_BWS_PROJECT_DOCKER`. Accept: quickstart steps 3 to 5 done. Depends on T001.
- [ ] T003 [Owner] The private repo is in `FACTORY_CI_REPOS` with an `id`; each name to export is in the entry's `secrets` with `secret_branches` set; note the entry number. Accept: `plan --check` of the list is clean. Quickstart step 9.
- [ ] T016 [Owner] Protections: Environment branch policy and reviewer read back; tag protection for `rust-ci-runner-v*`; repository and organization secrets listed and checked. No `main` ruleset (owner decision). Accept: each confirmed in the owner's note before the first run. Quickstart steps 3, 6, 7.

## Phase 1: Wave A, parallel (disjoint files)

- [x] T004 [P] [US2] `rust-ci-runner/src/pipeline.rs`: `File.export` map, `parse_export`, `MAX_EXPORT = 50`, `valid_export_name`, slot grammar. Test first, inline: pairs sorted by slot; no table, empty table, `EXPORT_00`, `EXPORT_51`, `EXPORT_1`, `export_01`, `OTHER` key, non-string value, lowercase name, 129 characters, `BWS_X`, `PATH`, `1BAD`, two slots with one name refuse (messages hold `slot NN` only); 50 slots and 128 characters pass; top-level `extra = 1` refused; export-only file passes `parse_export`, fails `parse` with `no steps defined`; a file with steps and `[export]` parses to the same steps as without (I10). Covers FR-009 to FR-012, I5, I10.
- [x] T005 [P] [US1] `rust-ci-runner/src/store.rs`, `store_tests.rs`: `usable_secret` to `pub(crate)`, `Row`, `list_rows`, `create_secret`, `edit_secret`, `WriteError`. Test first with the stub-`bws` style of `store_tests.rs`: argv shapes (`create -o none -- KEY VALUE PROJECT`, `edit --value=VALUE -o none -- ID`); a value starting with `-` is one argv entry; cleared environment plus `PATH`, `HOME`, the one token passed in, valid `BWS_SERVER_URL`; a target list sends the token it was given and no other token variable; 30 s cap; output dropped; 401/403 words give `Rejected`; non-array list answer is `Unreachable`; existing `usable_secret` tests unchanged; a grep test shows `store.rs` has no `secret delete`. Confirm the argv shapes against the pinned `bws` source by reading. No retry code. Covers FR-019, FR-022, FR-026, I2, I12 (store half).
- [x] T006 [P] [US2] `rust-ci-runner/src/log.rs`: new `FAULTS` texts and the `who == "export"` arm of `public_form`. Test first, inline: every accepted line (slot 01 to 50, nine reasons, both count lines with `skipped`); markers, long text, newline, `slot 1`, `slot 51`, non-digit counts give `None`; `runner` lines unchanged. Covers FR-029, I13.
- [x] T007 [P] [US2] `rust-ci-runner/src/ci.rs`, `ci_tests.rs`: `identity` returns `default_branch` (empty or non-ref-shaped is an error); `fetch_ref(repo, git_ref, run_id, work, token, s)`; both `pub(crate)`. Test first: default branch returned; missing or `../x` refused; every existing `ci_tests` case unchanged. Covers FR-008 (branch half).
- [x] T008 [P] [US1] `rust-ci-runner/src/export.rs` (core, pure), `export_tests.rs`, `lib.rs` (`pub mod export;`, `mod export_tests;`): `parse_entry`, `value_problem` (calls `store::usable_secret`), `pick_values`, `decide`, `check_listed` (every mapped name in the entry's `secrets`), `target_project`, `Counts` and the exact lines. Test first: entry boundaries 0/1/100/101/01, a name, URL, newline, Unicode, 141 characters; values 7 and 8 per line (single and multi-line with one 7-character line), NUL, tab, trailing newline, surrounding whitespace, 25,000/25,001 characters, over 32,768 bytes, empty; unmapped keys and `github_token` never read; `decide` for 0, 1 equal, 1 different, 2 rows; a mapped name not in `secrets` fails `check_listed`; `allow_docker` picks the docker project; counts sum (I1), I8. Covers FR-004, FR-013 to FR-018, FR-020, FR-021, FR-025.
- [x] T012 [P] [US2] `rust-ci-runner/tests/export_workflow.rs` (`#[ignore = "test-first"]` until T013): the 7 checks of contracts/export-workflow.md, no mutation self-test. Covers FR-001 to FR-003, FR-031, FR-032, FR-034, SC-005.
- [x] T014 [P] `.specify/memory/constitution.md`: Principle II carve-out for the export Environment, version 1.3.0, Sync Impact comment, `Last Amended`. Accept: grep finds `1.3.0` and the bullet; it says exportable values and two tokens (one read, one write-scoped), own Environment, `main` only with a required reviewer, named `env:` entries never `toJSON(secrets)`, values go to Bitwarden only. The pull request text states the reason.

## Phase 2: Wave B

- [x] T009 [US1] [US2] [US3] `rust-ci-runner/src/export.rs` (orchestration `run`), `export_tests.rs`. Test first with fake `bws`, `git` and API: US1.1 to US1.5; US2.1 to US2.5; US3.1; SC-002; one write fails and the rest go on, exit 1, no retry (the stub sees one call for the failed write); 401 on list gives `secret store rejected the access token`, no write; entry off the list stops before any `git` call (I11); dry run makes one list call and no write (I7); checkout directory gone on every path (I9); a skipped slot keeps exit 0; a name missing from the entry's `secrets` refuses the whole list before stdin is read and before any write; docker entry targets the docker project, a missing docker id gives `export project unusable`; token per call, the watch-list call only the read token and every target call only the write token (I12); file read error text never reaches output; no `secret delete`. Depends on T004 to T008. Covers FR-006 to FR-008, FR-013 to FR-016, FR-018 to FR-028, FR-030.
- [x] T010 [US2] `rust-ci-runner/src/main.rs`, `job_tests.rs`, `rust-ci-runner/tests/cli.rs`: the `export-secrets` arm, usage, both tokens read once and removed, `silence_panics()`, bws cap 30 s. Test first: the arm test in `job_tests.rs` demands `silence_panics()` in the new arm; `tests/cli.rs`: no flag, repeated flag, `--entry 0`, `--entry 101`, `--repo x/y` give `[runner] bad arguments` and nothing else; `help` lists `export-secrets`. Depends on T009.
- [x] T011 [US2] `export_tests.rs`: hostile marker test (SC-003, I3, I13): markers in `source`, folder, file text (a Bitwarden-name marker and a non-slot key included), mapped and unmapped slot values, `bws` stdout and stderr, git stderr, API body; stdout, stderr, work directory and files hold none, base64 forms included; an unchanged value never reaches argv. Depends on T009; parallel with T010.
- [x] T017 [US2] `export_tests.rs`: bad `folder` values `..`, `/abs`, `a/b`, empty, `a\nb`, `-x` each give `[runner] bad arguments`, and the stub records zero `bws`, `git` and API calls (FR-005); `.` and a plain name (`proj`) pass the check. Depends on T009 and T011 (same file, runs after T011). Covers FR-005.

## Phase 3: Wave C

- [x] T013 [US1] `.github/workflows/factory-ci-export.yml` as in contracts/export-workflow.md (two steps, 52 named secrets, image preflight, container flags); remove the `ignore` from T012. Accept: T012 passes by reading the file; no existing workflow changed; the path filter `.github/workflows/factory-ci*.yml` makes the selftest run for it. Depends on T010, T012.
- [x] T015 `rust-ci-runner/Cargo.toml` and `Cargo.lock` root package to `0.6.0`: `sed -i '/^name = "rust-ci-runner"$/{n;s/^version = .*/version = "0.6.0"/}' rust-ci-runner/Cargo.lock` and the `Cargo.toml` version line (no cargo). Accept: both say `0.6.0`, only the root package block of the lock file changed. Depends on T010.

## Phase 4: Docs, last

- [x] T018 `README.md`, `rust-ci-runner/README.md`, and the GitHub repository description (`gh repo edit sudtanj/infrastructure --description ...`, run by the lead). Content: `[export]` slot table, workflow inputs (`source` is the entry number), 50 slots, owner steps including "add the name to the entry's `secrets` first", the target project (default, or docker for `allow_docker`), the argv limit, always-upsert with no undo and the backup, values with a line under 8 characters or a trailing newline are refused, new secret and variable names in the root README tables, the rule not to add `[export]` before 0.6.0 is `latest`, one running and one pending dispatch, rollback order, and the upgrade path (a per-entry slot allowance) if outside writers appear. Accept: grep of both READMEs finds `factory-ci-export`, `[export]` and `BWS_ACCESS_TOKEN_EXPORT`; the description matches. Depends on every other task.

## Dependencies and order

- Owner tasks T001 to T003 and T016 any time; T002 needs T001. T016 gates the first real run, not the code.
- Wave A in parallel: T004, T005, T006, T007, T008, T012, T014.
- Wave B: T009 after T004 to T008; then T010 and T011 in parallel; T017 after T011.
- Wave C: T013 after T010 and T012; T015 after T010.
- T018 last. Task count: 18 (T001 to T018), 4 owner tasks.
- Merge gate: selftest green on the branch, then the owner merges directly (no pull-request gate). Then tag `git tag rust-ci-runner-v0.6.0 <merge-commit-on-main> && git push origin rust-ci-runner-v0.6.0`, then the quickstart first run.

## Coverage

FR-001 to FR-003 T012; FR-004 T008, T010; FR-005 T017; FR-006, FR-007 T009; FR-008 T007, T009; FR-009 to FR-012 T004; FR-013 T008, T009; FR-014 to FR-017 T008, T009; FR-018 T008, T009; FR-019 to FR-025 T005, T008, T009; FR-026 T005, T009; FR-027, FR-028 T009, T013 (timeout); FR-029 T006; FR-030 T009, T011; FR-031, FR-032 T012, T013; FR-033 T013 (review); FR-034 T012; FR-035 T010, T012, T013; FR-036 every code task; FR-037 T018. SC-001 owner run; SC-002 T009; SC-003 T011; SC-005 T012; SC-006 CI. T014, T015, T016 trace to research R-9, R-8 and the security review S2 (not to an FR). Owner actions 0 to 7: T001, T002, T003, T016.
