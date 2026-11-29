# Implementation Plan: Scheduled tick runs and a vault login for pipeline steps

**Branch**: `011-ci-state-queue` | **Date**: 2026-11-29 (re-plan after the owner re-scope and three amendments) | **Spec**: [spec.md](spec.md)

**Input**: `specs/011-ci-state-queue/spec.md`. The earlier plan (queue, state, artifacts, store repo) is kept whole in `deferred/plan-full.md`; its decisions D21 to D26 were the base of the schedule parts here.

Skill note: `.specify/scripts/bash/setup-plan.sh` was not run, because it copies the template over `plan.md`; the template sections are filled below. `.specify/extensions.yml` does not exist, so no hooks ran. Constitution Principle VI also asks for `/speckit-analyze` after `tasks.md`; it ran on this revision.

## Summary

Two features ride the existing tick, as runner 0.7.0 and 0.8.0, on top of `main` at 77a269a (runner 0.6.0, features 012, 013 and 014 merged).

1. **Schedule.** A project's `.factory-ci.toml` gets `[schedule]` (`every`, `offset`, UTC, 15-minute floor) and one or more steps marked `schedule = true`. `plan` reads the project's pipeline at the tip of `main`, computes the due slot and looks up one release in the watched repo itself, tag `factory-ci-schedule/<project>/<slot-UTC>-<n>`. No claim for the slot (or a stale one) gives a scheduled row (`prev_sha == sha`). The run job creates that release with `FACTORY_CI_SCHEDULE_TOKEN`; GitHub answers 422 to a second create of one tag, which is the atomic claim. The job runs only the marked steps and what they need, sets the release body to `p` or `f`, posts one status to `factory-ci-schedule/<project>`, and keeps the 4 newest claims of the project.
2. **Vault.** A marked step declares `vault = [{ domain, field, env }]`. On a scheduled `main` row the runner reads five keys from the names file, unlocks the Bitwarden Password Manager with `bw`, lists the one dedicated collection, picks per domain the lowest-id login with an https URI on that domain or a subdomain, reads only the declared fields, logs out, deletes the `bw` data directory, and starts the steps with those values. `bw` is installed on the tick VM by one new workflow step (the runner image does not reach the tick VM).

Everything is Rust and toml except two workflow edits: one added `install bw` step in the tick (0.8.0) and one added input `step` in the manual workflow (0.7.0), plus the `bw` bundle in the Dockerfile (0.8.0).

3. **Manual run.** `ci --step NAME` (a new optional input of the manual workflow) runs one marked step and its needs on demand, under the same gates as a scheduled row, with no claim and no status (D9). Marked steps without `vault` run from 0.7.0; a real Honeygain test run needs the vault in the manual container and works from 0.8.0.

## Architecture decisions and rejected alternatives

### D1 Ledger: one GitHub release per claimed slot, in the watched repo

Owner decision 2026-11-29. Release tag `factory-ci-schedule/<project>/<slot>-<n>` (contracts/ledger.md, contracts/factory-ci-toml.md). Create = `POST /repos/<repo>/releases` with `target_commitish` the row's sha; an existing tag answers 422. The body `<o>.<epoch>.<runid>` (`r`, `p`, `f`) is changed by `PATCH` and read by name: `plan` computes the names of slot `due` (`-0`, then `-1` only after a stale `-0`) and makes one or two `GET releases/tags/<tag>` calls per project per tick. No listing, no pagination, no 300-asset cap, no seeding, no store repo, no new read scope, no `uploads.github.com`, no SHA-256 (the `<h16>` is gone, so `ring` is not added).

Rejected:
- Bare git tag (`POST git/refs`, 422 "Reference already exists", the coordinator's first example). Atomic, but a ref carries no time and cannot change, so the stale rule would have no clock and the outcome would need a second marker tag per claim. A release carries both in one object.
- Separate store repo with asset claims (the 2026-11-28 design, `deferred/plan-full.md` D21): a second repo, a second read scope, a seeded release, a listing with a 300-asset cap, an upload host. Dropped by the owner.
- Commit statuses as the ledger: 1000-status cap, no atomic create.
- A shared JSON file: read-modify-write races.
- Annotated tags with a tagger date: two calls to create, one more to read.

Cost accepted: claims show on the repo's Releases page as prereleases, and a workflow of the watched repo that triggers on `release` or tag push would fire (owner check, R29). A tag lookup that contains `/` is documented for plain names only (R28, canary C3).

Retention: after a claim ends the job lists `GET git/matching-refs/tags/factory-ci-schedule/<project>/`, keeps names that match the grammar for exactly that project, and deletes all but the 4 newest by name (release by id, then the tag), at most 5 per run, failures logged only. A count rule beats an age rule: no clock, the list never exceeds 8 entries, orphans of a failed delete go at the next sweep.

### D2 `schedule = true`: one key chooses the steps of a run

Coordinator requirement 2026-11-29. `Pipeline::for_push()` drops the marked steps; `Pipeline::for_schedule()` keeps the marked steps plus their transitive `depends_on` (the `only` walk of `pipeline.rs` already does this for one step). `load_pipeline` gets a run-kind argument so `ci`, `local` and push rows call `for_push`, a scheduled row calls `for_schedule`; every caller is updated (grep `load_pipeline`). Validation runs on the whole file first (`parse`), so refusals do not depend on the kind. Because `vault` is allowed only on marked steps and marked steps are removed before the secrets check, a push row never sees `vault` or `secrets` of a marked step: no refusal, no read. The secrets lift (FR-081) is `prepare(..., allow_secrets = scheduled)` plus prepare listing the marked steps' `secrets` names. Rejected: a `[schedule].steps = [...]` list (a second place to keep in sync with `[steps.*]`), and a separate pipeline file (two files to review).

### D3 Vault read: `bw` on the VM, by domain, one collection

- `bw` source: standalone `bw-oss-linux-<version>.zip` of `bitwarden/clients`, installed by a new `run`-job step of `factory-ci-tick.yml` after `install bws`, same shape: gated on `HAVE_BWS`, SHA-256 compared with a digest written in the step, `unzip -Z1` must list exactly `bw`, install to `$RUNNER_TEMP/bin`. Candidate pin from the 2026-11-28 research: release `cli-v2026.10.1`, asset `bw-oss-linux-2026.10.1.zip`, 45,802,496 bytes, sha256 `53384064abe7555039281bc2e6fe51846368ba60db9b7ba89de183409d7f6738` (glibc 2.28 symbols, runs on ubuntu-24.04). The engineer re-checks the digest against the release before merge. Rejected: `bw` in the runner image (the tick copies only the binary out of the image), the Node bundle (the VM's Node is not ours), `docker run` of a `bw` image (a new pinned variable passed through the same YAML, a container holding the credentials).
- Sequence in `vault.rs`, before the claim and before any container: set `BW_NOINTERACTION=true`, `BITWARDENCLI_APPDATA_DIR` to a fresh 0700 directory under the work folder; `bw login --apikey` with only `BW_CLIENTID`, `BW_CLIENTSECRET`; `bw unlock --passwordenv BW_PASSWORD --raw` (the session string stays in memory); `bw list items --organizationid <org> --collectionid <col>` with only `BW_SESSION` in the child environment; `bw logout`; remove the data directory and check it is gone. Each call 60 s and one retry, never after a rejected credential. All calls use a cleared child environment holding only what the call needs.
- Match (FR-043): parse the JSON list; keep login items (type 1); for each declared domain, take items with a URI that parses as `https` with no userinfo and a host equal to the domain or ending in `.<domain>`; sort by item id bytewise; take the first. Other items are dropped unread. The URI parser is a few lines and tested on the hostile table of contracts/factory-ci-toml.md. The count of candidates goes to Loki (`vault candidates <n>`), never a name.
- Values go into the redactor first (`log.add_secrets`), then into `ctx.secrets` under their `env` names, and each step's effective `secrets` list gains its vault env names, so the existing step-secret route (`engine.rs` `ctx.secrets`, per step) carries them. Note `engine.rs:360`: a step that holds secrets ships no output to Loki; the Lucky Pot `claim` step logs nowhere but its status.
- 0.7.0 ships the parser, the validation, the key names and the refusal: a scheduled row whose marked step declares a valid `vault` ends `vault unavailable` in prepare.

Rejected: matching by item name (superseded by the owner), `bw get item <name>` or `--search` (puts names in argv), the Bitwarden web API directly (reimplements decryption).

### D4 Which rows and who may do what

`WatchEntry::store_allowed(branch, private)` is true when the repo is private, the branch is `main` and `secret_branches` is exactly `["main"]` (kept name; it now gates the claim write, the vault and the secrets lift). `plan` sets `secrets_ok = store_allowed || 012 image rule` on every row and plans scheduled rows only for entries with a numeric `id` (without it the frozen script cannot resolve `<repo>/<NAME>`; one problem line `entry N`). Prepare mode lists names only when `branch == "main"` and the row is scheduled: `FACTORY_CI_SCHEDULE_TOKEN`; the five vault names when a marked step has `vault`; the `secrets` names of marked steps; plus 012's image names as today. The frozen script then needs `secrets_ok` (it refuses `secrets not allowed on this branch` otherwise), resolves each name, masks and exports it, and unsets the bws token. The final `job` takes the six runner variables once, removes them from its environment before any thread or child exists, and adds them (and `base64("x-access-token:" + token)`) to the redactor before any line or call.

### D5 Order inside the scheduled `job`

1. Flags, target, `require_pinned`, `log_config` (as today).
2. Intake of the runner-only variables; a missing token is the status reason `schedule token not configured`, a missing vault key `vault unavailable`.
3. Checkout; `parse`; `for_schedule()`; `prepare` with `allow_secrets = true`; dind check.
4. Vault read and wipe (0.8.0), when a marked step declares `vault`. A failure here is before the claim (FR-074): `error` status on the schedule context, the plan backs off `min(every, 3600 s)`, the slot stays due.
5. Claim: GET `-0`; absent: create `-0`; stale `r`: create `-1`; anything else: lost, silent exit (`schedule silent exit nothing due` or `claim lost`), exit 0, no status. 201 starts the run; a create 422 is looked up and compared (FR-003).
6. `run_pipeline` with the deadline `min(start + 10 min, job deadline)` over the selected steps.
7. Right after it returns: `PATCH` the body to `p` or `f` (3 tries, rate-limit pause).
8. Sweep (FR-079), cleanup, post the final status by FR-004.

A push row is untouched: steps 1, 3 (`for_push()`), then the usual run and post.

### D6 Status routing (FR-073)

`job::status` reads the latest own status of the push context for the sha. `pending` means a push row, so the `error` goes to the push context as today. Anything else is a scheduled row: the `error` goes to `factory-ci-schedule[/<project>]`. A failed read posts nothing and exits 1. (Same decision as the earlier D26; marker file rejected because refusals happen before the runner starts.)

### D7 Plan changes

`github.rs`: `Api::file(repo, sha, path)` (contents blob, 64 KiB), `Api::release(repo, tag)` returning `Option<Release { id, body }>` plus the `Date` header as epoch, `TreeEntry.sha`. `HttpApi` implements both with the plan token; `fake.rs` gains files, releases and a settable clock. `plan.rs` `read_repo`: for entries that pass the gate and have an `id`, each non-`docker/` project: blob (one read per distinct blob sha, 40 per tick, over that the repo is `unchecked`), `pipeline::parse`, `schedule`, then the lookups of D1, the backoff read from the status cache, and one row or a problem. A ledger fault (403, rate limit, 5xx, unparseable body) plans no scheduled row for the repo, one problem line, and the repo's push rows still plan. Scheduled rows: `prev_sha = sha`, `secrets_ok = true`, `retry = false`, no `pending`, no write-cap use, after push rows in `order`, dropped when a push row for the same (repo, branch, project) exists. The heartbeat gets counts only: `schedule due <n> rows`, `schedule ledger unreadable`, `schedule backoff <n>`, `schedule ignored <n>`.

### D8 Release plan

0.7.0 then 0.8.0, each tagged on a green `main`; the tick takes each by `gh variable set RUNNER_IMAGE_DIGEST`. The `bw` workflow step merges with 0.8.0 (it is inert before: nothing calls `bw`). The manual `ci` runs the same variable or `:latest`, so it gets each release too; it skips marked steps.


### D9 Manual run of one marked step

Owner requirement of 2026-11-29. The manual workflow `factory-monorepo-ci.yml` gets an optional input `step`; `ci` gets `--step NAME`. With a step, `ci` runs `Pipeline::only(NAME)` (the step and its needs) after the same checks a scheduled row passes: the entry matches, the repo is private, the ref is exactly `main`, `secret_branches` is exactly `["main"]` (`store_allowed`), and `NAME` is marked `schedule = true`. Anything else ends `[runner] step not allowed` before a `bw` call or container (new fixed line in `FAULTS`). No claim, no schedule status, no schedule token; one Loki line `manual run`. Step output is as dark as on a scheduled run because the engine already withholds the output of a step that holds secrets.

Authorization: `workflow_dispatch` is open only to users with write access to the infrastructure repo, runs only from `main` of that repo (the job's `if`) and in the Environment `factory-ci`. The runner adds the data gates; it cannot know who clicked. This boundary is stated in the README and the workflow comment.

Unmarked step: refused. Rejected alternative: run it without secrets. It would make `--step` mean two things, the plain `ci` run already covers unmarked steps, and the mark stays the one place that says a step may touch secrets.

Vault in the manual container: the manual `ci` runs the image in a container, so the tick VM's `bw` does not reach it. 0.8.0 adds `bw` to the image (Node bundle, owner's original wording) and `ci` reads the five vault keys in its one `bws` call as `<repo>/<NAME>` rows added to the allowed names for this run only. Rejected: mount the VM's glibc `bw` into the Alpine container (musl cannot run it), run the manual job on the VM like the tick (a rewrite of the manual workflow).

Release: flag, gate and input need no vault, so they ship in 0.7.0 and run marked steps without `vault`. A real Honeygain test run needs the vault, so it works from 0.8.0. `local --step` on a marked step with `vault` ends `vault unavailable`; `local` never reads the vault.
## Technical Context

**Language/Version**: Rust 2021, `rust:1.90` in the pipeline, musl static binary in the release.

**Primary Dependencies**: none new. `getrandom`, `serde`, `serde_json`, `toml`, `ureq` are enough: the claim client is `ureq` calls like `HttpApi`, the date parser is a few lines in `util.rs`.

**Storage**: GitHub releases and tags in the watched repo. Local files under `--work` (the `bw` data directory, removed before any step).

**Testing**: `cargo test --locked --lib` in the `rust-ci-runner` pipeline; tiny_http mock-server tests in their own process group in `rust-ci-runner/.factory-ci.toml` with matching `--skip` flags; a fake `bw` shell script for `vault_tests`; the unchanged selftest builds the image on the branch. Shell lint and the workflow lint run on the one workflow edit.

**Target Platform**: the tick copies the binary out of `ghcr.io/sudtanj/rust-ci-runner` and runs it on `ubuntu-24.04`; the manual `ci` runs the image in a container.

**Project Type**: CLI, one binary.

**Constraints**: dev VM 1 GB, no cargo, docker or builds (tests run in CI). The tick is serial; a scheduled run is capped at 10 minutes; the `run` job limit is 45 minutes. No agent runs `bws` or `bw` or reads a secret.

**Performance Goals**: a daily project polled about 290 times a day (one GET per tick); claim run adds about 4 calls plus a sweep of at most 5 deletes.

**Scale/Scope**: one scheduled project today (Lucky Pot), up to a few; 4 claims per project kept; 50 vault entries per pipeline.

## Constitution Check

| Principle | Result |
|---|---|
| I One home | Pass. The workflow step and the runner stay here. |
| II Secrets source | Pass. The new step holds no secret. The six values come from Bitwarden inside the run job by the frozen names route, never from GitHub secrets. `FACTORY_CI_SCHEDULE_TOKEN` is a Bitwarden value like the others. |
| III Public logs | Pass by design. One new fault line (`vault unavailable`) and fixed status texts; no repo, project, tag, domain or field name in any public line; the 013 hostile-list test and the new canary tests cover each new line. |
| IV Simplicity | Pass with justified additions: no new crate, no store repo, no queue, no seal, no signal handler. Complexity: `ledger.rs`, `vault.rs`, `schedule.rs` and one YAML step, each tied to a requirement. |
| V Tested | Pass. Every FR maps to a test below; tests come first. |
| VI Spec-driven | Pass. Specify, plan, tasks and analyze ran on this revision. |

Re-check after design: unchanged. The one YAML edit follows the owner's 2026-11-29 rule (smallest change); the constitution has no workflow-edit ban.

## Project Structure

```text
specs/011-ci-state-queue/
├── spec.md  plan.md  research.md  data-model.md  quickstart.md  tasks.md
├── contracts/ factory-ci-toml.md  ledger.md  config-files.md  loki-lines.md
├── checklists/requirements.md
└── deferred/  (the 2026-11-28 design: plan, tasks, research, contracts, quickstart)
rust-ci-runner/src/ schedule.rs ledger.rs vault.rs (+ *_tests.rs), changes below
.github/workflows/factory-ci-tick.yml   (one added step)
```

## Files

### Added (`rust-ci-runner/src`)

| File | Content |
|---|---|
| `schedule.rs` | `parse(every, offset)`, `due(now)`, `stamp(slot)` (`YYYYMMDDTHHMMSSZ`), pure, no clock inside |
| `ledger.rs` | tag grammar and `tag(project, slot, n)`, body label parse and format, `stale`, `decide`, `trait Claims` (create, get, patch body, delete release, matching tags, delete tag), `HttpClaims` (ureq, schedule token, `api.github.com` only, redirects off, 30 s, one retry, pause, mutations 1 s apart), `claim`, `finish`, `sweep` |
| `vault.rs` | the `bw` sequence of D3, the URI matcher, the value map, the wipe; the only file besides `redact.rs` exempt from `tests/no_vendor.rs` for the word `bw` |
| `schedule_tests.rs`, `ledger_tests.rs`, `ledger_http_tests.rs`, `pipeline_schedule_tests.rs`, `plan_schedule_tests.rs`, `job_schedule_tests.rs`, `vault_tests.rs` | see Test plan |

### Changed

| File | Change |
|---|---|
| `lib.rs` | declare the new modules |
| `pipeline.rs` | `Schedule`, `Step.schedule`, `Step.vault`, validation (FR-001, FR-042, FR-080), `for_push`, `for_schedule`, `vault_pairs`, `scheduled_secret_names` |
| `store.rs`, `watch.rs` | the six names as constants; `store_allowed`; tests that a watch `secrets` list and a pipeline refuse each name |
| `log.rs` | `FAULTS` gains `vault unavailable`; closed-grammar test |
| `github.rs`, `fake.rs` | `Api::file`, `Api::release`, `TreeEntry.sha`, fake files, releases, clock |
| `plan.rs`, `projects.rs` | D7; `schedule_context(project)` next to `context` |
| `job.rs` | `load_pipeline` run kind; prepare names; intake; scheduled flow; `status` routing; deadline cap; vault wiring (0.8.0) |
| `ci.rs` | `for_push()` (skip marked steps without `--step`); `--step NAME` gate and run set; the vault read in 0.8.0 (T031, T033) |
| `engine.rs` | only if vault names need a hook beyond `ctx.secrets`; otherwise unchanged |
| `rust-ci-runner/.factory-ci.toml` | process groups for `ledger_http_tests::` and `job_schedule_tests::` with `--skip` flags |
| `rust-ci-runner/Cargo.toml`, `Cargo.lock` | version 0.7.0, later 0.8.0 (root package entry only) |
| `.github/workflows/factory-ci-tick.yml` | one `install bw` step in `run` (0.8.0) |
| `.github/workflows/factory-monorepo-ci.yml` | optional input `step`, concurrency group, `--step` argument, comment (0.7.0, T032) |
| `rust-ci-runner/Dockerfile` | `nodejs` and the pinned `bw` bundle with a wrapper (0.8.0, T034) |
| `README.md`, `rust-ci-runner/README.md`, GitHub description | last task |

### Not changed

`.github/scripts/*`, the other workflows, `rust-ci-runner/scripts`, the watch file (it is a Bitwarden value). `rust-ci-runner/Dockerfile` and `factory-monorepo-ci.yml` change only as listed above (image 0.8.0, workflow input 0.7.0).

## Data and API contracts

[contracts/factory-ci-toml.md](contracts/factory-ci-toml.md) (final syntax, selection table, vault match), [contracts/ledger.md](contracts/ledger.md) (tag, body, calls, retention), [contracts/config-files.md](contracts/config-files.md) (command lines, workflow step, keys), [contracts/loki-lines.md](contracts/loki-lines.md), [data-model.md](data-model.md).

## Owner actions (not engineer tasks)

1. In the Bitwarden value `FACTORY_CI_REPOS`: give the `sudtanj/factory-monorepo` entry a numeric `id` and `secret_branches = ["main"]` (after the 0.7.0 bump).
2. Create the schedule token: fine-grained, resource owner `sudtanj`, repository access `sudtanj/factory-monorepo` only, permission Contents read and write and nothing else (Metadata read is implicit), 90-day expiry. Store it as `sudtanj/factory-monorepo/FACTORY_CI_SCHEDULE_TOKEN` in the plain lane's Bitwarden project. Least privilege caveat: contents write can also push unprotected branches.
3. Add a ruleset on `main` of `factory-monorepo` that blocks direct pushes, force pushes and deletion for the token's user, so a leaked token cannot change code on `main`.
4. Check `factory-monorepo` workflows for triggers on `release` and tag pushes; claims would fire them.
5. Confirm the five vault keys exist as `<repo>/<NAME>` (done by the owner), that the account is on the US cloud, and that the Lucky Pot item has an https URI on `honeygain.com` or a subdomain; keep one login item per domain in the collection.
6. Check that the Environment `factory-ci` allows `main` (scheduled rows run in it).
7. No store repo, no state token, no ledger seeding (all dropped).
8. Run the canaries of quickstart.md (agent or owner; no value is printed).

## Devops infrastructure assessment

Not supplied by the lead in this brief; recorded here as my own assessment.

- One workflow step is added to the `run` job (0.8.0). It runs on every `run` item that has `BWS_ACCESS_TOKEN`: about 46 MB download, 143 MB unpacked, a few seconds. Mitigation if it hurts: a plan output that gates the step (needs a script edit, so not now).
- The manual workflow gains one input; the step value travels in an env var and is passed only when non-empty. The image grows by about 70 to 90 MB in 0.8.0 (`nodejs` plus the bundle); the selftest builds it and records the size. `RUN bw --version` guards amd64.
- The pin lives in the workflow step, not in a script, so the shell tests do not change. `factory-ci-lint-workflow.sh` is line based; the step must keep the layout of `install bws` (the engineer runs the lint and the shell tests; they are cheap shell, not cargo).
- Rate and budget: a daily project costs about 290 GETs a day on `FACTORY_CI_TOKEN` (one per tick), far under 5,000 an hour. Claims cost about 4 calls a day.
- Releases and tags accumulate at most 4 per project.
- Rollback is one `gh variable set RUNNER_IMAGE_DIGEST` plus reverting the one workflow step.
- Capacity: a scheduled pipeline is capped at 10 minutes and delays the push CI of later repos on that tick by up to about 15 minutes (R22).

## Security assessment

Not supplied by the lead in this brief; recorded here as my own assessment.

- New secret reach: `FACTORY_CI_SCHEDULE_TOKEN` (contents write on one code repo) and the three vault credentials, all arriving through the frozen names route into the run job's environment, taken once by the runner and removed, masked with base64 forms, never in argv, a file or a step environment. Engine children inherit seven fixed variables only.
- The token's power: create and delete releases and tags, push unprotected branches. Required change folded in: owner actions 2 and 3 (single repo, contents only, `main` ruleset). A tag or release name never holds a secret (grammar plus canary tests).
- Vault: `bw` runs with a cleared environment per call; the data directory is 0700 and removed before any step; the session key lives in memory only; only the declared values leave `vault.rs`, and only to the steps that declared them. The list call does bring every item of the collection (including other passwords) into runner memory; they are parsed for id, type and URIs and dropped. Item and domain names never reach a log, status or argv.
- Domain match: https only, no userinfo, host equal or a dot-bounded suffix, so `evilhoneygain.com` and `honeygain.com.evil.test` fail. A subdomain item with a lower id wins over the apex item (R13).
- Abuse by a branch author: only code on `main` of an entry with the literal `secret_branches` can mark steps that read the vault; a marked step cannot run on a push row; `vault` on an unmarked step is refused.
- Manual dispatch: `workflow_dispatch` is the authorization boundary (write access to the infrastructure repo, `main`, Environment `factory-ci`); the runner gates are data checks only. A marked step reached by hand reads the vault like a scheduled run; the step is reviewed code on `main`, the run leaves a `manual run` Loki line, no claim, no status.
- Forged claim bodies need write access to the repo; the stale rule bounds the harm to two extra runs of one slot.

## Engineer briefs (ordered)

Common constraints for every brief: no cargo, docker or builds on the agent VM (CI proves it); never write, print or set a secret value; no agent runs `bws` or `bw`; `git add` with explicit paths; new tests first and failing before the code; tests use membership asserts, never counts, for `FAULTS`; every new public line, status text or problem line passes the 013 hostile-list test and names entries as `entry N`; `redact.rs`, `watch.rs`, `log.rs` and every new file except `vault.rs` must not name the vendor (`tests/no_vendor.rs`); work on a branch from current `main`, never on this documentation branch.

Parallelism: T001 first and alone. Then T002 to T008 in parallel (one file each). Then T010 to T013 in parallel; T014 after T013 and T010; T015 after T011 to T014; T016 after T015; T017 closes 0.7.0. The 0.8.0 phase T020 to T025 starts after T018 (tag) and runs T020 and T022 in parallel.

- **T001 Skeleton.** Goal: modules compile with empty bodies so tests can be written. Files: `lib.rs`, empty `schedule.rs`, `ledger.rs` (declare `trait Claims` and its types), empty test files including `ci_manual_tests.rs`. Accept: `cargo test --no-run` compiles in CI; no behaviour. Constraint: no dependency change.
- **T002 Schedule tests (FR-001).** File `schedule_tests.rs`: regex table (`15m`, `31d`, `14m`, `32d`, `0m`, `1d`, unit and spacing errors), `offset` rules, `due` at slot boundaries, `1d/15m` is 00:15 UTC, `7d` Thursday, `stamp` format.
- **T003 Pipeline tests (FR-001, FR-042, FR-080, FR-081).** File `pipeline_schedule_tests.rs`: every refusal of the contract, the selection table (push, scheduled, `ci`, `local`), vault entry validation (domain shapes, env names across `env`/`secrets`/vault, 20 and 50 limits, same env same pair across steps allowed), `docker = true` combinations.
- **T004 Ledger tests (FR-003, FR-063, FR-064, FR-079).** Files `ledger_tests.rs` (over `FakeReleases` with a fake clock) and `ledger_http_tests.rs` (tiny_http): tag grammar and canary search (no secret, domain, field in any tag, name, body or request path), body parse and stale boundaries (3599/3600, 120/121), `decide` table, two racing creates (one 201, one 422), create timeout then lookup, other 4xx, `PATCH` retries and pause, sweep keeps 4 and never the current slot, list and delete failures never change the outcome, host fixed and redirects off.
- **T005 Plan tests (FR-002, FR-065, FR-068).** Files `plan_schedule_tests.rs`, `plan_hardening_tests.rs` (keep 012's `!r.secrets_ok` fixture free of schedule rows): ten-tick walk, never-ran schedule, unchanged sha, `prev == sha` marker, no `pending`, push wins, entry without `id`, ledger fault keeps push rows, blob cap and shared blob sha, backoff, stale `-0` then `-1`, stale `-1` posts one `error`, `secrets_ok` table, a 404 for the tag is "no claim".
- **T006 Job tests (FR-004, FR-034, FR-035, FR-061, FR-066, FR-067, FR-070, FR-072, FR-073, FR-074).** File `job_schedule_tests.rs` plus `job_tests.rs`: prepare names table (scheduled/push, `main`/other, vault, secrets), intake removes the variables, canaries for all six keys over every sink, status routing (cancel, refuse, prepare failure leave the push context unchanged), scheduled flow (nothing due, lost claim silent, claim then run then label), 10-minute cap, pre-claim failures post `error` on the schedule context, `ci` and `local` skip marked steps with no vault or secret read, `vault unavailable` in 0.7.0 for a valid list.
- **T007 Keys, watch, log tests (FR-034, FR-037).** Tests in `store_tests.rs`, `watch_tests.rs`, `secret_names_tests.rs`, `log.rs`: each of the six names refused in a watch `secrets` list and in a pipeline `secrets` list and vault `env`; `FAULTS` contains `vault unavailable`; closed grammar.
- **T008 Vault tests (0.8.0; FR-042 to FR-047, FR-056, SC-007).** File `vault_tests.rs` with a fake `bw` script that records argv and environment to a temp file: the exact call sequence, cleared environments, org and collection arguments, match table (https, http, subdomain, suffix trap, userinfo, port, none, two matches pick the lowest id), missing or empty field, short line, NUL, logout or removal failure, `bw` absent, data directory gone before the first step, step environment holds only declared names, no item name, username or value in any log. Starts after T001 but ships in 0.8.0.
- **T010 `schedule.rs` (FR-001).** Implement `parse`, `due`, `stamp`; after T002.
- **T011 `pipeline.rs` (FR-001, FR-042, FR-080, FR-081).** Fields, validation, `for_push`, `for_schedule`, `vault_pairs`, `scheduled_secret_names`; update every `load_pipeline` caller for the run kind; after T003, T010.
- **T012 Keys and log (FR-034, FR-037).** Constants, `store_allowed`, `FAULTS`; after T007.
- **T013 `ledger.rs` (FR-003, FR-063, FR-064, FR-078, FR-079).** Tag, body, stale, decide, `HttpClaims`, `claim`, `finish`, `sweep`; `FakeReleases` in `fake.rs`; after T004. Constraint: the token only ever goes into the `Authorization` header of `api.github.com` calls.
- **T014 Plan and API (FR-002, FR-065, FR-068).** `Api::file`, `Api::release`, `TreeEntry.sha`, `Date` parse in `util.rs`, plan logic of D7, `secrets_ok`; after T005, T010, T013.
- **T015 Job (FR-003, FR-004, FR-066 to FR-074).** Prepare names, intake, scheduled flow of D5 (without the vault until T023), status routing, deadline, `ci` and `local` skip marked steps; after T006, T011 to T014.
- **T016 `ci` and docs of behaviour:** folded into T015 (no separate step).
- **T017 Version 0.7.0 and groups (FR-038).** `Cargo.toml`, `Cargo.lock` root entry, process groups in `rust-ci-runner/.factory-ci.toml`; run `git diff --stat origin/main -- .github` (lists only `factory-monorepo-ci.yml`, from T032) and the pre-merge checks; after T015, T031, T032.
- **T018 Release 0.7.0 (FR-038).** Tag `rust-ci-runner-v0.7.0` on the passing `main` commit, wait for the release workflow, record the digest, `docker pull` check (owner or approved agent).
- **T019 Tick variable (FR-038).** Record `gh variable get RUNNER_IMAGE_DIGEST`, set the new digest, watch two ticks (`fail_tick=0`, same statuses, no scheduled row, no new public line), roll back on any failure; owner-run or approved in writing.
- **T020 Workflow step (FR-075).** Add `install bw` to the `run` job of `factory-ci-tick.yml` after `install bws`; re-verify the pin against the release; run `factory-ci-lint-workflow.sh` and the shell tests; `git diff --stat origin/main -- .github` lists that one file; parallel with T022.
- **T021 Owner actions and canaries C1 to C5 (quickstart).** Owner; after T019.
- **T022 `vault.rs` (FR-042 to FR-047, FR-056).** Implement D3; allow `bw` in `tests/no_vendor.rs`; after T008.
- **T023 Wire the vault (FR-044, FR-045, FR-066).** Replace the 0.7.0 refusal in `job.rs`, add the five names to prepare for marked vault steps, order of D5 step 4, version 0.8.0; after T015, T022.
- **T024 Release 0.8.0 and tick variable again;** after T020, T023.
- **T025 First real Lucky Pot run (quickstart section 5);** owner or approved agent; after T021, T024.
- **T026 Docs (last).** `README.md`, `rust-ci-runner/README.md`, repo description (`gh repo edit`) as listed in FR-041; stop-slop applies.

Manual step run (owner requirement of 2026-11-29; D9). IDs T030 to T035 keep the numbering of T001 to T026 stable.

- **T030 Manual-run tests (FR-082, FR-083, SC-012).** File `ci_manual_tests.rs` (module declared in T001), in the ordinary no-server group: `--step` parse (valid name, empty, over 64 characters, bad characters), the gate table (private repo and ref `main` and literal `secret_branches` and marked step runs; ref `feature-x`, a pull-request-style ref and a fork-style ref are refused; unmarked name refused; unknown name refused; non-private repo refused; `secret_branches = ["main", "dev"]` refused), the run set (only the step and its needs), no `FACTORY_CI_SCHEDULE_TOKEN` read, no ledger or status call (fake `Api` and `Claims` record zero calls), one Loki line `manual run` with no repo, project or step name, a marked step with `vault` ends `vault unavailable` in 0.7.0, `ci` without `--step` skips marked steps, `local --step` on a marked vault step ends `vault unavailable`, output dark for a step that holds secrets. Parallel with T002 to T008.
- **T031 `ci --step` (FR-082, FR-083).** In `rust-ci-runner/src/ci.rs`: `Args.step`, `parse_args`, the gate (reuse `WatchEntry::store_allowed(branch, private)` and read `private` from the repo lookup `check_id` already makes), select with `Pipeline::only(step)` after checking the step is marked, refuse everything else with the new fixed line `step not allowed` (add it to `FAULTS` in `log.rs` with its test), print the Loki line `manual run`, no claim, no status, no schedule token. Keep `ci` without `--step` on the T015 path. After T030, T011, T012.
- **T032 Workflow input (FR-039, FR-083).** In `.github/workflows/factory-monorepo-ci.yml` add input `step` (string, default empty, description says marked steps only), add it to the concurrency group, pass it through an `env:` entry `STEP`, and append `${STEP:+--step "$STEP"}` to the `ci` argument list; extend the first comment with the authorization boundary sentence. Run `.github/scripts/factory-ci-lint-workflow.sh` and the shell tests; `git diff --stat origin/main -- .github` lists only this file. Parallel with T031. Constraint: the input never appears inline in `run:` text.
- **T033 Manual vault read (0.8.0; FR-082, FR-083, FR-044 to FR-047).** In `ci.rs` add the five `<repo>/FACTORY_CI_VAULT_*` names to the allowed names of the one `bws` call when `--step` names a marked step with `vault`, take them with `Held::take`, redact first, call `vault.rs` (T022), wipe, then run; tests extend `ci_manual_tests.rs` and `vault_tests.rs`. After T022, T031.
- **T034 `bw` in the image (0.8.0; FR-084).** In `rust-ci-runner/Dockerfile` add `nodejs` and the pinned npm-build bundle of `bitwarden/clients` (candidate from the 2026-11-28 research: release `cli-v2026.10.1`, `bitwarden-cli-2026.10.1-npm-build.zip`, sha256 `43401c3e27cb009a28035dc8f9bea43ae78880e0549490762542f55af0e6b2e3`, re-verify) with `ADD --checksum`, a two-line wrapper `/usr/local/bin/bw`, and `RUN bw --version` on amd64; record image size and pull time in the pull request. Parallel with T022. Constraint: the final image keeps `USER 65532:65532` and the binary at `/rust-ci-runner` (the tick's `docker cp`).
- **T035 Supervised manual run (quickstart section 5b).** Owner or approved agent: on 0.7.0 dispatch a marked step without `vault` on a scratch project (refusal cases first); on 0.8.0 dispatch the Lucky Pot `claim` step once under supervision, never printing a value. After T024, T034.

## Test plan (qa)

| Level | What | Where |
|---|---|---|
| Unit | schedule parse and `due` table; tag grammar; body stale boundaries; `decide`; pipeline validation and selection; domain matcher; redaction of each key and its base64 forms | `schedule_tests`, `ledger_tests`, `pipeline_schedule_tests`, `vault_tests` |
| Mock server | claim create, 422, lookup, patch, sweep over tiny_http; fixed host and no redirects | `ledger_http_tests` (own process group) |
| Integration | scheduled `job` against fakes, ten-tick plan walk, status routing, hostile-list test with the new lines | `job_schedule_tests` (own group), `plan_schedule_tests`, 013's `plan_hostile_tests` |
| Lint and shell | workflow lint and shell tests with the new step | `.github/scripts/factory-ci-lint-workflow.sh`, `test-factory-ci-*.sh` |
| Canary (quickstart) | real repo: tag lookup with `/`, 422 on duplicate, patch body, `matching-refs`, `bw` version and a read with no value printed | owner or approved agent |
| Unit and fixture | `ci --step` gate table, run set, no ledger or status call, `manual run` line, dark output, `local` refusal | `ci_manual_tests` |

## Failure-mode table

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| plan ledger read | 403, rate limit, 5xx, odd body | `ApiError` | no scheduled row for the repo, one problem line, push rows still planned | `plan_schedule_tests` ledger fault |
| plan tag lookup | 404 for an existing claim (routing bug) | `schedule silent exit` count | row each tick, job ends silently on 422, no double run | `ledger_http_tests` 422 path, canary C3 |
| plan pipeline read | file refused or `[schedule]` bad | `pipeline::parse` | problem line, one `error` status, no row | `plan_schedule_tests` |
| job intake | token or vault key missing or malformed | `take` check | status `schedule token not configured` or `vault unavailable`, `error` on schedule context, backoff | `job_schedule_tests` |
| vault read | `bw` absent, login or unlock rejected, no match, empty field, logout or wipe fails | exit codes and match | `vault unavailable`, no container, wipe still attempted, pre-claim backoff | `vault_tests` |
| claim create | 422, timeout, 5xx, other 4xx | status code | 422: look up and compare, lost is silent; timeout: look up once then retry; other 4xx: `schedule claim failed`, slot stays due | `ledger_tests`, `ledger_http_tests` |
| pipeline run | step fails, 10-minute cap | outcome | body `f`, status `failure` (flip rule) | `job_schedule_tests` |
| body PATCH | fails 3 times | status code | `claim finish failed`, stale rule repeats the slot once after 1 h | `ledger_tests` |
| sweep | list or delete fails | status code | `claim sweep failed`, outcome unchanged | `ledger_tests` |
| status post | 422 cap or fallback path | status code, push context read | 422 ignored; `error` routed by D6 | `job_schedule_tests` |
| cancel or timeout of the job | no handler | claim stays `r` | stale after 3600 s, one retry (spec FR-064) | `ledger_tests` stale |
| workflow step | digest mismatch, download fails, archive lists more than `bw` | `exit 1` in the step | the `run` item fails before the job; push rows of that tick fail with it | lint and a mutation of the digest |
| manual `ci --step` | ref not `main`, repo not private, no literal `secret_branches`, name unknown or unmarked, vault in 0.7.0 | gate checks in `ci.rs` | `[runner] step not allowed` or `vault unavailable` before any `bw` call or container, no claim, no status | `ci_manual_tests` |

## Pre-mortem (assume it shipped and broke)

1. **The Lucky Pot step ran on every push to `main`.** Cause: marked step not skipped on push rows. Prevented by `for_push()` in every `load_pipeline` caller and the selection table test, including `ci` and `local`.
2. **The slot ran twice a day.** Cause: tag lookup misses the claim (slash routing) or `plan` and `job` compute `due` from different clocks. Prevented by the 422 as the only authority, `due` from the `Date` header in both, the 2 s skew test, canary C3 before the first toml change.
3. **The vault picked the wrong item.** Cause: two items for one domain or a subdomain with a lower id. Prevented by the fixed id order, the candidate count in Loki, the README rule of one item per domain.
4. **A secret reached a log, tag or status.** Cause: a new `format!` quoting a domain, item or key. Prevented by the 013 hostile-list test extended with all six canaries and domain, field and item canaries, and by tag grammar tests.
5. **The tick stopped planning other repos.** Cause: a ledger fault or a slow `bw` install made the plan or run job fail. Prevented by the ledger fault rule (push rows still plan), the 30 s read limit, the `HAVE_BWS` gate on the install, the two-tick watch and one-command rollback.
6. **A manual dispatch ran a secret step off the gate.** Cause: a ref other than `main`, an unmarked step name or a non-private repo accepted by `ci --step`. Prevented by the gate table of T030 (every refusal returns `step not allowed` before a `bw` call), the write-access boundary of `workflow_dispatch` stated in README and workflow, and the `main` guard of the job.

## Invariants (qa turns into property tests)

- I1 For any `now`, `every`, `offset` in range, `due(now) <= now`, `now - due < every`, and `due = offset (mod every)`.
- I2 `tag(project, slot, n)` always matches the grammar or returns an error; no input containing a secret-shaped canary appears in the output.
- I3 For any set of bodies, at most one of two concurrent `claim` calls for one `(project, slot, n)` returns "claimed".
- I4 `stale` is monotonic in `Date`: once stale, stale for every later `Date`.
- I5 `for_push` and `for_schedule` never both contain a marked step, and `for_schedule` is closed under `depends_on`.
- I6 A push row never has `prev_sha == sha`; a scheduled row always does.
- I7 After `sweep`, the project has at most 4 claim tags, and the claim just finished is among them.
- I8 For any URI string, `matches(domain, uri)` is true only if the scheme is `https`, there is no userinfo and the host equals the domain or ends with `.` plus the domain.
- I9 For any vault item list, the chosen item is the minimum id among matches, and the result is the same for any input order.
- I10 No output sink holds any of the six key values or their base64 forms.

## Edge-case checklist answers (feiyi-edge-cases)

- Inputs: empty, huge, unicode, wrong type. `every`/`offset` regex-bound; a 64 KiB blob limit and 40 reads per tick; vault entries limited 20/50; domain grammar ASCII only (IDN punycode must be given as `xn--`); item JSON parsed with `serde_json` and non-login items ignored; a body that is not the label grammar is stale.
- State: first run (no claim: due), repeat (claim exists: skip), partial write (create timed out: lookup decides), stale data (3600 s rule), deleted branch (claims stay, at most 4).
- Timing: slot boundary and 2 s skew; the server `Date` not the runner clock; ticks serial; the 10-minute cap and 45-minute job limit; rate-limit pause at most 120 s.
- Concurrency: two jobs for one slot (422); tick rerun and manual dispatch (422); plan racing push (push wins).
- Resources: calls per tick bounded (2 lookups per project, 40 blobs); 4 claims per project; `bw` 143 MB on the VM; a scheduled step output is not shipped when it holds secrets.
- Permissions: token scoped to one repo, contents write; `FACTORY_CI_TOKEN` stays read-only; only `main` of the literal-gated entry; manual `ci` skips marked steps.
- Failure: every external call has a limit, one retry and a defined status; vault wipe always runs; sweep never fails a run.
- Security: see the assessment; names carry no secret; domain match hardened.
- UI states: none; the surface is fixed status texts and the closed stderr grammar.

## Rollout and rollback

1. Merge the code (T001 to T017) with the CI green; tag 0.7.0; verify the digest.
2. T019: record the old digest, set the new one, watch two ticks. Rollback: `gh variable set RUNNER_IMAGE_DIGEST --body <old>`.
3. Owner actions 1 to 6; canaries C1 to C5.
4. Add `[schedule]`, the marked step and (after 0.8.0) `vault` to the Lucky Pot project; first scheduled run.
5. 0.8.0: merge T020 (tick workflow step), T022 to T023, T033 and T034 (manual vault read and the image `bw`), tag, bump the variable again, watch two ticks, canary C6 (`bw` call on the VM) and the supervised manual run T035, then add `vault` to the project toml.
Rollback in reverse: remove the toml keys; set the old digest; revert the workflow step and the Rust commits. Claims stay as releases and tags in the watched repo; delete them by hand (`gh release delete` with `--cleanup-tag`) if wanted.

## Open risks

- R27 and R28: the `bw` flags and the slash-tag lookup are unproven by an agent; canaries C3 and C6 decide. Fallback for R28 is in the quickstart.
- The `bw` pin is from the 2026-11-28 research, not re-verified today; T020 re-verifies.
- R1 residual: the token can push unprotected branches and tags.
- R13: first-match by id can pick a subdomain item.
- R25: `bw` installs on every `run` item.
- Cancel and timeout are not handled in code; a cancel can repeat a slot once after an hour.
- Manual dispatch is the authorization boundary of `ci --step`: write access to the infrastructure repo, `main` only, Environment `factory-ci` (R30). Anyone with that access can trigger a vault read on demand.
- `bw` is installed twice: the VM step for the tick and the Node bundle in the image for the manual run (R31); two pins to refresh.
- A push to the Lucky Pot project runs its unmarked steps; only the claim is scheduled-only.
- 012's `docker/` rows and 014's export workflow are not touched; a clash would show in the plan tests.

## Complexity Tracking

| Addition | Why | Simpler option rejected |
|---|---|---|
| `ledger.rs` with an HTTP client | the claim needs an atomic create with the write token; `Api` is read-only plus statuses | reuse `HttpApi` with the clone token: it must stay read-only |
| `vault.rs` | the owner asked for the vault read | none: `bws` cannot read Password Manager items |
| one workflow step | `bw` must exist on the tick VM | `bw` in the image never reaches the VM |
| no new crate | `ureq`, `serde_json` and std cover everything | `ring` for a hash (no longer needed), `libc` for signals (handler dropped) |
