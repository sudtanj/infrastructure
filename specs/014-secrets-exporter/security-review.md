# Security review: 014 secrets exporter (plan commit 1ce92bb)

Threat model of the plan. Read: spec, plan, tasks, research, data model, contracts, quickstart; `rust-ci-runner/src` (`pipeline.rs`, `ci.rs`, `log.rs`, `store.rs`, `projects.rs`, `job.rs`); the five workflows; the selftest and lint scripts. Nothing was run. No `bws` or `bw` call, no secret read. The `bws` behaviour below comes from reading `bitwarden/sdk-sm` `crates/bws/src/command/secret.rs` on 2026-11-29.

Summary: the design is sound on argv, stdin, name filtering and fork exposure. Two issues need a decision or a change before implement: the public step header prints the key of every secret in scope, and an upsert can silently replace a working Bitwarden secret with an unusable or stale one.

## Trust boundaries

1. Dispatcher (anyone with write access to the public repo) to the workflow inputs `source`, `folder`, `dry_run`.
2. The public run page and logs (world-readable) to everything the runner and GitHub print.
3. Private repo writer (chooses `[export] secrets` and, via the default branch, which Environment names leave GitHub).
4. The `factory-ci-export` Environment (values, read token, write token) to the container.
5. The container (`:latest` image) to Bitwarden.
6. Whoever can merge to `main` of the public repo (workflow YAML, runner source, image build).

## Blockers

### B1. The public step header lists the name of every secret in scope

- Where: `contracts/export-workflow.md` step 2, `env: SECRETS_JSON: ${{ toJSON(secrets) }}`.
- Why: GitHub prints a `run` step's `env:` block, evaluated, at the top of the step log. Masking replaces secret values with `***` but leaves the JSON keys. The public log then shows `{"BWS_ACCESS_TOKEN":"***","BWS_ACCESS_TOKEN_EXPORT":"***","NAME_ONE":"***",...}`: the name of every Environment, repository and organization secret. This breaks spec T8 and FR-029 ("no output holds a name") and Principle III. The same header prints `SOURCE`, `FOLDER` and `DRY_RUN` (already accepted in spec T1). The runner's closed grammar cannot help: the leak happens before the container starts. Values stay masked as long as GitHub's masker covers the JSON-escaped form; the plan relies on that without a check.
- Not reproduced (no workflow dispatch allowed). Reproduce in a throwaway public repo with fake secrets, one containing `"` and `\`: run a step with `env: X: ${{ toJSON(secrets) }}` and read the header.
- Severity: high for names, unknown for values until the throwaway run.
- Fix, pick one and write it into the spec:
  a. Accept and disclose: names of Environment secrets are public. Keep the Environment to exportable values only, no repo or org secrets, only non-sensitive names. Change T8, FR-029 and the constitution bullet (T014) to say "values", not "names", and record the owner's sign-off.
  b. Opaque slots (keeps names private): Environment secrets `EXPORT_01` to `EXPORT_50`, passed as 50 explicit `env:` entries; position P of `[export] secrets` reads slot P. No `toJSON(secrets)`, so the repo-wide secret list never exists. Costs a mapping step for the owner.
- Either way, run the throwaway-repo check once, with values holding `"`, `\`, a newline and a 4-character value, before the first real run.

### B2. An upsert can replace a working Bitwarden secret with an unusable or stale one

- Where: spec FR-019 to FR-022, `data-model.md` flow (`1 row, value differs --> Edit`), plan D12, R3; `store.rs:176` `usable_secret`, `store.rs:128` `Held::take`.
- Why: the pipeline reads step secrets from the same project the exporter is expected to write (one `list`, exact key, exactly one row, `usable_secret`). The exporter's value rule is weaker than the reader's:
  - the reader refuses control characters (tab, ESC, lone `\r`), surrounding whitespace on a single line, anything over 32768 bytes, lines under 8 characters; the exporter accepts everything but NUL, lines of 4 or more, 25,000 characters;
  - a GitHub secret pasted with a trailing newline, or 4 to 7 characters long, passes export, overwrites a working Bitwarden value, and every pipeline step using that name then fails with `secret ...: unusable value`.
  Plan D12 and R3 record this as a known gap. It is destructive (no undo: Bitwarden Secrets Manager keeps no value history) so it should not stay open.
- A stale GitHub value also overwrites a newer rotation made in Bitwarden. The dry run shows `would update N` but not which names, and the real run needs no second confirmation.
- Fix:
  1. Reuse the reader's rule: make `store::usable_secret` `pub(crate)` and have `value_problem` call it. Delete D12 and R3. Keep the 25,000-character cap only if it is lower than the reader's.
  2. Create-only by default. Add a boolean input `overwrite` (default false). Without it, a key that exists with a different value counts as failed with a new public reason `exists`, and nothing is written. Add the input to the FR-033 check and to the closed grammar.
  3. Refuse a run where `FACTORY_CI_BWS_PROJECT_EXPORT` equals `FACTORY_CI_BWS_PROJECT` unless the owner sets a second variable on purpose, or document in the quickstart that they are the same project and that overwrite is therefore live for pipeline secrets. Pick one and test it.
  4. Quickstart: back up the target project (Bitwarden export) before the first `overwrite` run.
- Related, same code path, confirmed from `secret.rs`: `edit` keeps the existing key, note and one project (`project_id.or(old_secret.project_id)`). A secret linked to several projects loses all but the first on edit. Add a note to the quickstart.

## Should fix

### S1. Names are filtered by a denylist, so one repo's writer can pull another's secrets into Bitwarden

- Where: spec T3, plan Security assessment, `pipeline.rs:49` `valid_secret_name`.
- Why: anyone who can push the private repo's default branch picks which Environment names leave GitHub. The denylist blocks tokens (`BWS_`, `FACTORY_CI`, `GITHUB_`, `ACTIONS_`, `RUNNER_`, `BITWARDEN`, `BW_`, `GH_` and the rest) but a secret meant for watched repo B (for example `DOCKERHUB_TOKEN`, a valid name per `pipeline.rs:377`) can be exported by repo A's writer. Any watched repo can already read any key in the Bitwarden project through step `secrets`, so this gives repo A's writer access to a value that existed only in GitHub. It is also the route by which repo or org secrets with ordinary names would be exported.
- Fix: an allowlist the infra owner controls, not the source repo. A variable `FACTORY_CI_EXPORT_NAMES` (comma list, or a required prefix), intersected with the toml list; any name outside it refuses the whole list (`export list refused`). Two keys must now agree. Add a test and one line in `contracts/export-cli.md`.

### S2. Nothing verifies the Environment and `main` protections, and they are the real gate

- Who can trigger: anyone with write access can dispatch. Forks cannot (no PR trigger, spec T6 holds). The job `if:` and the Environment branch rule stop a dispatch from another branch.
- Gaps:
  - "Deployment branches: main only" is a manual setting. If it is missing, a collaborator pushes a branch with a copy of the workflow that prints the JSON and runs it. Repository-level and organization-level secrets are available to any branch regardless of the Environment, so they must stay empty (quickstart step 5 says so; make it a checked step).
  - Anyone who can merge to `main` can edit the workflow, the runner source, or the release tag and take every value and both tokens. `tests/export_workflow.rs` lives in the same pull request, so it does not stop that.
  - The plan says no required reviewer. A reviewer gate costs one click and stops a stolen low-privilege collaborator token from dispatching silently.
- Fix:
  1. Quickstart: after creating the Environment, read its settings back in the GitHub UI or API and confirm the deployment branch policy is custom with the single branch `main`; list repository and organization Actions secrets and confirm nothing the export should not carry.
  2. Add a ruleset on `main`: pull request required, force-push and deletion blocked, CODEOWNERS for `.github/workflows/`, `rust-ci-runner/`, `.specify/`. Add tag protection for `rust-ci-runner-v*`.
  3. Add required reviewers to the Environment (the owner; the run waits for approval).

### S3. The workflow runs `:latest` with both tokens and every value

- Where: `contracts/export-workflow.md` step 1. The standing choice (runner image defaults to `:latest`) is respected here; the lead decides.
- Why: whoever can push `ghcr.io/<owner>/rust-ci-runner:latest` (the release workflow, a tag creator, a package admin) receives the write token, the read token and all values on the next dispatch. For `ci` that image only gets the read token and no values.
- Fix: for this workflow only, require `RUNNER_IMAGE_DIGEST` (fail if empty), or accept `:latest` with S2 item 2 (tag protection) as the compensating control and write the decision in the plan's Security assessment.

### S4. Container hardening gaps (crash dumps, resources)

- Where: the `docker run` line in `contracts/export-workflow.md`.
- Why: a core dump of the runner holds every kept value and both tokens in memory; the core limit inside a container follows the daemon, not zero. A hostile repo checkout has no memory cap either (the 256 MiB tmpfs counts against memory).
- Fix: add `--ulimit core=0 --memory 1g --pids-limit 128`. Pass no backtrace or log-level variables. Add the flags to the FR-033 checks.

### S5. The workflow tests can be bypassed by spelling

- Where: check 3 and check 8 of `contracts/export-workflow.md`.
- Why: expression functions are case-insensitive, so a lower-case spelling of the JSON call, a `format` or `join` over the context, or indexing the context with brackets all expose the same data and slip past a literal match. A third step that dumps its variables would also pass checks 1 to 9.
- Fix: match the `secrets` context case-insensitively (any use other than the two token names, outside the one allowed JSON line). Require exactly two steps, the exporting step last. Forbid the two Actions debug variables, `add-mask` commands, any print command, `continue-on-error`, `run-name` and `if: always()`.

### S6. Read token and write token share one container and one Environment

- Where: D5, `contracts/export-cli.md` table of variables.
- Why: the read token (shared with `factory-ci`) can read every project the pipelines read, including the clone token and every pipeline secret. In the export Environment it sits beside the write token and inside the stdin JSON, and `docker inspect` shows both tokens (D4 only claims the JSON is absent). The free plan allows 3 machine accounts, so a separate read-only account is not available.
- Fix: accept, and write it in the plan. Keep the child's `env_clear` allowlist so each `bws` call holds one token (already planned). Add a test that the read call never carries the write token and the reverse.

## Nits

- N1. `[export] entry N` on the public page, next to a typed `owner/name`, ties the name to its list position. Print the entry line only for `--entry`, or drop it (the count line is enough). Make the `source` description say "use the number".
- N2. `name P: no value` tells a public reader which positions exist in the Environment: one bit per position. Accept.
- N3. The dry-run line (`would update M`, `unchanged U`) reveals whether Bitwarden already holds an equal value. Low. Accept.
- N4. `concurrency` with `cancel-in-progress: false` keeps one pending run; a third dispatch replaces the second pending one silently. Note it in the README.
- N5. The host bash step keeps the JSON variable for the whole step and the docker CLI holds the tokens. Same user, same throwaway VM, same trust as the accepted argv exposure. Say so in D4.
- N6. A re-run with debug logging by a collaborator prints expression results. Values stay masked; the key list is already public under B1. No action beyond S2.
- N7. Exact duplicate JSON keys: `serde_json` keeps the last. GitHub does not produce them. Add one test that treats them like the case-insensitive pair (ambiguous).
- N8. Clap errors repeat the offending argument. The contract drops `bws` stdout and stderr, so no leak. Keep the T011 test that seeds `bws` stderr with a value marker.
- N9. `read_file` errors include the OS error text (`pipeline.rs:101`). The export maps every file error to a fixed fault; add a T009 test that the mapping never passes the string on.

## Checked and fine

- Dispatch inputs: used only through the step env block, never in a run body or `concurrency.group`; the runner validates `source` and `folder` (`folder_name_ok` refuses a leading `-`); no `run-name`. The bash regex for digits does not match a value with a newline.
- Forks and pull requests: no PR or `pull_request_target` trigger; the selftest holds no secret.
- Reserved names: `valid_secret_name` uppercases before the prefix test, so lower-case spellings of the reserved prefixes are refused, and the `github_token` key is refused by the `GITHUB_` prefix.
- argv: edit uses `--value=`, create uses `--`; leading-dash values stay one argument. `bws secret create` has no stdin option (confirmed in source). Exposure is the process list for under 30 s per write, same uid, on a discarded VM. The lead's default is accepted.
- Clone: the `git` child has a cleared environment, `GIT_CONFIG_GLOBAL=/dev/null`, depth 1, no tags, branch ref only, symlink and size refusal in `read_file`, repo id checked against the watch entry. The clone token goes only to the fetch.
- Log grammar: `Log::fault` and `public_form` are closed, and step output is not printed in public mode, so a step named like the command cannot forge an export line.
- The existing lint (`factory-ci-lint-workflow.sh`) runs only on the tick and release files; the new workflow is not rejected by it.

## Controls the plan must include (paste into plan.md)

1. Decide B1 (accept or opaque slots) and update spec T8, FR-029 and the T014 bullet to match. Run the throwaway-repo header check before the first real run.
2. B2: reuse `usable_secret`; `overwrite` input default false; same-project rule or a documented overwrite warning; backup step in the quickstart.
3. S1: `FACTORY_CI_EXPORT_NAMES` allowlist variable, intersected with the toml list.
4. S2: verify the Environment branch policy; repo and org secrets empty; ruleset, CODEOWNERS and tag protection; required reviewer.
5. S3: pin the image digest for this workflow, or record the `:latest` decision with tag protection.
6. S4: `--ulimit core=0 --memory 1g --pids-limit 128` in the `docker run` line and in the workflow checks.
7. S5: tighten checks 3 and 8; exactly two steps; forbid debug variables and echo.
8. S6: document that both tokens sit in the container and the JSON arrives on stdin; add the token-separation test.

## Not covered

- Live behaviour of GitHub masking for JSON-escaped values and the exact content of the step header (needs the throwaway-repo run in B1).
- The 013 code beyond what `ci.rs`, `log.rs`, `store.rs`, `watch.rs` show; its pending changes may move T007 and T010.
- Bitwarden server-side behaviour (value limit, token scope enforcement, rate limits); the owner's first dry run and throwaway write cover it.
- The image build and release workflow internals beyond the tag and `latest` rule.
- GitHub account hygiene (2FA, PAT scopes, collaborator list) and Actions settings for outside collaborators.
