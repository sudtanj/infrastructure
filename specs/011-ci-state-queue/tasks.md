---

description: "Task list for scheduled tick runs (repo-tag ledger), the step key schedule = true and the vault login by domain (runner 0.7.0 and 0.8.0; re-scoped 2026-11-29)"
---

# Tasks: Scheduled tick runs and a vault login for pipeline steps

**Input**: `specs/011-ci-state-queue/` (spec.md, plan.md, research.md, data-model.md, contracts/, quickstart.md). The full brief of each task is in plan.md under "Engineer briefs"; IDs match. The earlier task list (queue, state, artifacts) is in `deferred/tasks-full.md` and builds nothing now.

**Prerequisites**: branches start from current `main` (77a269a or later, runner 0.6.0), never from this documentation branch. Real names apply (`Pipeline::only`, `load_pipeline`, `prepare`, `secret_names`, `NO_JOB_SECRETS`, `Api`, `HttpApi`, `FAULTS`, `image::JOB_DEADLINE`, `Held::take`); if one changed, follow it.

**Tests**: required (constitution Principle V). They come first and must fail before the code exists.

**Rules for everyone**: no cargo, docker or builds on the agent VM (1 GB); tests run in the `rust-ci-runner` pipeline and the selftest. Never write, print or set a secret value; no agent runs `bws` or `bw`. `git add` with explicit paths. `.github/scripts/*` never changes; `rust-ci-runner/Dockerfile` changes only in T034, `factory-monorepo-ci.yml` only in T032, `factory-ci-tick.yml` only in T020. 0.7.0: `git diff --stat origin/main -- .github` lists only `factory-monorepo-ci.yml` (T032). 0.8.0: it adds `factory-ci-tick.yml` (T020). `redact.rs`, `watch.rs`, `log.rs` and every new file except `vault.rs` must not name the vendor (`rust-ci-runner/tests/no_vendor.rs`). The schedule token and vault credentials reach only `ledger.rs` and `vault.rs`. Every new public line, status text or problem line passes the 013 hostile-list test and names entries as `entry N`. Use membership asserts for `FAULTS`, never counts. Constrained fields are in `data-model.md`; tasks cite them as `data-model.md` `Entity.field`.

## Format: `[ID] [P?] [Story] Description`

- **[P]**: can run in parallel (different files, no unfinished dependency)
- Stories: US1 daily run once per slot (schedule, ledger, plan, job claim, status), US5 manual run of one marked step (0.7.0 without vault, 0.8.0 with it), US2 vault login by domain (0.8.0), US3 nothing leaks and keys stay runner-only, US4 `schedule = true` selects the steps

## Phase 1: Setup (serial)

- [ ] T001 Add the empty modules `schedule`, `ledger`, `vault` and test modules `ci_manual_tests`, `schedule_tests`, `ledger_tests`, `ledger_http_tests`, `pipeline_schedule_tests`, `plan_schedule_tests`, `job_schedule_tests`, `vault_tests` to `rust-ci-runner/src/lib.rs`, create the empty files, and declare `trait Claims` and its types in `rust-ci-runner/src/ledger.rs` (bodies unimplemented so tests compile); no dependency change (plan.md T001)

## Phase 2: Tests first (parallel, one file each; they serve all stories)

- [ ] T002 [P] [US1] Write the schedule tests in `rust-ci-runner/src/schedule_tests.rs`: regex table, `offset` rules, `due` at slot boundaries, `1d` with `15m` is 00:15 UTC, `7d` lands on Thursday, `stamp` format; cite `data-model.md` `Schedule.every`, `Schedule.offset` (FR-001)
- [ ] T003 [P] [US4] Write the pipeline tests in `rust-ci-runner/src/pipeline_schedule_tests.rs`: every refusal and the selection table of contracts/factory-ci-toml.md (push, scheduled, `ci`, `local`), vault entry validation, `docker = true` combinations; cite `data-model.md` `Step.schedule`, `Step.vault`, `Schedule.every` (FR-001, FR-042, FR-080, FR-081)
- [ ] T004 [P] [US1] Write the ledger tests in `rust-ci-runner/src/ledger_tests.rs` and `rust-ci-runner/src/ledger_http_tests.rs`, with the in-memory `FakeReleases` in `rust-ci-runner/src/fake.rs`: tag grammar and canary search over every tag, name, body and request path, stale boundaries (3599 and 3600, 120 and 121), `decide`, two racing creates, create timeout then lookup, other 4xx, patch retries, sweep keeps 4, fixed host and no redirects; cite `data-model.md` `Claim.tag`, `Claim.body` (FR-003, FR-063, FR-064, FR-078, FR-079, SC-004, SC-011)
- [ ] T005 [P] [US1] Write the plan tests in `rust-ci-runner/src/plan_schedule_tests.rs` and extend `rust-ci-runner/src/plan_hardening_tests.rs` (keep 012's `!r.secrets_ok` fixture free of schedule rows): ten-tick walk, never-ran schedule, unchanged sha, `prev == sha` marker, no `pending`, push wins, entry without `id`, ledger fault keeps push rows, blob cap and shared sha, backoff, stale `-0` then `-1`, stale `-1` posts one `error`, `secrets_ok` table, a 404 for the tag is "no claim"; cite `data-model.md` `Scheduled row` (FR-002, FR-064, FR-065, FR-068)
- [ ] T006 [P] [US1] Write the job tests in `rust-ci-runner/src/job_schedule_tests.rs` and `rust-ci-runner/src/job_tests.rs`: prepare names table, intake removes the variables, canaries for all six keys over every sink, status routing (cancel, refuse, prepare failure leave the push context unchanged), scheduled flow (nothing due, lost claim silent, claim then run then label), the 10-minute cap, pre-claim failures post `error` on the schedule context, `ci` and `local` skip marked steps, a valid vault list ends `vault unavailable` in 0.7.0; cite `data-model.md` `Runner keys`, `Scheduled row` (FR-004, FR-034, FR-035, FR-061, FR-066, FR-067, FR-069, FR-070, FR-072 to FR-074)
- [ ] T007 [P] [US3] Write the key, watch and log tests in `rust-ci-runner/src/store_tests.rs`, `rust-ci-runner/src/watch_tests.rs`, `rust-ci-runner/src/secret_names_tests.rs`: each of the six names refused in a watch `secrets` list, a pipeline `secrets` list and a vault `env`; `FAULTS` contains `vault unavailable`; closed grammar; cite `data-model.md` `Runner keys` (FR-034, FR-037)
- [ ] T008 [P] [US2] Write the vault tests in `rust-ci-runner/src/vault_tests.rs` with a fake `bw` script that records argv and environment to a temp file: exact call sequence, cleared environments, org and collection arguments, match table (https, http, subdomain, suffix trap, userinfo, port, none, two matches pick the lowest id in any input order), missing or empty field, short line, NUL, logout or wipe failure, `bw` absent, data directory gone before the first step, step environment holds only declared names, no item name, username, domain or value in any log; cite `data-model.md` `Vault read` (FR-042 to FR-047, FR-056, SC-007); ships in 0.8.0
- [ ] T030 [P] [US5] Write the manual-run tests in `rust-ci-runner/src/ci_manual_tests.rs`: `--step` parse, the gate table (private repo, ref `main`, literal `secret_branches`, marked step runs; other ref, pull-request and fork refs, unmarked or unknown name, non-private repo, `["main", "dev"]` all end `step not allowed`), run set is the step and its needs, no ledger or status call and no schedule token read, one `manual run` Loki line with no names, a marked vault step ends `vault unavailable` in 0.7.0, plain `ci` skips marked steps, `local --step` on a marked vault step ends `vault unavailable`, output dark for a step holding secrets; cite `data-model.md` `Step.schedule`, `Step.vault` (FR-082, FR-083, SC-012)

## Phase 3: Code, runner 0.7.0 (after T001 and each file's tests)

- [ ] T010 [P] [US1] Implement `parse`, `due` and `stamp` in `rust-ci-runner/src/schedule.rs`; cite `data-model.md` `Schedule.every`, `Schedule.offset`; after T002 (FR-001)
- [ ] T011 [US4] Add `Schedule`, `Step.schedule`, `Step.vault`, their validation, `for_push`, `for_schedule`, `vault_pairs` and `scheduled_secret_names` to `rust-ci-runner/src/pipeline.rs`, and give `load_pipeline` in `rust-ci-runner/src/job.rs` a run-kind argument with every caller updated (`ci.rs`, `job.rs`); cite `data-model.md` `Step.schedule`, `Step.vault`; after T003 and T010 (FR-001, FR-042, FR-080, FR-081)
- [ ] T012 [P] [US3] Add the six key-name constants and `WatchEntry::store_allowed` in `rust-ci-runner/src/store.rs` and `rust-ci-runner/src/watch.rs`, and `vault unavailable` to `FAULTS` in `rust-ci-runner/src/log.rs`; cite `data-model.md` `Runner keys`; after T007 (FR-034, FR-037, FR-066)
- [ ] T013 [US1] Implement tag, body, `stale`, `decide`, `HttpClaims`, `claim`, `finish` and `sweep` in `rust-ci-runner/src/ledger.rs` (the token only in the `Authorization` header of `api.github.com` calls) and the `Date` parser in `rust-ci-runner/src/util.rs`; cite `data-model.md` `Claim.tag`, `Claim.body`; after T004 (FR-003, FR-063, FR-064, FR-078, FR-079)
- [ ] T014 [US1] Add `Api::file`, `Api::release`, `TreeEntry.sha` to `rust-ci-runner/src/github.rs` and `rust-ci-runner/src/fake.rs`, and the scheduled rows, `secrets_ok = store_allowed || image rule`, backoff, ordering and drop rule, summary counts to `rust-ci-runner/src/plan.rs`, with `schedule_context` in `rust-ci-runner/src/projects.rs`; cite `data-model.md` `Scheduled row`; after T005, T010, T013 (FR-002, FR-065, FR-068)
- [ ] T015 [US1] Wire the tick `job` in `rust-ci-runner/src/job.rs`: prepare names for scheduled `main` rows (token, marked steps' `secrets`), intake of the six variables before any thread, `log.add_secrets` first, the order of plan.md D5 without the vault, the 10-minute deadline, the body label right after `run_pipeline`, the sweep, `job::status` routing by the push context, `ci` and `local` skip marked steps (`rust-ci-runner/src/ci.rs`); cite `data-model.md` `Runner keys`, `Scheduled row`; after T006, T011 to T014 (FR-003, FR-004, FR-061, FR-066 to FR-074, FR-081)
- [-] T016 Dropped: the `ci` change is part of T015.
- [ ] T017 Set the version to `0.7.0` in `rust-ci-runner/Cargo.toml` and the root entry of `rust-ci-runner/Cargo.lock`, and add the `ledger_http_tests::` and `job_schedule_tests::` process groups with matching `--skip` flags to `rust-ci-runner/.factory-ci.toml`; check `git diff --stat origin/main -- .github` lists only `factory-monorepo-ci.yml`; after T015, T031, T032 (FR-038)
- [ ] T031 [US5] Add `--step NAME` to `rust-ci-runner/src/ci.rs` (`Args.step`, the gate through `WatchEntry::store_allowed` and the repo's `private` flag, run set by `Pipeline::only` on a marked step, no claim, no status, no schedule token, Loki line `manual run`) and `step not allowed` to `FAULTS` in `rust-ci-runner/src/log.rs`; after T030, T011, T012 (FR-082, FR-083, FR-037)
- [ ] T032 [P] [US5] Add the optional input `step` to `.github/workflows/factory-monorepo-ci.yml` (concurrency group, an `env:` entry `STEP`, `${STEP:+--step "$STEP"}` on the `ci` argument list, the authorization-boundary sentence in the first comment); run `.github/scripts/factory-ci-lint-workflow.sh` and the shell tests; `git diff --stat origin/main -- .github` lists only this file (FR-039, FR-083)

**Checkpoint**: T001 to T017 are on `main`, the selftest and `make lint` pass, and the `rust-ci-runner` pipeline passes on that commit.

## Phase 4: Release 0.7.0 (serial, after the checkpoint)

- [ ] T018 Tag `rust-ci-runner-v0.7.0` on the passing `main` commit, wait for the existing release workflow, record the digest and check it with `docker pull` (FR-038)
- [ ] T019 Tick variable: record `gh variable get RUNNER_IMAGE_DIGEST`, set it to the verified digest, watch two ticks (`fail_tick=0`, the same commit statuses, no scheduled row, no new public line), and on any failure set the recorded digest back; owner-run, or agent-run when the owner approves in writing; after T018 (FR-038)

## Phase 5: Runner 0.8.0, the vault login (US2; after T018)

- [ ] T020 [P] [US2] Add the `install bw` step to the `run` job of `.github/workflows/factory-ci-tick.yml` after `install bws` per contracts/config-files.md; re-verify the version and SHA-256 pin against the release; run `.github/scripts/factory-ci-lint-workflow.sh` and the shell tests; `git diff --stat origin/main -- .github` lists only that file (FR-039, FR-075)
- [ ] T021 [US2] Owner actions and canaries C1 to C5 and C7 (quickstart section 4): entry `id` and `secret_branches` in the Bitwarden value, the scoped schedule token and the `main` ruleset, the release and tag trigger check, the Environment check, the Lucky Pot item URI; owner or approved agent; after T019 (spec Assumptions)
- [ ] T022 [US2] Implement the `bw` sequence, the https domain matcher, the value map and the wipe in `rust-ci-runner/src/vault.rs`, and allow `bw` in `rust-ci-runner/tests/no_vendor.rs`; cite `data-model.md` `Vault read`; after T008 (FR-042 to FR-047, FR-056)
- [ ] T023 [US2] Replace the 0.7.0 vault refusal with the read in `rust-ci-runner/src/job.rs` (order of plan.md D5 step 4, vault names in prepare for marked vault steps, values into `ctx.secrets` and the redactor first) and set the version to `0.8.0` in `rust-ci-runner/Cargo.toml` and `rust-ci-runner/Cargo.lock`; after T015, T022 (FR-044 to FR-047, FR-066)
- [ ] T024 [US2] Tag `rust-ci-runner-v0.8.0`, record the digest, repeat T019 with it; after T020, T023
- [ ] T025 [US2] Canary C6 (`bw --version` on the tick VM, one scratch scheduled row with a canary vault item) then the first real Lucky Pot run (quickstart sections 4 and 5): SC-010 measured; owner or approved agent; after T021, T024
- [ ] T033 [US5] Add the manual vault read to `rust-ci-runner/src/ci.rs`: the five `<repo>/FACTORY_CI_VAULT_*` names join the allowed names of the one `bws` call for a `--step` run of a marked vault step, `Held::take`, redactor first, `vault.rs`, wipe, run; extend `rust-ci-runner/src/ci_manual_tests.rs` and `rust-ci-runner/src/vault_tests.rs`; after T022, T031 (FR-044 to FR-047, FR-082, FR-083)
- [ ] T034 [P] [US5] Add `nodejs` and the pinned `bw` npm-build bundle (`ADD --checksum`, wrapper `/usr/local/bin/bw`, `RUN bw --version` on amd64) to `rust-ci-runner/Dockerfile` only; keep `USER 65532:65532` and `/rust-ci-runner`; re-verify the bundle pin and record image size and pull time (FR-084)
- [ ] T035 [US5] Supervised manual runs (quickstart section 5b): on 0.7.0 dispatch a marked step without `vault` on a scratch project and the refusal cases; on 0.8.0 dispatch the Lucky Pot `claim` step once, never printing a value; owner or approved agent; after T024, T034 (SC-012)

## Final Phase: Docs (last task)

- [ ] T026 Update `README.md`, `rust-ci-runner/README.md` and the GitHub repository description (`gh repo edit`) as listed in FR-041: the six keys, the least-privilege wording for the schedule token and the `main` ruleset, the claim releases and tags and the 4-claim retention, the `[schedule]`, `schedule = true` and `vault` syntax, the domain-match order and its subdomain caveat, the tick behaviour, the `main`-only rule and literal `secret_branches`, the entry `id`, the `bw` step and its pin, the stuck-claim runbook, the release checklist line, which entries can schedule, epoch-aligned slots with the offset example, the 10-minute cap, what is deferred and why, and the risks; the manual `step` input, its write-access authorization boundary and the two `bw` pins; stop-slop applies (FR-041)

## Dependencies

- T001 first, alone. Tests T002 to T008 in parallel after T001 (T008 ships in 0.8.0).
- Code after T001 and each file's tests: T010, T012 in parallel; T011 after T003 and T010; T013 after T004; T014 after T005, T010, T013; T015 after T006 and T011 to T014; T017 after T015.
- Manual run: T030 in parallel with the other tests (after T001); T031 after T030, T011, T012; T032 in parallel with T031; both before T017. T033 after T022 and T031; T034 in parallel with T022; T035 after T024 and T034.
- Release: T018 after the checkpoint, T019 after T018. Phase 5: T020 and T022 in parallel (T020 after T018, T022 after T008); T021 after T019; T023 after T015 and T022; T024 after T020 and T023; T025 after T021 and T024. T026 last.
- Dropped ID T016 is not built and blocks nothing.

## Parallel example

After T001: T002 to T008 at once. Then T010 and T012 together, then T011 and T013, then T014, then T015, then T017.

## Implementation strategy

0.7.0 (T001 to T019) carries US1, US3 and US4: a project runs on a schedule, once per slot, with only its marked steps. 0.8.0 (T020 to T025) adds US2, the vault, so a vault problem never blocks the schedule. Suggested MVP: T001 to T005, T010, T011, T013, T014, T015 (a scheduled run that claims and runs the marked steps). The Lucky Pot project adds its toml keys only after the matching tick bump, because 0.6.0 refuses them.

## Notes

- Spec Kit: this folder was re-specified, re-planned and re-tasked on 2026-11-29; `/speckit-analyze` ran on this revision before implementation.
- Anything not listed here goes back through spec, plan and tasks.
