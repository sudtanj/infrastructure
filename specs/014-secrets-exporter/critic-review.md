# Critic review: 014 secrets exporter plan

Reviewed at HEAD 980c858: spec, plan, tasks, research, data-model, contracts, quickstart, both reviews, the runner code it touches (`store.rs`, `ci.rs`, `watch.rs`, `pipeline.rs`), `.github/workflows/`, the lint and selftest wiring, and 013 (merged).

Verdict on the open question: put exported values in the project pipelines read (option a). A separate project defeats the owner's purpose. Details in B1 and B2.

## BLOCKERS

### B1. Exported values are not usable by a pipeline without a second, manual Bitwarden edit

The runner looks up only shared `NAME` keys, and only for names the watch entry lists. `ci.rs` calls `p.unlisted(&a.allowed)` and fails with "step secret not allowed" (the log fault `step secret not allowed`). `store::parse_list_with` keeps only rows whose key is in `allowed`. Secrets also need `secret_branches` on the entry. `FACTORY_CI_REPOS` lives in Bitwarden, so adding the name to the entry's `secrets` is a Bitwarden UI edit.

Consequences:
- The spec never says that every new name needs this edit. Neither plan nor quickstart lists it.
- SC-001 ("no Bitwarden UI session") is false for new names. It holds only for rotating a name that is already listed.
- The exporter reads the resolved entry already (`WatchEntry.secrets`). It can compare each mapped name with it.

Fix:
1. Add a quickstart step: list the name in the entry's `secrets` and set `secret_branches`.
2. Add a check in T009: a mapped name not in the entry's `secrets` gives `slot NN: not allowed`, counted failed, so a green export cannot give a pipeline that still errors. This is about 5 lines plus one test.
3. Reword SC-001 to "rotation needs no UI; a new name needs one watch-list edit".

### B2. Target-project decision (D15, R10) is left open and drives three owner tasks

Pipelines read `FACTORY_CI_BWS_PROJECT`, or `FACTORY_CI_BWS_PROJECT_DOCKER` for `allow_docker` entries, and nothing else (`rust-ci-runner/README.md` "Secrets"). A separate export project is invisible to every pipeline. The feature then writes values nobody can read, so it does not meet the purpose "so CI pipelines can then use them". Option (b) is only a throwaway test target.

Free-plan arithmetic makes (b) worse: 3 projects and 3 machine accounts, 2 of each in use. (b) needs both spare slots (third project, third account). (a) needs one (third account).

Recommendation: (a). The target is the existing `FACTORY_CI_BWS_PROJECT`.
- Delete `FACTORY_CI_BWS_PROJECT_EXPORT`, the second `valid_project` check, the `-e` entry for it, the lint mention, and the "both cases" text in plan D15, R10, quickstart steps 1 and 6, spec Owner actions 5, T001 and T017.
- Dry runs and the throwaway write use the pipeline project with a throwaway name. The backup stays.
- Blast radius of the write token: it can overwrite every key in the project. The exporter refuses `FACTORY_CI*` names, and the Environment is `main`-only with a reviewer and a 30 day token. The read token already reads `FACTORY_CI_TOKEN`. Accept this and say so in T5.
- Open point for the owner: if the source entry has `allow_docker`, its pipelines read the docker project, so one target cannot serve both. State that limit in the README. Do not add a second write token.

### B3. Stale 013 gate: the plan blocks on something already done

013 is on `origin/main` (38b4db9 is in 014's history, and `origin/main` is an ancestor of HEAD). Plan and tasks still say "stacked on 013", "merge only after 013", "rebase when 013 merges", R5, and mark T007 to T010 and T013 `[013]`.

Fix: delete the gate, the rebase step in Rollout step 2, R5 and the `[013]` marks. The Assumption "Feature 013 is merged" becomes a fact.

### B4. Folder validation has no test

FR-005 is mapped to T008 and T010 in the Coverage table. Neither task lists a `folder` case: T008 covers `Source::parse` only, and the T010 `cli.rs` cases are no flag, repeated flag, `--entry 0` and `--entry 101`.

`folder` is attacker-shaped text that reaches a path join. Add cases for `..`, `/abs`, `a/b`, empty, newline and a leading `-` in T010 or T008, plus a test that a bad folder fails before any `bws` call.

## SHOULD-FIX

1. Main ruleset vs landing practice. T016 requires "pull request, code-owner review" on `main`. `factory-ci-selftest.yml` records that pull requests return 403 here and landings are direct pushes. Confirm the ruleset can be satisfied before it becomes a gate for the first run. A ruleset that blocks the owner's own merge stalls the feature.
2. Dry run uses the write token. FR-024 makes the list call with the write token. Only creates and edits need it, but unchanged detection needs the values, so the write token is required anyway. Keep it, and drop the "dry run is safer" implication in the docs.
3. Values under 8 characters per line are refused (`usable_secret`; the reader's own `usable` accepts 4). A short PIN or test password cannot be exported. Say so in the README so it is not mistaken for a bug.
4. Single-line values pasted with a trailing newline are `refused`, with no reason distinct from other refusals. The owner will not know why. Add one hint line to the README (check for a trailing newline).
5. The `help | grep export-secrets` preflight in step 1 and the digest resolution are only needed because `:latest` can lag a tag. They are cheap (the tick pattern exists), but the plan should state that without them an old image just fails `bad arguments`. Both tokens are already in that container's environment, same as any `:latest` run.
6. Selftest paths: `.github/workflows/factory-ci*.yml` matches `factory-ci-export.yml`, so the selftest runs for the new file. Good. Note in T013 that `tests/repo_files.rs`-style tests need the whole checkout (the `list` job has it).
7. Docs size: spec 34 KB, plan 43 KB, devops and security reviews 28 KB, for about 500 lines of Rust and one YAML file. Fold the review answers into one short table and stop duplicating them in spec Threat notes, plan Failure modes and Open risks.

## CUTS (YAGNI)

The owner asked for: names in the toml, a manual workflow, source repo picked per run from the watch list, upsert into Bitwarden, `:latest`. Everything below adds code or owner steps beyond that.

1. Typed `owner/name` form of `source`. The owner chose "from the watch list", and the entry number does that. The name form brings `Source::Repo`, a bash regex branch, `--repo`, the FR-004 matrix, the public-leak threat note (T1/L5) and README text. Keep entry number only (1 to 100). Spec Clarification 2 asked for `owner/name`, so tell the owner; the number form was already the recommended one.
2. Deadline, circuit breaker and clock seam (FR-028, Run state, I1 after deadline). The job has `timeout-minutes: 10`, and upsert is idempotent: a rerun finishes the rest. Drop `start`, `consecutive_failures`, `stopped`, and the three "stop" paths and their tests. The count invariant then holds on normal paths only.
3. Retries (FR-026 retry half, FR-027, I6, the pause seam). A failed write counts failed and the owner reruns the workflow. This removes create-retry-after-fresh-list, `WriteError` retry logic and the 0-pause test seam. Keep the 30 s cap and the 401/403 message.
4. Workflow lint (T012) from 13 checks to about 6: one trigger; `secrets` only as the 52 allowed names and no `toJSON(secrets`; `environment` and `main` guard; no `docker.sock`, artifact, cache or `set -x`; exactly two steps with secrets in the last. Drop the mutation self-test (check 13), the print-command list (check 9), `pipefail`/`always()`/`continue-on-error`/`run-name` bans, and the per-flag `docker run` check (11). The container flags are visible in one file and reviewed by code-owner.
5. Unrelated README fix in T017 (the stale "make the GHCR package public" line). Not part of this feature. Move it out.
6. `FACTORY_CI_BWS_PROJECT_EXPORT` (see B2), and the "(b)" branches of every doc.
7. Keep, not cut: `FACTORY_CI_EXPORT_SLOTS`. It is only needed if more than one watched repo can have writers other than the owner. State that condition in D13. If the owner has one source repo, cut it with `Allowance`, its parser and tests, and the entry-reorder risk R12.

## What is covered and what is not

Spec requirements with no task or test:
- FR-005 folder cases (B4).
- SC-001 and SC-004 are owner measurements only. Fine, but SC-004 disappears with cut 2.
- FR-035's behavioural half ("old image refused") is only a string check in T012. Acceptable.

Tasks with no requirement:
- T014 (constitution), T015 (version), T016 (protections) trace to research R-9, R-8 and security S2, not to an FR. Keep, and add them to the Coverage list.
- T017's stale README fix (cut 5).

## Likeliest production failures

1. Run is green, pipeline errors with "step secret not allowed": the name was not added to the entry's `secrets` (B1).
2. Values land in a project pipelines do not read (B2), or in the default project for an `allow_docker` repo that reads the docker project.
3. A stale GitHub value silently replaces a newer Bitwarden one (always upsert, no history). The plan has the backup and dry run. A dry run only shows counts, so the owner cannot tell which name changed. Accept, and say so.

## Unstated assumptions

- `bws secret create KEY VALUE PROJECT` and `edit --value=` argv shapes match the pinned `bws` (plan says confirm by reading source; not run).
- Bitwarden keys allow the chosen names and duplicates exist per project only (one `project_id` per secret, "not verified live").
- `jq` on `ubuntu-24.04` (R14), and GitHub masks every line of a multi-line slot value in the step header (R13).
- Required reviewer works on this public repo's Environment and the owner may approve their own run (self-review not blocked).
- Bitwarden value limit 25,000 characters (SDK figure only).

## Checked, no further blockers

Trigger and `main` guard, no `toJSON(secrets)`, argv and stdin handling of values, token-per-call, redaction, module split (`no_vendor.rs`), strict parser (`deny_unknown_fields`), `[export]` not affecting `run`, selftest `paths:` coverage, version and tag coupling to the release workflow.
