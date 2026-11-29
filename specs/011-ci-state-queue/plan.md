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
4. **Guards.** A merge gate (`main` protected, or the owner's `accept_unprotected_main`), a closed `results` vocabulary for dark steps, pre-pull before the claim, a quiet token-expiry line and alert rules close the devops and security findings (D10 to D12, FR-085 to FR-089).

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
2. Intake of the runner-only variables; a missing token is the status reason `schedule token not configured` (Loki `schedule pre-claim error token`), a missing vault key `vault unavailable` (reason `key`).
3. Checkout; `parse`; the merge gate (D10); `for_schedule()`; `prepare` with `allow_secrets = true`; dind check.
4. Read-only claim lookup (`-0`, then `-1` after a stale `-0`): a taken slot ends silently before any master-password login (`schedule silent exit claim lost`, exit 0, no status).
5. Pull the step images (FR-088); read the vault and wipe (0.8.0) when a marked step declares `vault`; check `results` against the values (FR-087). A failure here is before the claim (FR-074): `error` status on the schedule context plus `schedule pre-claim error <word>`, the plan backs off `min(every, 3600 s)`, the slot stays due.
6. Create the claim; 422 means lost (silent); 201 starts the run; other 4xx is `schedule claim failed`. The response header gives the token expiry warning (FR-089).
7. `run_pipeline` with the deadline `min(start + 10 min, job deadline)` over the selected steps; the `results` filter ships only declared lines.
8. Right after it returns: `PATCH` the body to `p` or `f` (3 tries, rate-limit pause).
9. Sweep (FR-079), cleanup, post the final status by FR-004 (a declared result string is the description of a pass).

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


### D10 Merge gate (lead decision 3, security B1)

`protection.rs` holds `main_protected(api, repo) -> Result<bool, Fault>`: the rules endpoint first (`pull_request` with `required_approving_review_count >= 1` and `require_code_owner_review`, `non_fast_forward`, `deletion`, and an empty `bypass_actors` on each named ruleset), the branch-protection endpoint second (`require_code_owner_review`, at least 1 approval, no force push, no deletion, `enforce_admins`), both with the plan token. Any error or 403 is `false`. The answer is cached per repo per tick (at most 3 calls). `plan` plans a scheduled row only when it is `true` or the entry has `accept_unprotected_main = true` (the warning is counted in the heartbeat); `ci --step` does the same and ends `[runner] main not protected` otherwise. `WatchEntry.accept_unprotected_main` is a new `Option<bool>` that must be `true` when present (a wrong type or value is a watch-file error). The key reaches 0.6.0 as an unknown key, so the owner sets it after the 0.7.0 bump and removes it before a rollback to 0.6.0. Rejected: an explicit `kind = "schedule"` row field (threat model M5): the job only sees what the frozen script passes as flags and a new flag needs a script edit; the check stays `prev_sha == sha`, `main` and the gate, with a plan test that no push row has equal shas. Rejected: a job-side re-check (the plan token is the only reader of the rules, and the plan-to-job gap is minutes).

### D11 Results vocabulary (lead decision 5, devops 006 B1, security M6)

`Step.results` is validated in `pipeline.rs`. The engine already withholds the output of a step that holds secrets (`engine.rs:360`); a small line filter in the step's stdout path matches each completed line byte for byte against the declared strings and hands only a match to the log as `result <string>`, and `job` keeps the last match as the status description. The overlap check against the redactor values runs after the vault read: a declared string containing a value, or contained in one (including base64 forms and lines), ends the row `pipeline file refused` before the claim. The security model's file channel (`.factory-ci-result`) was rejected in favour of the lead's stdout rule: no file to read from a mounted workspace.

### D12 Vault error handling (lead decision 6, threat model M1, m2, m6)

`vault.rs` never formats an error from `bw`, `serde` or UTF-8: each failure is one variant of a closed enum whose `Display` is the reason word. `bw` stderr is routed to null, output is parsed into `serde_json::Value` and indexed, the child environment is cleared and holds `HOME` and `TMPDIR` inside the data directory, `bw` is called by absolute path after a `--version` check, `--nointeraction --quiet` are always passed. The data directory is created 0700 outside the checkout, fails if it exists, and a drop guard removes it on every exit path (check `Cargo.toml` has no `panic = "abort"`). After the read the values are masked in the Actions log with `::add-mask::` lines (value, base64, each line of 4 or more characters, `%`, CR and LF escaped). Item choice keeps the owner's "first found": lowest id bytewise, warning `vault domain matched <n> items` above 1.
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
| `protection.rs` | `main_protected` (D10), three endpoint reads, no dependency |
| `vault.rs` | the `bw` sequence of D3, the URI matcher, the value map, the wipe; the only file besides `redact.rs` exempt from `tests/no_vendor.rs` for the word `bw` |
| `schedule_tests.rs`, `ledger_tests.rs`, `ledger_http_tests.rs`, `pipeline_schedule_tests.rs`, `plan_schedule_tests.rs`, `job_schedule_tests.rs`, `vault_tests.rs` | see Test plan |

### Changed

| File | Change |
|---|---|
| `lib.rs` | declare the new modules |
| `pipeline.rs` | `Schedule`, `Step.schedule`, `Step.vault`, validation (FR-001, FR-042, FR-080), `for_push`, `for_schedule`, `vault_pairs`, `scheduled_secret_names` |
| `store.rs`, `watch.rs` | the six names as constants; `store_allowed`; `WatchEntry.accept_unprotected_main`; tests that a watch `secrets` list and a pipeline refuse each name |
| `log.rs` | `FAULTS` gains `vault unavailable`; closed-grammar test |
| `github.rs`, `fake.rs` | `Api::file`, `Api::release`, `TreeEntry.sha`, fake files, releases, clock |
| `plan.rs`, `projects.rs` | D7; `schedule_context(project)` next to `context` |
| `job.rs` | `load_pipeline` run kind; prepare names; intake; scheduled flow; `status` routing; deadline cap; vault wiring (0.8.0) |
| `ci.rs` | `for_push()` (skip marked steps without `--step`); `--step NAME` gate and run set; the vault read in 0.8.0 (T031, T033) |
| `engine.rs` | the `results` line filter on the step stdout path (D11); vault names ride `ctx.secrets` |
| `rust-ci-runner/alerts/factory-ci.yaml` | alert rules of FR-085 (T040) |
| `rust-ci-runner/.factory-ci.toml` | process groups for `ledger_http_tests::` and `job_schedule_tests::` with `--skip` flags |
| `rust-ci-runner/Cargo.toml`, `Cargo.lock` | version 0.7.0, later 0.8.0 (root package entry only) |
| `.github/workflows/factory-ci-tick.yml` | one `install bw` step in `run` with `continue-on-error: true` (0.8.0) |
| `.github/workflows/factory-monorepo-ci.yml` | optional input `step`, `REF` forced to `main` when it is set, concurrency group, `--step` argument, comment (0.7.0, T032) |
| `rust-ci-runner/Dockerfile` | `nodejs` and the pinned `bw` bundle with a wrapper (0.8.0, T034) |
| `README.md`, `rust-ci-runner/README.md`, GitHub description | last task |

### Not changed

`.github/scripts/*`, the other workflows, `rust-ci-runner/scripts`, the watch file (it is a Bitwarden value). `rust-ci-runner/Dockerfile` and `factory-monorepo-ci.yml` change only as listed above (image 0.8.0, workflow input 0.7.0).

## Data and API contracts

[contracts/factory-ci-toml.md](contracts/factory-ci-toml.md) (final syntax, selection table, vault match), [contracts/ledger.md](contracts/ledger.md) (tag, body, calls, retention), [contracts/config-files.md](contracts/config-files.md) (command lines, workflow step, keys), [contracts/loki-lines.md](contracts/loki-lines.md), [data-model.md](data-model.md).

## Owner actions (not engineer tasks)

1. Check whether this GitHub plan offers rulesets and branch protection on a private repo (`gh api repos/sudtanj/factory-monorepo/rulesets`; 403 means no). If yes, add a ruleset on `main` of `factory-monorepo`: required pull request with 1 approval and code-owner review, no force push, no deletion, empty bypass list. If no, accept `accept_unprotected_main = true` knowingly (R1, R32).
2. Add a `CODEOWNERS` file owned by the human owner only, covering each scheduled project's `.factory-ci.toml`, the folder of each marked step and `CODEOWNERS` itself. Keep agents without merge rights on this repo while a vault declaration exists.
3. In the Bitwarden value `FACTORY_CI_REPOS`: give the `sudtanj/factory-monorepo` entry a numeric `id` and `secret_branches = ["main"]`, and, only if action 1 found no protection, `accept_unprotected_main = true`; all after the 0.7.0 bump.
4. Create the schedule token: fine-grained, resource owner `sudtanj`, repository access `sudtanj/factory-monorepo` only, Contents read and write, no Workflows permission, nothing else (Metadata read is implicit), 90-day expiry with a reminder 14 days before. Store it as `sudtanj/factory-monorepo/FACTORY_CI_SCHEDULE_TOKEN` in the plain lane's Bitwarden project. Optional: a tag ruleset that spares only `factory-ci-schedule/**`.
5. Check `factory-monorepo` for `release` and tag-push workflow triggers (`gh api repos/sudtanj/factory-monorepo/contents/.github` returning 404 closes it) and the watch notification setting for releases.
6. Confirm the five vault keys exist as `<repo>/<NAME>` (done), the account is on the US cloud, the runner's account has the view-only role on the one collection, and the Lucky Pot item has an https URI on `honeygain.com` or a subdomain; keep one login item per domain.
7. Environment `factory-ci`: deployment branches limited to `main`, no secret at repository level, "approve fork PR workflows" on, a short list of people with write access; record the result in the pull request. The tick stays on GitHub-hosted runners.
8. Confirm Loki retention is at least 14 days; name the dispatcher (who runs it, how often, how to restart) for the README.
9. Run the pin-first sequence of quickstart section 2 for each release, and the canaries (agent or owner; no value printed).
10. No store repo, no state token, no ledger seeding (all dropped).

## Devops infrastructure assessment

Source: `devops-assessment.md` (265af62), folded in on 2026-11-29. Required changes are in the steps below; each finding has a disposition. The `--prev` question is answered yes (`factory-ci-job.sh:53` appends it before the prepare call), and T006 pins it with a prepare-mode test (lead decision 10).

| Finding | Disposition |
|---|---|
| B1 rollout contradicts `:latest`, rollback restores nothing | Accepted: pin-first sequence in FR-038, quickstart section 2 and T018, T019, T024; rollback target is the recorded digest, never empty |
| B2 no missed-slot signal | Accepted: `schedule pre-claim error <word>` line (FR-074), alert rules file and test (FR-085, T040), 20-minute heartbeat grace, dispatcher named in the README |
| M1 `install bw` can fail every item | Accepted: `continue-on-error: true`, delete on mismatch, published checksum, Rust test on the flag (FR-075, T020); tick rows still run because the flag keeps the job going |
| M2 token cannot be fenced without Pro | Accepted: the merge gate fences it when protection exists, `accept_unprotected_main` and R1 state the residual when not; owner action 1 checks first; the claims-only store repo is named in R1 |
| M3 failed slot final, no runbook | Accepted: runbook (quickstart section 7, FR-041); pre-pull of images before the claim (FR-088, T015) |
| M4 10-minute cap has no budget | Accepted: budget table in the README, first run accepted only under 7 minutes (T025, FR-041); pull moved outside the cap |
| M5 token expiry fails quietly | Accepted: reminder, quiet expiry line from the response header (FR-089), pre-claim alert, rotation runbook |
| m1 lateness wording | Accepted: contract and README text |
| m2 release effects | Accepted: owner action 5 |
| m3 retention page size, Loki retention | Accepted: `per_page=100` (FR-079, T013); retention check is owner action 8; alert on `claim sweep failed` |
| m4 status evidence thin | Accepted: SC-010 now measured from Loki |
| m5 scheduled `error` on the tip of `main` | Accepted: README sentence |
| m6 kill switch | Accepted: quickstart section 6 first line |
| m7 rollback order | Accepted: order and reason in quickstart section 6 and FR-041 |
| m8 pre-merge proof wording | Accepted: "green before the tag" in FR-038 and quickstart section 1 |
| m9 contradiction on manual `ci` | Accepted: the sentence is removed (spec Clarifications) |
| m10 canaries write real claims | Accepted: scratch project name, delete after (quickstart C1) |
| m11 `bw` path, `HOME`, `TMPDIR` | Accepted: FR-076, T022 |

Other facts kept from the first assessment: one `bw` download per `run` item (about 46 MB), serial tick, about 290 GETs a day per scheduled project, rollback by one `gh variable set`.

## Security assessment

Source: `threat-model.md` (9004c89), folded in on 2026-11-29. Owner rule read as: no agent, log, status or artifact shows a Bitwarden credential or vault value; a step gets only what it declares; debugging works with no value visible.

| Finding | Disposition |
|---|---|
| B1 unreviewed `main` can exfiltrate | Accepted: the merge gate (FR-086, D10, T036, T037); `CODEOWNERS` and no agent merge rights (owner action 2, README); fallback `accept_unprotected_main` with a warning and an alert |
| B2 manual run unspecified, ref from the caller | Kept by lead decision 4 (the owner asked for it after the model was written), hardened: the ref is never a caller input (workflow forces `main`, the runner refuses any other value) and the merge gate applies. This closes the any-branch concern: no ref other than `main` can reach the vault, and `main` must show reviewed code. No separate Environment with reviewers is added (owner action 7 limits the Environment instead) |
| M1 vault values reach a public log | Accepted: FR-076, D12, T008, T022 (closed reasons, stderr discarded, no serde text, `::add-mask::`, malformed-JSON canary test) |
| M2 whole collection read, wrong item | Partly accepted: minimal parse, view-only role, hostile URI table (FR-043, owner action 6). Refusing more than one match is rejected: the owner chose "first found"; the count-only warning and alert replace it. The order is by UUID and the README says so |
| M3 Environment protection assumed | Accepted: owner action 7, recorded in the pull request |
| M4 token power | Partly accepted: no Workflows permission, optional tag ruleset, canary C8b, residual stated (R1). A 30-day expiry is rejected: 90 days with a reminder and the expiry warning keep rotation cheap, and the gate fences the token when protection exists |
| M5 `prev_sha == sha` is the only marker | Rejected as an explicit `kind` field: the frozen script cannot pass a new flag without a script edit. Mitigated by the gate, `branch == main`, the prepare-mode test of `--prev`, and a plan test that no push row has equal shas |
| M6 observability collides with the owner rule | Accepted with the lead's variant: `results` over stdout, not a file (FR-087, D11, T038, T039) |
| M7 `docker inspect` shows secrets | Accepted as a statement: the tick stays on GitHub-hosted runners (README, owner action 7); the lint already pins `runs-on` |
| m1 proc environment | Accepted as a README statement; no new dependency |
| m2 `bw` data directory | Accepted: FR-076, T022 (outside the mounted workspace, 0700, fail if exists, drop guard, residue check in C6, `logout` does not revoke the key) |
| m3 order of D5 | Accepted: read-only lookup first, vault read, claim create (D5, ledger contract, T015) |
| m4 forged claim | Accepted: body epoch earlier than the slot is stale (FR-063); the slot-missing alert (FR-085) |
| m5 tag length and shape | Accepted: 200-byte bound, exact-project sweep, `x` versus `x/y` test (FR-063, FR-079, T004) |
| m6 `bw` pin | Accepted: published checksum, absolute path, `bw --version` before login (FR-075, FR-076, T020, T022) |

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

Amendments of 2026-11-29 after the devops assessment and the threat model (lead decisions 1 to 10). Briefs T001 to T035 keep their IDs and gain these obligations; T036 to T040 are new.

- **T006 adds** (decision 10, devops): a prepare-mode run with `--prev` equal to `--sha` lists the schedule token and one without `--prev` lists none; the order lookup, pull, vault, create; a taken slot ends before any vault call; `schedule pre-claim error <word>` for each cause; the expiry warning from the response header; pre-pull failure leaves the slot due; the `results` status description.
- **T008 adds**: malformed JSON holding a canary value leaves no trace in any sink (stdout, stderr, status, Loki, panic text); `bw` stderr is never captured; the hostile URI table of contracts/factory-ci-toml.md; two matches take the lowest id in any input order and write `vault domain matched 2 items`; the data directory is created 0700, outside the mounted checkout, fails if it exists, is removed on panic and is absent before the first container; `::add-mask::` lines with `%`, CR and LF escaped; `bw --version` mismatch ends `vault unavailable`.
- **T013 adds**: tag length bound of 200 bytes and the exact-project sweep (`x` never sweeps `x/y/...`), `per_page=100`, a body epoch earlier than the slot is stale, the response header expiry parse.
- **T015 adds**: the order of D5 (lookup, pull, vault, results check, create), the merge gate call, pre-pull of step images with a 10-minute limit outside the cap, `schedule pre-claim error <word>`, the expiry line, the `results` description of a pass.
- **T018, T019, T024 become pin-first** (FR-038): T018 records the previous digest and pins it before the tag; T019 pins the new digest, watches two ticks, then clears the variable; rollback sets the recorded digest, never an empty value. T024 repeats this with the 0.7.0 digest as the target.
- **T020 adds**: `continue-on-error: true`, delete the download on mismatch, the published checksum file when the release has one, a Rust test that reads the workflow file and asserts the flag, and a check that the tick `run` rows still run when the step fails.
- **T021 adds**: owner actions 1 to 8 of this plan and canaries C8, C8b, C9, C10; canaries use a scratch project and delete claims after (`--cleanup-tag`).
- **T022 adds**: FR-076 and D12 in full (closed reasons, absolute `bw` path, `HOME` and `TMPDIR` in the data directory, no `panic = "abort"`, drop guard).
- **T031 adds**: the merge gate and `main not protected` for `ci --step`, and the refusal of any ref other than `main`. **T032 adds**: `REF` set to `main` whenever `step` is non-empty.
- **T036 Gate tests (FR-086, US6).** File `protection_tests.rs` (module declared in T001): each missing rule, a ruleset with a bypass actor, `enforce_admins` false, a 403, the protection fallback, `accept_unprotected_main` with each wrong value (a watch-file error) and with `true` (warning written), a plan walk that plans no row and adds `entry N: main not protected`, and `ci --step` ending `main not protected` before any `bw` call. Parallel with T002 to T008.
- **T037 Gate code (FR-086).** `rust-ci-runner/src/protection.rs`, `WatchEntry.accept_unprotected_main` in `watch.rs` (cite `data-model.md` `WatchEntry.accept_unprotected_main`), `Api` calls for the three endpoints in `github.rs` and `fake.rs`, wiring in `plan.rs` and `ci.rs`, `main not protected` in `FAULTS`; after T036, T012.
- **T038 Results tests (FR-087, US7).** File `results_tests.rs` (module declared in T001): the rows of contracts/factory-ci-toml.md "Step key results" and the overlap refusal. Parallel with T002 to T008.
- **T039 Results code (FR-087).** `Step.results` and its validation in `pipeline.rs` (cite `data-model.md` `Step.results`), the line filter in the step stdout path in `engine.rs`, the status description and Loki line in `job.rs`; after T038, T011.
- **T040 Alert rules (FR-085).** `rust-ci-runner/alerts/factory-ci.yaml` with the rules of FR-085 and a Rust test `alerts_tests.rs` that reads the file and `contracts/loki-lines.md` and asserts every string is in both; after T015.

## Test plan (qa)

| Level | What | Where |
|---|---|---|
| Unit | schedule parse and `due` table; tag grammar; body stale boundaries; `decide`; pipeline validation and selection; domain matcher; redaction of each key and its base64 forms | `schedule_tests`, `ledger_tests`, `pipeline_schedule_tests`, `vault_tests` |
| Mock server | claim create, 422, lookup, patch, sweep over tiny_http; fixed host and no redirects | `ledger_http_tests` (own process group) |
| Integration | scheduled `job` against fakes, ten-tick plan walk, status routing, hostile-list test with the new lines | `job_schedule_tests` (own group), `plan_schedule_tests`, 013's `plan_hostile_tests` |
| Lint and shell | workflow lint and shell tests with the new step | `.github/scripts/factory-ci-lint-workflow.sh`, `test-factory-ci-*.sh` |
| Canary (quickstart) | real repo: tag lookup with `/`, 422 on duplicate, patch body, `matching-refs`, `bw` version and a read with no value printed | owner or approved agent |
| Unit | merge gate table, `results` rows, vault error canaries, hostile URI table | `protection_tests`, `results_tests`, `vault_tests` |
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
| merge gate | rules or protection unreadable, a rule missing, bypass present | `protection.rs` answer | no scheduled row, `entry N: main not protected`; manual run `main not protected`; `accept_unprotected_main` overrides with a warning | `protection_tests` |
| results | undeclared line, near-miss, declared string equal to a secret | line filter, overlap check | undeclared lines stay dark; overlap ends the row `pipeline file refused` before the claim | `results_tests` |
| pre-pull | registry outage | pull exit code | pre-claim error (`pipeline`), slot stays due, hourly backoff | `job_schedule_tests` |
| vault read | any `bw`, JSON or UTF-8 failure | closed enum | fixed reason only, no error text anywhere | `vault_tests` canary |

## Pre-mortem (assume it shipped and broke)

1. **The Lucky Pot step ran on every push to `main`.** Cause: marked step not skipped on push rows. Prevented by `for_push()` in every `load_pipeline` caller and the selection table test, including `ci` and `local`.
2. **The slot ran twice a day.** Cause: tag lookup misses the claim (slash routing) or `plan` and `job` compute `due` from different clocks. Prevented by the 422 as the only authority, `due` from the `Date` header in both, the 2 s skew test, canary C3 before the first toml change.
3. **The vault picked the wrong item.** Cause: two items for one domain or a subdomain with a lower id. Prevented by the fixed id order, the candidate count in Loki, the README rule of one item per domain.
4. **A secret reached a log, tag or status.** Cause: a new `format!` quoting a domain, item or key. Prevented by the 013 hostile-list test extended with all six canaries and domain, field and item canaries, and by tag grammar tests.
5. **The tick stopped planning other repos.** Cause: a ledger fault or a slow `bw` install made the plan or run job fail. Prevented by the ledger fault rule (push rows still plan), the 30 s read limit, the `HAVE_BWS` gate on the install, the two-tick watch and one-command rollback.
6. **A manual dispatch ran a secret step off the gate.** Cause: a ref other than `main`, an unmarked step name or a non-private repo accepted by `ci --step`. Prevented by the gate table of T030 (every refusal returns `step not allowed` before a `bw` call), the write-access boundary of `workflow_dispatch` stated in README and workflow, and the `main` guard of the job.
7. **An unreviewed commit reached the vault.** Cause: `main` unprotected and the gate bypassed by the key. Prevented by the gate (FR-086), `CODEOWNERS`, no agent merge rights, and the `main unprotected accepted` warning and alert when the key is used.
8. **A rollback broke the whole project.** Cause: `[schedule]`, `schedule = true`, `results`, `vault` or `accept_unprotected_main` still present when 0.6.0 was pinned. Prevented by the rollback order (toml and key first), written in quickstart section 6.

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
- I11 For any protection answer, `main_protected` is true only if the required rules are all present with an empty bypass list or the fallback checks all pass; any error gives false; `accept_unprotected_main` is the only override.
- I12 For any step output, the shipped lines are exactly those equal to a declared `results` string; no other byte of the output reaches any sink.
- I13 For any `bw` failure, no sink holds text derived from `bw` output; the reason is one of the closed list.
- I14 The scheduled job never starts a `bw` call before the read-only claim lookup has found the slot free.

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

1. Merge the code (T001 to T017, T030 to T032, T036 to T040) with the CI green; dispatch `factory-monorepo-ci` for `rust-ci-runner`; green before the tag.
2. Pin-first release (quickstart section 2): record the 0.6.0 digest, pin it, tag 0.7.0, pin the new digest, watch two ticks, clear the pin. Rollback target: the recorded digest, never empty.
3. Owner actions 1 to 8; canaries C1 to C5, C7 to C10.
4. Add `[schedule]`, the marked step, `results` and (after 0.8.0) `vault` to the Lucky Pot project; first scheduled run.
5. 0.8.0: merge T020 (tick workflow step), T022 to T023, T033 and T034, then the same pin-first sequence with the 0.7.0 digest as the target, canary C6 and the supervised manual run T035, then add `vault` to the project toml.
Fastest stop with no deploy: remove `secret_branches` from the watch entry in Bitwarden. Full rollback in this order: revert the project toml keys, remove `accept_unprotected_main`, pin the recorded digest, revert the workflow edits and the Rust commits. 0.8.0 to 0.7.0 is benign. Claims stay as releases and tags; delete by hand with `gh release delete <tag> --cleanup-tag --yes`.

## Open risks

- R27 and R28: the `bw` flags and the slash-tag lookup are unproven by an agent; canaries C3 and C6 decide. Fallback for R28 is in the quickstart.
- The `bw` pin is from the 2026-11-28 research, not re-verified today; T020 re-verifies.
- R1 residual: the token can push unprotected branches and tags.
- R13: first-match by id can pick a subdomain item.
- R25: `bw` installs on every `run` item.
- R32 and the gate: on a free personal repo the gate can only pass through `accept_unprotected_main`; the canary C8 decides which; an agent with merge rights is then the residual path.
- Rejected on purpose: an explicit row `kind` (needs a script edit), refusing multiple domain matches (owner's rule), a 30-day token (90 days kept), a results file (stdout vocabulary kept).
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
