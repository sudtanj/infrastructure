# Research: Secrets exporter

Read on 2026-11-29 from the branch tree (013 included). Nothing was run.

## R-1 Where the watch list, owner rule and clone code live

- Decision: reuse `store::fetch_json`, `store::watch_text`, `watch::parse_lenient`, `watch::keep_owner`, `ci::identity`, `ci::fetch_ref`, `job::project_dir`, `pipeline::read_file`.
- Rationale: all exist on this branch (013 tip `38b4db9` is an ancestor). `ci.rs` `job()` runs the same chain for `--entry`.
- Alternatives: extract a shared `resolve` function from `ci.rs`. Rejected: three repeated lines cost less than refactoring a function with 3,450 lines of tests.
- Gap found: the spec's Assumptions say the default branch comes from the call `ci` already makes. `identity` reads the body but keeps only `id`. T007 returns `default_branch` too.

## R-2 The strict parser and "no steps defined"

- `pipeline.rs` `File` has `deny_unknown_fields`; `validate()` pushes `no steps defined` when the map is empty. An export-only file therefore fails `parse`. Decision D2: `parse_export` parses `File` and skips `validate()`.

## R-3 Name rule

- `valid_secret_name` allows lowercase and refuses a leading digit, plus reserved names and prefixes (`BWS_`, `BW_`, `GITHUB_`, `GH_`, `ACTIONS_`, `RUNNER_`, `FACTORY_CI`, `BITWARDEN`, `DOCKER_`, `GIT_`, `PATH`, a `_PROXY` suffix). The owner's extra rule `^[A-Z_][A-Z0-9_]{0,127}$` adds upper case only and the 128-character cap. One function, `valid_export_name`, checks both. In revision 2 it checks the values of the `[export]` slot map; the keys are the slots `EXPORT_01`..`EXPORT_50`.

## R-4 `bws` write syntax (T4)

- The spec read `crates/bws/src/cli.rs` of `bitwarden/sdk-sm`: `secret create` and `secret edit` take the value as an argument; no stdin, file or env option. Not run here.
- Leading-dash values: clap reads an unquoted `-x` positional as an option. `--value=<VALUE>` for edit and `--` before the positionals for create avoid it. The engineer confirms the shapes in the pinned version's source (reading only).
- SDK crate, REST with hand-written crypto, `hidepid`, argv rewriting: rejected in plan D3.

## R-5 Logging

- `Log::fault` prints only texts in `FAULTS` (or two keyed rules). `Log::event` prints only what `public_form` accepts in public mode. The spec's `Log::emit` does not exist; the plan uses these two.
- There is no log store shipper here: the export has no Loki line. Detail from git and the API is dropped.

## R-6 Retry window

- `FACTORY_CI_FETCH_WINDOW` is a tick shell setting (013). The runner's `store::fetch_json` tries twice. Decision D6.

## R-7 Delivery of the JSON

- A step environment value is limited by the OS (one string, about 128 KiB). Stdin has no such limit, but the step still has to start. Decision D4 uses stdin to keep the JSON out of the container environment.

## R-8 Release coupling

- `rust-ci-runner-release.yml` refuses a tag that differs from the version in `Cargo.toml`. `latest` moves only after the smoke test. A new subcommand therefore needs a version bump and a tag before the workflow can use it.

## R-9 Constitution

- Principle II says a manual workflow "may hold only the Bitwarden access token". The export Environment holds more. Amendment T014 (MINOR, 1.3.0).

## R-10 Shell test versus Rust test

- The brief forbids touching `.github/scripts/*.sh`. FR-033's "shell test" becomes `tests/export_workflow.rs`, run in the selftest `list` job. Decision D11.

## R-11 Revision 2 (owner decisions, reviews)

- `toJSON(secrets)` is gone: GitHub prints a step's evaluated `env:` block in the public log, so the JSON keys (every secret name) would show. Fifty explicit `EXPORT_NN` env entries and a `jq` filter on the slot names replace it. `jq` is on the hosted `ubuntu-24.04` image (assumed, not run).
- `store::usable_secret` already refuses control characters, surrounding whitespace, over 32 KiB and lines under 8 characters; the exporter calls it so the two cannot drift. It is private today and becomes `pub(crate)` (T005).
- The tick pattern for the image (`docker pull -q`, `docker image inspect`, digest regex) is reused in step 1 with a `help | grep export-secrets` check (devops should-fix 2).
- Pipelines read `FACTORY_CI_BWS_PROJECT` (or the docker project) only (`rust-ci-runner/README.md`, "Secrets"), so a separate export project is invisible to them. Plan D15 and R10.
- Free plan: 3 machine accounts and 3 projects; two of each are in use (`rust-ci-runner/README.md`).
