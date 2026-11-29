# Implementation Plan: Scheduled tick runs and a vault login for pipeline steps

**Branch**: `011-ci-state-queue` | **Date**: 2026-11-29 (re-plan after the owner re-scope, the manual run, the devops assessment, the threat model and the critique) | **Spec**: [spec.md](spec.md)

**Input**: `specs/011-ci-state-queue/spec.md`. The earlier plan (queue, state, artifacts, store repo) is kept whole in `deferred/plan-full.md`. Companion reviews in this folder: `devops-assessment.md` (265af62), `threat-model.md` (9004c89), `critique.md` (064be03); each finding has a disposition below.

Skill note: `.specify/scripts/bash/setup-plan.sh` was not run, because it copies the template over `plan.md`; the template sections are filled below. `.specify/extensions.yml` does not exist, so no hooks ran. `/speckit-analyze` ran on this revision (grep-based coverage and stale-term checks).

## Summary

One runner release, 0.7.0, on top of `main` at 77a269a (runner 0.6.0, features 012, 013 and 014 merged), shipped pin-first.

1. **Schedule.** A project's `.factory-ci.toml` gets `[schedule]` (`every`, `offset`, UTC, 15-minute floor) and one or more steps marked `schedule = true`. `plan` reads the project's pipeline at the tip of `main`, computes the due slot and looks up one release in the watched repo itself, tag `factory-ci-schedule/<project>/<slot-UTC>-<n>`. No claim for the slot (or a stale one) gives a scheduled row (`prev_sha == sha`). The run job looks the claim up read-only, reads the vault, creates the release with `FACTORY_CI_SCHEDULE_TOKEN` (GitHub answers 422 to a second create of one tag: the atomic claim), runs only the marked steps and what they need, sets the release body to `p` or `f`, posts one status to `factory-ci-schedule/<project>`, and keeps the 4 newest claims of the project.
2. **Vault.** A marked step declares `vault = [{ domain, field, env }]`. The runner reads five keys from the names file and runs one script, `bw-list`, inside the runner image (on the tick in a throwaway container of the pinned image, in the manual `ci` directly). The script does login, unlock, list of the one dedicated collection, logout and wipe. The runner picks per domain the lowest-id login with an https URI on that domain or a subdomain, reads only the declared fields and starts the steps with those values.
3. **Manual run.** `ci --step NAME` (a new optional input of the manual workflow) runs one marked step and its needs on demand, under the same gates as a scheduled row, with no claim and no status, also when the project has no `[schedule]` (D9).
4. **Guards.** A merge gate (one rules call, or the owner's `accept_unprotected_main`), a closed `results` vocabulary for dark steps, pre-pull before the claim, a quiet token-expiry line and alert rules (D10, D11, FR-085 to FR-089).

Everything is Rust and toml except two small workflow edits (one `env:` line in the tick, one input in the manual workflow), one shell script (`bw-list.sh`) and the Dockerfile (`nodejs` and the `bw` bundle). No file under `.github/scripts/` changes.

## Architecture decisions and rejected alternatives

### D1 Ledger: one GitHub release per claimed slot, in the watched repo

Owner decision 2026-11-29. Release tag `factory-ci-schedule/<project>/<slot>-<n>` (contracts/ledger.md, contracts/factory-ci-toml.md). Create = `POST /repos/<repo>/releases` with `target_commitish` the row's sha; an existing tag answers 422. The body `<o>.<epoch>.<runid>` (`r`, `p`, `f`) is changed by `PATCH` and read by name: `plan` computes the names of slot `due` (`-0`, then `-1` only after a stale `-0`) and makes one or two `GET releases/tags/<tag>` calls per project per tick. No listing, no pagination, no 300-asset cap, no seeding, no store repo, no new read scope, no `uploads.github.com`, no SHA-256 (no `ring`).

Rejected: a bare git tag (atomic, but no time and no mutable state, so the stale rule and the outcome would need extra marker tags); the separate store repo with asset claims (the 2026-11-28 design, `deferred/plan-full.md` D21); commit statuses (1000 cap, no atomic create); a shared JSON file (races); annotated tags (three calls).

Cost accepted: claims show on the Releases page as prereleases (4 per project stay), and a `release` or tag-push workflow of the watched repo would fire (owner action 5). A tag lookup containing `/` is documented for plain names only (R28, canaries C2 and C3). The claim is atomic only if GitHub serializes two simultaneous creates: canary C2 runs two parallel POSTs.

Retention: after a claim ends the job lists `GET git/matching-refs/tags/factory-ci-schedule/<project>/?per_page=100`, keeps names that match the grammar for exactly that project (`x` never sweeps `x/y/...`), and deletes all but the 4 newest by name (release by id, then the tag), at most 5 per run, failures logged only.

### D2 `schedule = true`: one key chooses the steps of a run

`Pipeline::for_push()` drops the marked steps; `Pipeline::for_schedule(name)` keeps the marked steps (all, or just `name` for a manual run) plus their transitive `depends_on` (the `only` walk of `pipeline.rs` already does this for one step). `load_pipeline` gets a run-kind argument so `ci` without a step, `local` and push rows call `for_push`, a scheduled row and `ci --step` call `for_schedule`; every caller is updated (grep `load_pipeline`). Validation runs on the whole file first (`parse`). `vault` and `results` are allowed only on marked steps and marked steps are removed before the secrets check, so a push row never sees `vault` or `secrets` of a marked step. `[schedule]` needs at least one marked step; a marked step with no `[schedule]` table is allowed (owner decision from the 006 critique): `plan` never schedules it, `ci --step` can run it. The secrets lift (FR-081) is `prepare(..., allow_secrets = scheduled)` plus prepare listing the marked steps' `secrets` names. Rejected: a `[schedule].steps` list, a separate pipeline file.

### D3 Vault read: `bw` only in the image, one script, by domain

- **One location.** `bw` lives in the runner image only (Dockerfile: Alpine `nodejs` and the `@bitwarden/cli` 2026.10.1 npm tarball (SHA-256 by `ADD --checksum`, installed with `npm install -g --prefix /opt/bw` in a build stage), `/usr/local/bin/bw`, the script `/usr/local/bin/bw-list`). Candidate pin from the 2026-11-28 research: release `cli-v2026.10.1`, `cli-2026.10.1.tgz` from the npm registry, sha256 `79607f1362efca6fe1951dce7fee79bbfa7bb8f08a0d91715dece80bc1896168` (the npm-build zip was rejected on 2026-11-29: its `bw.js` requires about 25 `node_modules` the zip does not hold; the standalone binary was rejected too: it is a glibc build and fails on Alpine even with `gcompat`, `fcntl64` not found); T034 re-verifies it. Manual `ci` runs in the image and calls `bw-list` directly. The tick runs the binary on the VM, so the runner starts `docker run --rm --init --read-only --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp:rw,size=64m -e HOME=/tmp -e BW_CLIENTID -e BW_CLIENTSECRET -e BW_PASSWORD --entrypoint /usr/local/bin/bw-list "$FACTORY_CI_RUNNER_IMAGE" <org> <col>` only when a marked step declares `vault`; values travel in the child environment, never argv. The tick `run` job passes the image reference it already holds (`needs.plan.outputs.image`) to the `job` step in one added `env:` line.
- **Why not a VM install step** (the earlier plan, and the lead's "install only in rows that need it"): a conditional install step is impossible, because the lint forbids `matrix.*` outside `ITEM_BLOB` and the plan script cannot be edited to emit a flag; an unconditional step would download about 190 MB for every push row. The lazy container start downloads nothing extra for rows without `vault` and removes the second pin, the second canary and `continue-on-error`. The remaining cost is the runner image layer (+70 to 90 MB for `nodejs` and the bundle) that every `run` item pulls (R25). Fallback if a frozen shell test rejects the env line or the Node bundle fails on Alpine: the `install bw` step with the standalone `bw-oss-linux` zip, as first planned.
- **`bw-list`** (`rust-ci-runner/bw-list.sh`, a short POSIX script): `BITWARDENCLI_APPDATA_DIR=$(mktemp -d /tmp/bwXXXXXX)` (0700), `trap` removes it and runs `bw logout`; `bw login --apikey --nointeraction --quiet` (exit 11 on failure), `bw unlock --passwordenv BW_PASSWORD --raw --nointeraction` (exit 12), `BW_SESSION=<session> bw list items --organizationid "$1" --collectionid "$2" --nointeraction` (exit 13), `bw --version` check (14), wipe check (15); all `bw` stderr to `/dev/null`; stdout carries only the list. 60 s limit and one retry in the runner, never after 11 or 12.
- **Match** (FR-043): parse the JSON into `serde_json::Value`, keep login items (type 1) with an https URI whose authority (up to the first of `/ ? # \`) has no userinfo, no control character, no `%`, a non-empty host equal to the domain or ending in `.<domain>`; sort by id bytewise; take the first; more than one match writes `vault domain matched <n> items`. Other items are dropped unread. The URI parser is a few lines, tested on the hostile table.
- **Values** go into the redactor first (`log.add_secrets`), then `::add-mask::` lines (value, base64, each line of 4 or more characters, `%`/CR/LF escaped), then into `ctx.secrets` under their `env` names; each step's effective `secrets` list gains its vault env names, so the existing step-secret route carries them. A step that holds secrets ships no output (`engine.rs:360`); only `results` lines leave (D11).
- **Errors** (FR-076): every failure is one variant of a closed enum whose `Display` is the reason word; no `serde`, io or UTF-8 error text, nothing derived from `bw-list` output, reaches a line or a panic message.

Rejected: matching by item name (superseded by the owner), `bw get item <name>` or `--search` (names in argv), the Bitwarden web API directly (reimplements decryption), a VM-installed standalone binary plus an image copy (two pins, two canaries, per-row download).

### D4 Which rows and who may do what

`WatchEntry::store_allowed(branch, private)` is true when the repo is private, the branch is `main` and `secret_branches` is exactly `["main"]` (name kept; it gates the claim write, the vault and the secrets lift). `plan` sets `secrets_ok = store_allowed || 012 image rule` on every row and plans scheduled rows only for entries with a numeric `id` (without it the frozen script cannot resolve `<repo>/<NAME>`; one problem line `entry N`) and for projects whose file has `[schedule]`. Prepare mode lists names only when `branch == "main"` and the row is scheduled: `FACTORY_CI_SCHEDULE_TOKEN`; the five vault names when a marked step has `vault`; the `secrets` names of marked steps; plus 012's image names as today. The frozen script then needs `secrets_ok` (it refuses `secrets not allowed on this branch` otherwise), resolves each name, masks and exports it, and unsets the bws token. The final `job` takes the six runner variables once, removes them before any thread or child exists, and adds them (and `base64("x-access-token:" + token)`) to the redactor before any line or call. The scheduled-row marker is `prev_sha == sha` plus `branch == main` plus the gate; an explicit `kind` field was rejected (D10).

### D5 Order inside the scheduled `job`

1. Flags, target, `require_pinned`, `log_config` (as today).
2. Intake of the runner-only variables; a missing token is the status reason `schedule token not configured` (Loki `schedule pre-claim error token`), a missing vault key `vault unavailable` (reason `key`).
3. Checkout; `parse`; `for_schedule()`; `prepare` with `allow_secrets = true`; dind check. (The merge gate is `plan`'s check; the job does not repeat it.)
4. Read-only claim lookup (`-0`, then `-1` after a stale `-0`): a taken slot ends silently before any master-password login (`schedule silent exit claim lost`, exit 0, no status).
5. Pull the step images (FR-088); read the vault through `bw-list` when a marked step declares `vault`; check `results` against the values (FR-087). A failure here is before the claim (FR-074): `error` status on the schedule context plus `schedule pre-claim error <word>`, the plan backs off `min(every, 3600 s)`, the slot stays due.
6. Create the claim; 422 means lost (silent); 201 starts the run; other 4xx is `schedule claim failed`. The response header gives the token expiry warning (FR-089).
7. `run_pipeline` with the deadline `min(start + 10 min, job deadline)` over the selected steps; the `results` filter ships only declared lines.
8. Right after it returns: `PATCH` the body to `p` or `f` (3 tries, rate-limit pause).
9. Sweep (FR-079), cleanup, post the final status by FR-004 (a declared result string is the description of a pass).

A push row is untouched: steps 1, 3 (`for_push()`), then the usual run and post.

### D6 Status routing (FR-073)

`job::status` reads the latest own status of the push context for the sha. `pending` means a push row, so the `error` goes to the push context as today. Anything else is a scheduled row: the `error` goes to `factory-ci-schedule[/<project>]`. A failed read posts nothing and exits 1. The critique (M9) points out that a push row whose `pending` post failed is classified as scheduled; accepted: its `error` lands on the schedule context and the push walk plans that sha again next tick, which is harmless. The alternative of having the scheduled path always post to its own context is already how `job` posts; only the frozen fallback needs the read, because it cannot know the row kind (no `--prev`).

### D7 Plan changes

`github.rs`: `Api::file(repo, sha, path)` (contents blob, 64 KiB), `Api::release(repo, tag)` returning `Option<Release { id, body }>` plus the `Date` header as epoch, `Api::rules(repo, branch)`, `TreeEntry.sha`. `HttpApi` implements them with the plan token; `fake.rs` gains files, releases, rules and a settable clock. `plan.rs` `read_repo`: for entries that pass the store gate (private, `secret_branches` exactly `["main"]`, no `allow_docker`), each non-`docker/` project of the tip of `main`: the file read by path (40 reads per tick, over that the repo is `unchecked`; no blob sha is needed, so `TreeEntry.sha` is not added). A file with `[schedule]` under an entry without an `id` gives one problem line `entry N: scheduling needs an id` (spec line 61) and no scheduled row. Then, `pipeline::parse`, `schedule`, then the merge gate (D10, once per repo per tick), the lookups of D1, the backoff read from the status cache, and one row or a problem. A ledger fault plans no scheduled row for the repo, one problem line, and push rows still plan. Scheduled rows: `prev_sha = sha`, `secrets_ok = true`, `retry = false`, no `pending`, no write-cap use, after push rows in `order`, dropped when a push row for the same (repo, branch, project) exists. The heartbeat gets counts only.

### D8 Release plan (one release)

Everything ships as 0.7.0, pin-first: record the 0.6.0 digest, pin it, tag, pin the new digest, watch two ticks, clear the pin; one rollback, the recorded digest, never empty. Inside the pull request the order is: Dockerfile and `bw-list.sh` and the workflow edits first (inert until the runner calls them), then the Rust. The manual `ci` runs the same variable or `:latest`, so it gets the release at the same time.

### D9 Manual run of one marked step

The manual workflow `factory-monorepo-ci.yml` gets an optional input `step`; `ci` gets `--step NAME` (empty means no step). With a step, `ci` runs `for_schedule(NAME)` after the checks a scheduled row passes: the entry matches, the repo is private, the ref is exactly `main`, `secret_branches` is exactly `["main"]`, the merge gate (D10) passes, and `NAME` is a step marked `schedule = true`. Anything else ends `[runner] step not allowed` (or `main not protected`) before any `bw-list` call or container. The project need not have `[schedule]`; `plan` never schedules a file without it. No claim, no schedule status, no schedule token; one Loki line `manual run`. Output stays dark: the engine withholds the output of a step that holds secrets, and only `results` lines leave.

The workflow passes `--step "$STEP"` always double-quoted and leaves `REF: ${{ inputs.ref }}` unchanged, because the frozen `test-factory-monorepo-ci.sh` forbids an unquoted `$` on the `docker run` line and requires the `REF: ${{ inputs.<name> }}` form. The runner is the single enforcement point for the ref, and a Rust test pins that every ref except `main` is refused when a step is set. Authorization: `workflow_dispatch` is open only to users with write access to the infrastructure repo, runs only from `main` of that repo (the job's `if`) and in the Environment `factory-ci`.

Unmarked step: refused (it would make `--step` mean two things, plain `ci` already covers unmarked steps, and the mark stays the one place that says a step may touch secrets). `local --step` on a marked vault step ends `vault unavailable`. A manual run and a scheduled run take no shared lock; the README says not to start a manual run in the slot window (accepted, recorded in R30).

### D10 Merge gate (lead decision 3 reduced by the critique)

One call: `GET /repos/{o}/{r}/rules/branches/main` with the plan token; the gate passes when the answer lists a `pull_request` rule with `required_approving_review_count >= 1`, `require_code_owner_review`, `dismiss_stale_reviews_on_push` and `require_last_push_approval`, a `non_fast_forward` rule and a `deletion` rule. `plan` makes it for scheduled rows (cached per repo per tick) and `ci --step` makes it itself; the job does not repeat it (the plan-to-job gap is minutes). Any error, 403, 404 or missing rule is "not protected": no scheduled row (problem line `entry N: main not protected`) or `[runner] main not protected` for a manual run, unless the entry has `accept_unprotected_main = true` (a new `Option<bool>` in `watch.rs`, the literal `true` only), which runs the row and writes a warning. No branch-protection fallback and no ruleset follow-up: the rules endpoint does not show bypass actors, so "no bypass" is an owner action, not a runner check. The key reaches 0.6.0 as an unknown key, so the owner sets it after the 0.7.0 bump and removes it before a rollback. Canary C8 (first in the quickstart) says which answer the plan token can read and whether this GitHub plan offers rulesets; code relies on neither until it is run. Rejected: an explicit `kind = "schedule"` row field (the job only sees flags the frozen script passes, and a new flag needs a script edit), the bypass check (not visible), a job-side re-check (disagreement window, more calls).

### D11 Results vocabulary

`Step.results` is validated in `pipeline.rs` (at most 8 unique strings of 1 to 80 printable ASCII characters, marked steps only). A small line filter on the step stdout path in `engine.rs` matches each completed line byte for byte against the declared strings and hands only a match to the log as `result <string>`; `job` keeps the last match as the status description of a pass. After the vault read, a declared string that contains or is contained in a value (or a base64 form or line of one) ends the row `pipeline file refused` before the claim. The security model's file channel was rejected for the lead's stdout rule (no file to read from a mounted workspace).

### D12 Tests stay inside `rust-ci-runner/`

The `rust-ci-runner` pipeline mounts only that folder, so no new test reads `.github/` or `specs/`. The earlier tests that did (a workflow-flag test, an alert-versus-contract test) are deleted: the install step they guarded no longer exists, and the alert strings are checked by a shell command in quickstart section 7. Open item for qa: confirm whether the existing `image_tests::the_real_hello_static_passes` (reads `../docker/hello-static`) passes in the last `rust-ci-runner` pipeline run; until then no new test reads outside `rust-ci-runner/`.

## Technical Context

**Language/Version**: Rust 2021, `rust:1.90` in the pipeline, musl static binary in the release.

**Primary Dependencies**: none new in Rust. Image: Alpine `nodejs` (pinned apk version) and the pinned `bw` npm-build bundle.

**Storage**: GitHub releases and tags in the watched repo. Local files under `--work`.

**Testing**: `cargo test --locked --lib` in the `rust-ci-runner` pipeline; tiny_http mock-server tests in their own process groups in `rust-ci-runner/.factory-ci.toml` with matching `--skip` flags; a fake `bw-list` script for `vault_tests`; the unchanged selftest builds the image on the branch and runs the frozen shell tests and the lint on both edited workflows. All tests stay inside `rust-ci-runner/`.

**Target Platform**: the tick copies the binary out of `ghcr.io/sudtanj/rust-ci-runner` and runs it on `ubuntu-24.04` (and starts the same image for `bw-list`); the manual `ci` runs the image in a container.

**Project Type**: CLI, one binary plus one script in the image.

**Constraints**: dev VM 1 GB, no cargo, docker or builds (tests run in CI). The tick is serial; a scheduled run is capped at 10 minutes; the `run` job limit is 45 minutes. No agent runs `bws` or `bw` or reads a secret.

**Performance Goals**: a daily project polled about 290 times a day (one GET per tick, plus one rules call per repo per tick); a claim run adds about 4 calls plus a sweep of at most 5 deletes.

**Scale/Scope**: one scheduled project today (Lucky Pot), up to a few; 4 claims per project kept; 50 vault entries per pipeline.

## Constitution Check

| Principle | Result |
|---|---|
| I One home | Pass. The workflow edits, the image and the runner stay here. |
| II Secrets source | Pass. The workflow edits hold no secret (one image reference, one input). The six values come from Bitwarden inside the run job by the frozen names route. `FACTORY_CI_SCHEDULE_TOKEN` is a Bitwarden value like the others. |
| III Public logs | Pass by design. Fixed fault lines (`vault unavailable`, `step not allowed`, `main not protected`), no repo, project, tag, domain or field name in any public line; `::add-mask::` for each value; the 013 hostile-list test and the canary tests cover each new line. |
| IV Simplicity | Pass with justified additions: no new crate, no store repo, no queue, no seal, no signal handler, one `bw` location. Complexity: `ledger.rs`, `vault.rs`, `schedule.rs`, `protection.rs` (one call), `bw-list.sh`, each tied to a requirement. |
| V Tested | Pass. Every FR maps to a test below; tests come first and stay inside `rust-ci-runner/`. |
| VI Spec-driven | Pass. Specify, plan, tasks and analyze ran on this revision. |

Re-check after design: unchanged. The constitution has no workflow-edit ban; the owner's 2026-11-29 rule allows the smallest change.

## Project Structure

```text
specs/011-ci-state-queue/
├── spec.md  plan.md  research.md  data-model.md  quickstart.md  tasks.md
├── contracts/ factory-ci-toml.md  ledger.md  config-files.md  loki-lines.md
├── checklists/requirements.md
├── devops-assessment.md  threat-model.md  critique.md   (reviews, not edited here)
└── deferred/  (the 2026-11-28 design: plan, tasks, research, contracts, quickstart)
rust-ci-runner/src/ schedule.rs ledger.rs vault.rs protection.rs (+ *_tests.rs), changes below
rust-ci-runner/ bw-list.sh  alerts/factory-ci.yaml  Dockerfile
.github/workflows/factory-ci-tick.yml (one env line)  factory-monorepo-ci.yml (one input)
```

## Files

### Added

| File | Content |
|---|---|
| `rust-ci-runner/src/schedule.rs` | `parse(every, offset)`, `due(now)`, `stamp(slot)`, pure |
| `rust-ci-runner/src/ledger.rs` | tag grammar and `tag(project, slot, n)`, body label parse and format, `stale`, `decide`, `trait Claims`, `HttpClaims` (ureq, schedule token, `api.github.com` only, redirects off, 30 s, one retry, pause, mutations 1 s apart), `claim`, `finish`, `sweep` |
| `rust-ci-runner/src/vault.rs` | the `bw-list` call (tick: `docker run`; manual: direct), exit-code mapping, URI matcher, value map, `::add-mask::` lines; exempt from `tests/no_vendor.rs` for the word `bw` |
| `rust-ci-runner/src/protection.rs` | `main_protected` (D10), one call |
| `rust-ci-runner/bw-list.sh` | the script of D3 |
| `rust-ci-runner/alerts/factory-ci.yaml` | alert rules (FR-085); no test reads it |
| tests | `schedule_tests.rs`, `ledger_tests.rs`, `ledger_http_tests.rs`, `pipeline_schedule_tests.rs`, `plan_schedule_tests.rs`, `job_schedule_tests.rs`, `vault_tests.rs`, `ci_manual_tests.rs`, `protection_tests.rs`, `results_tests.rs` |

### Changed

| File | Change |
|---|---|
| `lib.rs` | declare the new modules |
| `pipeline.rs` | `Schedule`, `Step.schedule`, `Step.vault`, `Step.results`, validation, `for_push`, `for_schedule`, `vault_pairs`, `scheduled_secret_names` |
| `store.rs`, `watch.rs` | the six names as constants; `store_allowed`; `WatchEntry.accept_unprotected_main`; tests that a watch `secrets` list and a pipeline refuse each name |
| `log.rs` | `FAULTS` gains `vault unavailable`, `step not allowed`, `main not protected`; closed-grammar test |
| `github.rs`, `fake.rs` | `Api::file`, `Api::release`, `Api::rules`, `TreeEntry.sha`, fakes |
| `plan.rs`, `projects.rs` | D7; `schedule_context(project)` |
| `job.rs` | `load_pipeline` run kind; prepare names; intake; scheduled flow of D5; `status` routing; deadline; vault wiring; results description |
| `ci.rs` | `for_push()` without a step; `--step NAME` (empty means none), the gate, `for_schedule`, vault intake in the one `bws` call, ref refusal |
| `engine.rs` | the `results` line filter; vault names ride `ctx.secrets` |
| `rust-ci-runner/.factory-ci.toml` | process groups for `ledger_http_tests::` and `job_schedule_tests::` with `--skip` flags |
| `rust-ci-runner/Dockerfile` | `nodejs`, the `bw` bundle, wrapper, `bw-list` |
| `rust-ci-runner/Cargo.toml`, `Cargo.lock` | version 0.7.0 (root entry only) |
| `.github/workflows/factory-ci-tick.yml` | one `env:` line, `FACTORY_CI_RUNNER_IMAGE`, in the `run` job `job` step |
| `.github/workflows/factory-monorepo-ci.yml` | optional input `step`, concurrency group, `--step "$STEP"`, comment |
| `README.md`, `rust-ci-runner/README.md`, GitHub description | last task |

### Not changed

`.github/scripts/*`, every other workflow, `rust-ci-runner/scripts`, the watch file (a Bitwarden value).

## Data and API contracts

[contracts/factory-ci-toml.md](contracts/factory-ci-toml.md) (final syntax, selection table, vault match, results, gate, manual run), [contracts/ledger.md](contracts/ledger.md), [contracts/config-files.md](contracts/config-files.md), [contracts/loki-lines.md](contracts/loki-lines.md), [data-model.md](data-model.md).

## Owner actions (not engineer tasks)

1. Run canary C8 first (`gh api .../rules/branches/main`, `gh api .../rulesets`; quickstart section 4). If this plan offers rulesets, add one on `main` of `factory-monorepo`: required pull request with 1 approval, code-owner review, stale approvals dismissed on push, approval of the last push by someone else, no force push, no deletion, empty bypass list (the runner cannot check the bypass list). If not, accept `accept_unprotected_main = true` knowingly (R1, R32).
2. Add a `CODEOWNERS` file owned by the human owner only, covering each scheduled project's `.factory-ci.toml`, the folder of each marked step and `CODEOWNERS` itself. Keep agents without merge rights on this repo while a vault declaration exists.
3. In the Bitwarden value `FACTORY_CI_REPOS`: give the `sudtanj/factory-monorepo` entry a numeric `id` and `secret_branches = ["main"]`, and `accept_unprotected_main = true` only if action 1 found no protection; all after the 0.7.0 bump.
4. Create the schedule token: fine-grained, `sudtanj`, `sudtanj/factory-monorepo` only, Contents read and write, no Workflows permission, nothing else (Metadata read is implicit), 90-day expiry with a reminder 14 days before. Store it as `sudtanj/factory-monorepo/FACTORY_CI_SCHEDULE_TOKEN` in the plain lane's Bitwarden project.
5. Check `factory-monorepo` for `release` and tag-push workflow triggers (`gh api repos/sudtanj/factory-monorepo/contents/.github` returning 404 closes it) and the watch notification setting for releases.
6. Confirm the five vault keys exist as `<repo>/<NAME>` (done), the account is on the US cloud, the runner's account has the view-only role on the one collection, and the Lucky Pot item has an https URI on `honeygain.com` or a subdomain; keep one login item per domain.
7. Environment `factory-ci`: deployment branches limited to `main`, no secret at repository level, "approve fork PR workflows" on, a short list of people with write access; record the result in the pull request. The tick stays on GitHub-hosted runners.
8. Confirm Loki retention is at least 14 days; name the dispatcher (who runs it, how often, how to restart) for the README; import `rust-ci-runner/alerts/factory-ci.yaml` into Grafana.
9. Run the pin-first release (quickstart section 2) and the canaries; no value is printed.
10. No store repo, no state token, no ledger seeding (all dropped).

## Devops infrastructure assessment

Source: `devops-assessment.md` (265af62), folded in on 2026-11-29. The `--prev` question is answered yes (`factory-ci-job.sh:53` appends it before the prepare call); T006 pins it with a prepare-mode test.

| Finding | Disposition |
|---|---|
| B1 rollout contradicts `:latest` | Accepted: pin-first, one release, one rollback by the recorded digest (FR-038, quickstart section 2, T018, T019) |
| B2 no missed-slot signal | Accepted: `schedule pre-claim error <word>` (FR-074), alert rules (FR-085, T040), 20-minute heartbeat grace, dispatcher named in the README; the file is imported by the owner and checked by a shell command, not a Rust test |
| M1 `install bw` can fail every item | Superseded: there is no install step (D3); the image path is lazy and cannot fail rows without `vault` |
| M2 token cannot be fenced without Pro | Accepted: gate or the override with R1 stating the residual (D10) |
| M3 failed slot final, no runbook | Accepted: runbook, pre-pull before the claim (FR-088) |
| M4 10-minute cap has no budget | Accepted: budget table in the README, first run accepted under 7 minutes (T025) |
| M5 token expiry | Accepted: reminder, expiry line (FR-089), pre-claim alert, rotation runbook |
| m1 to m11 | Accepted as written in the previous revision: lateness wording, release effects (owner action 5), `per_page=100`, SC-010 from Loki, named-context note, kill switch, rollback order, "green before the tag", the contradiction sentence removed, scratch canaries, absolute path and `HOME`/`TMPDIR` (now inside `bw-list`'s container) |

## Security assessment

Source: `threat-model.md` (9004c89), folded in on 2026-11-29.

| Finding | Disposition |
|---|---|
| B1 unreviewed `main` can exfiltrate | Accepted, reduced: one rules call plus the override (D10, FR-086); `CODEOWNERS` and no agent merge rights (owner action 2); bypass list kept empty by the owner because the runner cannot see it |
| B2 manual run, ref from the caller | Kept by lead decision: the runner refuses any ref except `main` and applies the gate; the workflow passes `REF` unchanged because the frozen test requires it; this closes the any-branch concern; Environment limits are owner action 7 |
| M1 vault values in a public log | Accepted: FR-076, D3 (closed reasons, stderr discarded inside `bw-list`, no serde text, `::add-mask::`, malformed-output canary) |
| M2 whole collection read, wrong item | Partly accepted: minimal parse, view-only role, hostile URI table. Refusing multiple matches rejected (owner's "first found"); count warning and alert instead |
| M3 Environment protection assumed | Accepted: owner action 7 |
| M4 token power | Partly accepted: no Workflows permission, canary C1, residual in R1; 30-day expiry rejected (90 days with reminder and expiry line) |
| M5 `prev_sha == sha` marker | Rejected as an explicit field (needs a script edit); mitigated by gate, `main`, the `--prev` prepare test and a plan test that no push row (including a 012 retry whose `prev` equals the sha) has equal shas |
| M6 observability | Accepted with the lead's variant: `results` over stdout (D11) |
| M7 `docker inspect` | Accepted as README text; tick stays on hosted runners |
| m1 to m6 | Accepted; the `bw` data directory and path items now live in `bw-list` and the container (tmpfs, `--rm`); the order lookup, vault, create is D5; the early-epoch rule and the 200-byte tag are in FR-063 |

## Critique

Source: `critique.md` (064be03).

| Finding | Disposition |
|---|---|
| B1 frozen test and `REF` | Accepted exactly as decided: `--step "$STEP"` quoted, `REF` unchanged, empty step means none, runner enforces the ref, Rust test (D9, T031, T032); engineer runs the frozen script before the pull request |
| B2 tests reading outside `rust-ci-runner/` | Accepted: both deleted (D12); quickstart section 7 replaces the alert check; the `the_real_hello_static_passes` question is an open item for qa |
| M1 manual run over-building | Rejected by the owner's explicit request; reduced by one release, no `bw` second copy, and the delete-claim route kept as an alternative test path (quickstart 5); added from the 006 critique: marked step runs by `--step` with no `[schedule]` |
| M2 `bw` in two places, install per item | Resolved by one location, the image, started lazily (D3, FR-075, FR-084); trade-off and fallback stated |
| M3 gate too big | Accepted: one call, override kept, second endpoint and bypass follow-up dropped; C8 first |
| M4 job-side gate contradiction | Accepted: plan only (D5 step 3, D10); `ci --step` checks itself |
| M5 two-release split | Accepted: one release, 0.7.0; the 0.7.0 refusal path and the second pin-first sequence are gone |
| M6 contradictory acceptance checks | Accepted: one statement each (quickstart section 1, FR-039, config-files); the stale alert-file "Deferred" row is fixed |
| M7 atomic claim unproven | Accepted: C2 is two parallel POSTs; the runbook repeats `--cleanup-tag` until the tag is gone |
| M8 blind Honeygain test | Accepted: test the script first with the vault out of the loop, `results` per outcome, the delete-claim route; no lock between a manual and a scheduled run (rejected: supervision and the README note are enough) |
| M9 routing and alert gaps | Partly accepted: D6 stays with the push-row misclassification recorded; T005 adds the 012 retry case; the owner imports the alert file (owner action 8) and FR-085 stays |
| minors | First-match canary uses a domain no real item has (C6); apk version pinned (D3); the login throttle result is recorded by C6; moving deferred text out of `spec.md` rejected (the owner asked for a Deferred section in the spec; FR numbers skip because they keep the original design's numbers) |

## Engineer briefs (ordered)

Common constraints for every brief: no cargo, docker or builds on the agent VM (CI proves it); never write, print or set a secret value; no agent runs `bws` or `bw`; `git add` with explicit paths; tests first and failing before the code; membership asserts, never counts, for `FAULTS`; every new public line, status text or problem line passes the 013 hostile-list test and names entries as `entry N`; `redact.rs`, `watch.rs`, `log.rs` and every new file except `vault.rs` must not name the vendor (`tests/no_vendor.rs`); work on a branch from current `main`; no test reads a file outside `rust-ci-runner/`.

Dropped IDs T016, T023 and T024 (from the earlier two-release split) are not built.

Parallelism: T001 first and alone. Then T002 to T008, T030, T036, T038 in parallel (one file each). Code: T010, T012, T034, T020 in parallel; then T011, T013, T022, T037; then T014, T039; then T015, T031, T032, T033; T040 after T015; T017 closes the code. Release T018 to T019, then T021, T035, T025; T026 last.

- **T001 Skeleton.** Modules and empty test files compile (`schedule`, `ledger`, `vault`, `protection` and the ten test files); `trait Claims` and its types declared; no dependency change.
- **T002 Schedule tests (FR-001).** `schedule_tests.rs`: regex table, `offset` rules, `due` at slot boundaries, `1d` with `15m` is 00:15 UTC, `7d` is Thursday, `stamp` format.
- **T003 Pipeline tests (FR-001, FR-042, FR-080, FR-081, FR-087).** `pipeline_schedule_tests.rs`: every refusal and the selection table (push, scheduled, `ci`, `ci --step`, `local`), a marked step without `[schedule]` accepted, `[schedule]` without a marked step refused, vault entry validation, `results` limits, `docker = true` combinations.
- **T004 Ledger tests (FR-003, FR-063, FR-064, FR-078, FR-079, FR-089).** `ledger_tests.rs` over `FakeReleases` and `ledger_http_tests.rs` (tiny_http): grammar, 200-byte bound, canary search over every tag, name, body and request path, stale boundaries (3599/3600, 120/121, epoch earlier than the slot), `decide`, two racing creates, timeout then lookup, other 4xx, patch retries and pause, sweep keeps 4 and never the current slot (`x` versus `x/y`), `per_page=100`, expiry header, fixed host and no redirects.
- **T005 Plan tests (FR-002, FR-065, FR-068, FR-086).** `plan_schedule_tests.rs`, `plan_hardening_tests.rs`: ten-tick walk, never-ran, unchanged sha, `prev == sha` marker, a 012 retry whose `prev` equals the sha is never a scheduled row and no push row has equal shas, no `pending`, push wins, entry without `id`, file without `[schedule]` never scheduled, ledger fault keeps push rows, blob cap and shared sha, backoff, stale `-0` then `-1`, stale `-1` posts one `error`, `secrets_ok` table, a 404 for the tag is "no claim", gate answers.
- **T006 Job tests (FR-004, FR-034, FR-035, FR-061, FR-066, FR-067, FR-070, FR-072 to FR-074, FR-087 to FR-089).** `job_schedule_tests.rs`, `job_tests.rs`: prepare names table; a prepare-mode run with `--prev` equal to `--sha` lists the schedule token and one without lists none; intake removes the variables; canaries for all six keys over every sink; status routing (cancel, refuse, prepare failure leave the push context unchanged); the D5 order, a taken slot ends before any vault call; pre-claim errors with each word; pre-pull failure leaves the slot due; the expiry line; the 10-minute cap; the `results` status description; `ci` and `local` skip marked steps with no vault or secret read.
- **T007 Keys, watch, log tests (FR-034, FR-037, FR-086).** `store_tests.rs`, `watch_tests.rs`, `secret_names_tests.rs`, `log.rs`: each of the six names refused in a watch `secrets` list, a pipeline `secrets` list and a vault `env`; `accept_unprotected_main` literal `true` only; `FAULTS` contains the three new lines; closed grammar.
- **T008 Vault tests (FR-042 to FR-047, FR-056, FR-076, SC-007).** `vault_tests.rs` with a fake `bw-list` script printing a list or exiting 11 to 15: the argument and environment contract (org and collection as arguments, credentials in the child environment only, never argv), `docker run` argv for the tick path, exit-code to reason map, match table with the hostile URI table, two matches take the lowest id in any input order and write the warning, missing or empty field, short line, NUL, malformed JSON holding a canary leaves no trace in any sink, `::add-mask::` lines escaped, missing or unpinned `FACTORY_CI_RUNNER_IMAGE` ends `vault unavailable`, step environment holds only declared names.
- **T010 `schedule.rs` (FR-001).** Implement `parse`, `due`, `stamp`; after T002.
- **T011 `pipeline.rs` (FR-001, FR-042, FR-080, FR-081, FR-087).** Fields, validation, `for_push`, `for_schedule(name)`, helpers; update every `load_pipeline` caller for the run kind; after T003, T010.
- **T012 Keys and log (FR-034, FR-037).** Constants, `store_allowed`, `FAULTS`; after T007.
- **T013 `ledger.rs` (FR-003, FR-063, FR-064, FR-078, FR-079, FR-089).** Implement D1; `FakeReleases` in `fake.rs`; the token only in the `Authorization` header of `api.github.com` calls; after T004.
- **T014 Plan and API (FR-002, FR-065, FR-068, FR-086).** `Api::file`, `Api::release`, `Api::rules`, `TreeEntry.sha`, `Date` parse in `util.rs`, plan logic of D7; after T005, T010, T013, T037.
- **T015 Job (FR-003, FR-004, FR-066 to FR-074, FR-081, FR-087 to FR-089).** Prepare names, intake, the D5 flow with the vault, pre-pull, results description, status routing, deadline, `ci` and `local` skip marked steps; no merge-gate call in the job; after T006, T011 to T014, T022, T039.
- **T017 Version 0.7.0 and groups (FR-038).** `Cargo.toml`, `Cargo.lock` root entry, process groups in `rust-ci-runner/.factory-ci.toml`; `git diff --stat origin/main -- .github` lists exactly four workflow files: `factory-ci-tick.yml`, `factory-monorepo-ci.yml`, `factory-ci-selftest.yml` and `rust-ci-runner-release.yml` (the last two gained a `cp bw-list.sh` line); run the frozen `test-factory-monorepo-ci.sh`, the lint and the shell tests before the pull request; after T015, T020, T031, T032, T033, T034, T037, T039, T040.
- **T018 Pin and tag (FR-038).** Record the 0.6.0 digest in the pull request, pin it, tag `rust-ci-runner-v0.7.0` on the green `main` commit (after the `factory-monorepo-ci` dispatch for `rust-ci-runner`), read the new digest, `docker pull` check; owner or approved agent.
- **T019 Watch and clear (FR-038).** Pin the new digest, watch two ticks (`fail_tick=0`, same statuses, no scheduled row, no new public line), clear the variable; rollback sets the recorded digest, never empty; after T018.
- **T020 Tick env line (FR-039, FR-075).** Add `FACTORY_CI_RUNNER_IMAGE: ${{ needs.plan.outputs.image }}` to the `job` step `env:` of the `run` job in `.github/workflows/factory-ci-tick.yml`; run the lint and the shell tests; if a frozen test pins that list, stop and amend the plan to the fallback (an `install bw` step).
- **T021 Owner actions and canaries (spec Assumptions, FR-040).** Owner actions 1 to 8; canaries C8 first, then C1 to C7, C9, C10; scratch project, claims deleted after with `--cleanup-tag`; after T019.
- **T022 `vault.rs` (FR-042 to FR-047, FR-056, FR-076).** Implement D3 and allow `bw` in `tests/no_vendor.rs`; after T008.
- **T025 First real runs (SC-001, SC-010).** Quickstart section 5 in order; owner or approved agent; after T021, T035.
- **T026 Docs (last, FR-041).** `README.md`, `rust-ci-runner/README.md`, `gh repo edit` description as listed in FR-041; stop-slop applies.
- **T030 Manual-run tests (FR-082, FR-083, SC-012).** `ci_manual_tests.rs`: `--step` parse (empty means none; valid name; over 64 characters), the gate table (private repo, ref `main`, literal `secret_branches`, marked step, gate passes: runs; other ref, a pull-request-style ref, a fork-style ref, unmarked or unknown name, non-private repo, `["main", "dev"]`, gate fails: all refused with the right line), a marked step in a project with no `[schedule]` runs, run set is the step and its needs, no ledger or status call and no schedule token read, one `manual run` line with no names, vault read through `bw-list` in the manual container, output dark except `results`, plain `ci` skips marked steps, `local --step` on a marked vault step ends `vault unavailable`.
- **T031 `ci --step` (FR-005, FR-082, FR-083, FR-037, FR-086).** In `ci.rs`: `Args.step` (empty is none), the gate, the refusal of any ref except `main`, `for_schedule(NAME)`, vault intake and read, `manual run` line, no claim, no status; `step not allowed` and `main not protected` in `FAULTS`; after T030, T011, T012, T022, T037.
- **T032 Workflow input (FR-039, FR-083).** In `factory-monorepo-ci.yml` add input `step` (default empty), add it to the concurrency group, `STEP: ${{ inputs.step }}` in `env:`, `--step "$STEP"` always double-quoted on the `ci` argument list, `REF: ${{ inputs.ref }}` unchanged, the authorization-boundary sentence in the first comment. Run `.github/scripts/test-factory-monorepo-ci.sh`, the lint and the shell tests before the pull request; `git diff --stat` for this file only. Parallel with T031.
- **T033 Manual vault intake (FR-044 to FR-047, FR-082, FR-083).** The five `<repo>/FACTORY_CI_VAULT_*` names join the allowed names of the one `bws` call of `ci` for a `--step` run of a marked vault step; `Held::take`; redactor first; extend `ci_manual_tests.rs`; after T022, T031.
- **T034 Image (FR-084).** `rust-ci-runner/bw-list.sh`, and in `rust-ci-runner/Dockerfile` `nodejs` at a pinned apk version, the pinned bundle with `ADD --checksum` (re-verify), the wrapper, `COPY bw-list.sh`, `RUN bw --version` on amd64; keep `USER 65532:65532` and `/rust-ci-runner`; record image size and pull time; confirm the release workflow's build context includes `bw-list.sh`.
- **T035 Supervised manual run (SC-012).** Quickstart section 6; owner or approved agent; after T019.
- **T036 Gate tests (FR-086).** `protection_tests.rs`: each missing rule, a 403, a 404, an unreadable answer, `accept_unprotected_main` wrong values (watch-file error) and `true` (warning), a plan walk with no row and `entry N: main not protected`, `ci --step` ending `main not protected` before any `bw-list` call; cite `data-model.md` `WatchEntry.accept_unprotected_main`.
- **T037 Gate code (FR-086).** `protection.rs`, `WatchEntry.accept_unprotected_main`, `Api::rules`, plan and `ci` wiring; after T036, T012.
- **T038 Results tests (FR-087).** `results_tests.rs`: the rows of contracts/factory-ci-toml.md "Step key results" and the overlap refusal.
- **T039 Results code (FR-087).** `Step.results` validation, the line filter in `engine.rs`, status description and Loki line in `job.rs`; after T038, T011.
- **T040 Alert rules (FR-085).** `rust-ci-runner/alerts/factory-ci.yaml` with the rules of FR-085. No Rust test; the check is quickstart section 7; after T015.

## Test plan (qa)

| Level | What | Where |
|---|---|---|
| Unit | schedule table; tag grammar; stale boundaries; `decide`; selection table; domain matcher; redaction of each key and its base64 forms; gate table; `results` rows | `schedule_tests`, `ledger_tests`, `pipeline_schedule_tests`, `vault_tests`, `protection_tests`, `results_tests` |
| Mock server | claim create, 422, lookup, patch, sweep over tiny_http; fixed host and no redirects | `ledger_http_tests` (own process group) |
| Integration | scheduled `job` against fakes, ten-tick plan walk, status routing, hostile-list test with the new lines, `ci --step` gate table, ref refusal | `job_schedule_tests` (own group), `plan_schedule_tests`, `ci_manual_tests`, 013's `plan_hostile_tests` |
| Frozen shell tests and lint | the two edited workflows | `.github/scripts/test-factory-monorepo-ci.sh`, `factory-ci-lint-workflow.sh`, `test-factory-ci-*.sh`, run by the engineer before the pull request and by the selftest |
| Shell check | alert strings in both files | quickstart section 7 |
| Canary | real repo: gate endpoint, parallel claim create, tag lookup with `/`, patch, `matching-refs`, `bw-list` in both paths, selection, results, refusals | quickstart section 4 |

## Failure-mode table

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| plan ledger read | 403, rate limit, 5xx, odd body | `ApiError` | no scheduled row for the repo, one problem line, push rows still planned | `plan_schedule_tests` |
| plan gate | rules unreadable, rule missing | `protection.rs` answer | no scheduled row, `entry N: main not protected`; override key runs with a warning | `protection_tests` |
| plan tag lookup | 404 for an existing claim (routing) | `schedule silent exit` count | row each tick, job ends silently on 422 | `ledger_http_tests`, C3 |
| plan pipeline read | file refused or `[schedule]` bad | `pipeline::parse` | problem line, one `error` status, no row | `plan_schedule_tests` |
| job intake | token or vault key missing | `take` check | status reason, `error` on schedule context, `schedule pre-claim error`, backoff | `job_schedule_tests` |
| pre-pull | registry outage | pull exit code | pre-claim error (`pipeline`), slot stays due | `job_schedule_tests` |
| vault read | container start fails, `bw-list` exit 11 to 15, no match, empty field | exit code, match | `vault unavailable` with a closed reason, no container, pre-claim backoff | `vault_tests` |
| results | undeclared line, near-miss, declared string equal to a secret | line filter, overlap check | undeclared lines stay dark; overlap ends the row before the claim | `results_tests` |
| claim create | 422, timeout, 5xx, other 4xx | status code | 422 lookup and compare, lost is silent; timeout lookup then retry once; other 4xx `schedule claim failed`, slot stays due | `ledger_tests` |
| pipeline run | step fails, 10-minute cap | outcome | body `f`, status by the flip rule | `job_schedule_tests` |
| body PATCH | fails 3 times | status code | `claim finish failed`, stale rule repeats the slot once after 1 h | `ledger_tests` |
| sweep | list or delete fails | status code | `claim sweep failed`, outcome unchanged | `ledger_tests` |
| status post | 422 cap, fallback path | status code, push context read | 422 ignored; `error` routed by D6 | `job_schedule_tests` |
| cancel or timeout of the job | no handler | claim stays `r` | stale after 3600 s, one retry | `ledger_tests` |
| manual `ci --step` | ref not `main`, not private, no literal `secret_branches`, gate fails, name unknown or unmarked | checks in `ci.rs` | `step not allowed` or `main not protected` before any `bw-list` call or container | `ci_manual_tests` |
| tick env line | a frozen test pins the step's env list | the shell tests | stop; fallback `install bw` step per plan | T020 |

## Pre-mortem (assume it shipped and broke)

1. **The Lucky Pot step ran on every push to `main`.** Cause: a marked step not skipped on push rows. Prevented by `for_push()` in every `load_pipeline` caller and the selection table test, `ci` and `local` included.
2. **The slot ran twice a day.** Cause: the tag lookup misses the claim (slash routing) or `plan` and `job` compute `due` from different clocks, or two creates are not serialized by GitHub. Prevented by the 422 as the only authority, `due` from the `Date` header in both, the 2 s skew test, canaries C2 (parallel creates) and C3.
3. **The vault picked the wrong item.** Cause: two items for one domain or a subdomain with a lower id. Prevented by the fixed id order, the count warning and alert, the README rule of one item per domain.
4. **A secret reached a log, tag or status.** Cause: a new `format!` quoting a domain, item or key, or an error text from `bw-list`. Prevented by the 013 hostile-list test extended with all six canaries, closed reasons, `::add-mask::`, tag grammar tests.
5. **The tick stopped planning other repos.** Cause: a ledger fault or the extra rules call slowed or failed the plan job. Prevented by the ledger-fault rule (push rows still plan), the 30 s limit, at most one rules call per repo per tick, the two-tick watch and the one-command rollback.
6. **A manual dispatch ran a secret step off the gate.** Cause: a ref other than `main`, an unmarked name or a non-private repo accepted. Prevented by the gate table of T030 (every refusal before a `bw-list` call), the runner as the single ref enforcement point, the write-access boundary of `workflow_dispatch`, the job's `main` guard.
7. **An unreviewed commit reached the vault.** Cause: `main` unprotected and the gate bypassed by the key, or a bypass actor the runner cannot see. Prevented by the gate, `CODEOWNERS`, no agent merge rights, the empty bypass list owner action, and the `main unprotected accepted` warning and alert.
8. **A rollback broke the whole project.** Cause: `[schedule]`, `schedule = true`, `results`, `vault` or `accept_unprotected_main` still present when 0.6.0 was pinned. Prevented by the rollback order in quickstart section 8.

## Invariants (qa turns into property tests)

- I1 For any `now`, `every`, `offset` in range, `due(now) <= now`, `now - due < every`, and `due = offset (mod every)`.
- I2 `tag(project, slot, n)` always matches the grammar and is at most 200 bytes, or returns an error; no input containing a secret-shaped canary appears in the output.
- I3 For any set of bodies, at most one of two concurrent `claim` calls for one `(project, slot, n)` returns "claimed".
- I4 `stale` is monotonic in `Date`: once stale, stale for every later `Date`; a body whose epoch is earlier than the slot is stale.
- I5 `for_push` and `for_schedule` never both contain a marked step, and `for_schedule` is closed under `depends_on`.
- I6 A push row never has `prev_sha == sha`; a scheduled row always does.
- I7 After `sweep`, the project has at most 4 claim tags, and the claim just finished is among them.
- I8 For any URI string, `matches(domain, uri)` is true only if the scheme is `https`, the authority has no userinfo and the host equals the domain or ends with `.` plus the domain.
- I9 For any vault item list, the chosen item is the minimum id among matches, and the result is the same for any input order.
- I10 No output sink holds any of the six key values or their base64 forms.
- I11 For any rules answer, `main_protected` is true only if all three rules are present; any error gives false; `accept_unprotected_main` is the only override.
- I12 For any step output, the shipped lines are exactly those equal to a declared `results` string.
- I13 For any `bw-list` failure, no sink holds text derived from its output; the reason is one of the closed list.
- I14 The scheduled job never starts a `bw-list` call before the read-only claim lookup has found the slot free.
- I15 For any ref other than `main` and any non-empty step, `ci` ends `step not allowed` before any `bw-list` call.

## Edge-case checklist answers (feiyi-edge-cases)

- Inputs: empty, huge, unicode, wrong type. `every`/`offset` regex-bound; a 64 KiB blob limit and 40 reads per tick; vault entries limited 20/50; domain grammar ASCII only (IDN as `xn--`); item JSON parsed into `Value`, non-login items ignored; a body that is not the label grammar is stale; an empty `--step` is no step; `results` bounded 8 by 80.
- State: first run (no claim: due), repeat (claim exists: skip), partial write (create timed out: lookup decides), stale data (3600 s rule), deleted branch (claims stay, at most 4), marked step without `[schedule]` (never scheduled).
- Timing: slot boundary and 2 s skew; server `Date`, not the runner clock; ticks serial; 10-minute cap and 45-minute job limit; rate-limit pause at most 120 s; pull outside the cap.
- Concurrency: two jobs for one slot (422); tick rerun and manual dispatch of the tick (422); plan racing push (push wins); a manual run and a scheduled run may overlap (no lock, supervised).
- Resources: calls per tick bounded (2 lookups per project, 1 rules call per repo, 40 blobs); 4 claims per project; image layer +70 to 90 MB per `run` item; a step with secrets ships no output.
- Permissions: token scoped to one repo, contents write; `FACTORY_CI_TOKEN` stays read-only; only `main` of the literal-gated entry; manual run limited to write access on the infra repo.
- Failure: every external call has a limit, one retry and a defined status; the wipe is inside the container; sweep never fails a run.
- Security: see the assessment; names carry no secret; domain match hardened; the gate; errors closed.
- UI states: none; the surface is fixed status texts, `results` lines and the closed stderr grammar.

## Rollout and rollback

1. Merge the code (T001 to T017, T020, T022, T030 to T034, T036 to T040) with the CI green and the frozen shell tests and lint run beforehand; dispatch `factory-monorepo-ci` for `rust-ci-runner`; green before the tag.
2. Pin-first release (quickstart section 2): record the 0.6.0 digest, pin it, tag 0.7.0, pin the new digest, watch two ticks, clear the pin. One rollback: the recorded digest, never empty.
3. Owner actions 1 to 8; canaries (C8 first).
4. Add `[schedule]`, the marked step, `results` and `vault` to the Lucky Pot project; test the script with the vault out of the loop, the supervised manual run, then the schedule.
Fastest stop with no deploy: remove `secret_branches` from the watch entry in Bitwarden. Full rollback in this order: revert the project toml keys, remove `accept_unprotected_main`, pin the recorded digest, revert the workflow edits and the Rust commits. Claims stay as releases and tags; delete by hand with `gh release delete <tag> --cleanup-tag --yes`.

## Open risks

- R27 and R28: the `bw` flags (inside `bw-list`) and the slash-tag lookup are unproven by an agent; canaries C6, C2 and C3 decide. Fallback for R28 is in the quickstart.
- The `bw` bundle pin and the Node bundle on Alpine are unverified; T034 re-verifies, C6 proves. Fallback: the VM `install bw` step.
- R1 residual: the token can push unprotected branches; without rulesets the gate rests on the override.
- R13: first-found by id can pick a subdomain item; warned, not refused.
- R25: every `run` item pulls the larger image.
- Cancel and timeout are not handled in code; a cancel can repeat a slot once after an hour.
- A manual run and a scheduled run can overlap (R30).
- Open item for qa: whether `image_tests::the_real_hello_static_passes` passes in the `rust-ci-runner` pipeline.
- The tick env line may be rejected by a frozen shell test (T020 checks).
- Rejected on purpose: an explicit row `kind`, refusing multiple domain matches, a 30-day token, a results file, a bypass check, a job-side gate re-check, a lock between manual and scheduled runs.

## Complexity Tracking

| Addition | Why | Simpler option rejected |
|---|---|---|
| `ledger.rs` with an HTTP client | the claim needs an atomic create with the write token; `Api` is read-only plus statuses | reuse `HttpApi` with the clone token: it must stay read-only |
| `vault.rs` and `bw-list.sh` | the owner asked for the vault read; the sequence must run in one process with a wiped data directory | `bws` cannot read Password Manager items; a VM install per row costs 190 MB each |
| `protection.rs` | one rules call keeps unreviewed code off the vault | a docs-only rule (no enforcement) |
| two small workflow edits | the runner needs the image reference on the tick; the owner wants a manual step input | none without them |
| no new crate | `ureq`, `serde_json` and std cover everything | `ring` for a hash (no longer needed), `libc` for signals (handler dropped) |
