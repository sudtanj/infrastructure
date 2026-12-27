# Tasks: Run chosen VM scripts from a manual workflow

**Input**: [plan.md](./plan.md), [spec.md](./spec.md), [quickstart.md](./quickstart.md). The workflow text in plan.md "Interfaces" is the frozen contract for T001 to T005.

**Tests**: requested (constitution V). Test tasks come before the file they check. The tests are written before `vm-run.yml` exists, so they fail until T005 lands; that is expected.

## Format: `[ID] [P?] [Story] [OWNER?] Description`

- **[P]**: can run in parallel (different files, no open dependency).
- **[Story]**: US1 to US4 from spec.md.
- **[OWNER]**: only the owner can do it (GitHub settings, live dispatches). An agent never marks these done.

## Rules for every task

- Principle VI: no real project ID, VM name, zone, email, repository name or secret in any file, fixture, commit or PR text. Use placeholders. Copy the dilu-runner digest and the checkout SHA from `ci.yml`; they are public pins, not identifiers.
- The dev machine has 1 GB: no Docker, builds or test runs. Check with `bash -n` only; the `test` job in CI runs `tests/*.sh` in dilu-runner. Push the branch to see them.
- Tests run in dilu-runner: bash 5.3 builtins only. No `jq`, `grep`, `sed`, `awk`, `mktemp`, `rm`, `chmod`, `curl`, `git`, `gpg`, and no `command rm`. Write scratch files under `${TMPDIR:-/tmp}` with a `$$` suffix and leave them. Stub commands with exported shell functions (see `tests/vm-setup.sh`, `tests/runner-api.sh`).
- Do not touch `.github/workflows/ci.yml`, `scripts/vm/*.sh`, `scripts/ci/gh-runner-api.sh`, `tests/public.sh`.
- Prose: no em dashes, no filler. Commits end with the Co-Authored-By line the repository uses.
- If the contract in plan.md must change, edit plan.md in the same commit.

## Phase 1: Tests and files

Parallel groups: {T001 then T002} (`tests/vm-run.sh`), {T003 then T004} (`tests/repo.sh`), {T005} (workflow and allowlist), {T006} (README). The four groups touch different files.

- [ ] T001 [P] [US2, US3] `tests/vm-run.sh`: harness and the selection step.

  **Goal**: a new test file that extracts the two step scripts from `.github/workflows/vm-run.yml` and runs them under stubs, and the tests for step `Select scripts`.

  **Files**: `tests/vm-run.sh` (new). Header comment in the style of `tests/vm-setup.sh` (what it checks, plan path, "text and stub tests only").

  **Build**:
  - `step_text NAME`: reads the workflow with `while read` and returns the dedented body of the `run: |` block of the step named NAME (`Select scripts`, `Run the VM scripts`). Fail with a clear message when the workflow or the step is missing.
  - `run_select ALLOW_TEXT INPUTS_JSON`: writes the allowlist to a scratch file, writes the step text to a scratch script with `scripts/ci/vm-run.allow` replaced by the scratch allowlist path, runs `"$BASH" --noprofile --norc -euo pipefail` on it with `INPUTS_JSON` and `RUNNER_TEMP` (a scratch dir that already exists, such as `${TMPDIR:-/tmp}`) in the environment, and sets `rc`, `out`, and `sel` (contents of `vm-run.sel`).
  - A fixture allowlist with two token-less entries `alpha` and `beta` (and a second fixture with a token entry and a token-less one), plus names that prefix each other (`runner_sh`, `runner_sh_2`), comments and blank lines.

  **Acceptance criteria** (each its own named check; a failed check prints its name):
  - AC-002: no input ticked gives exit 1, a message containing `tick at least one`, an empty `vm-run.sel`, and the step text contains neither `dilu-gcp-ssh`, `dilu-env`, nor `BWS_ACCESS_TOKEN` nor `gh-runner-api`.
  - AC-005: each single tick selects only that entry.
  - AC-006: all ticked selects every entry.
  - AC-004 (selection half): for every tick order of the two-entry fixture (inputs JSON key order varies), `vm-run.sel` lists the entries in allowlist order.
  - Prefix clash: ticking `runner_sh_2` alone does not select `runner_sh`, and the reverse.
  - Both `true` and `"true"` forms select; `false` and a missing key do not.
  - Comments and blank lines in the allowlist are skipped.
  - A missing allowlist file makes the step fail before writing a selection.
  - The selection file is truncated on each run (run twice with different ticks; the second result has no leftovers).
  - The test ends with `ok vm-run: ...` and exit 0, or the failed names and exit 1, like the other tests.

  **Constraints**: builtins only; no `eval` of any value taken from a fixture; keep the file under about 400 lines at this task (T002 adds the rest).

- [ ] T002 [US1, US2] `tests/vm-run.sh`: the run step. Depends on T001 (same file).

  **Goal**: behaviour tests for step `Run the VM scripts` with stub `dilu-gcp-ssh` and stub helper.

  **Files**: `tests/vm-run.sh`.

  **Build**:
  - `run_vm SEL_LINES`: writes the selection file, writes the step text to a scratch script with `scripts/ci/gh-runner-api.sh` replaced by the function name `stub_api`, runs it under `bash -euo pipefail` with exported functions `stub_api` and `dilu-gcp-ssh`, and `GH_RUNNER_PAT`, `GH_RUNNER_REPO`, `RUNNER_TEMP` set to fakes (`pat-fake`, `owner/repo-fake`). Records every call to a log file.
  - `dilu-gcp-ssh` stub: records its argv, reads stdin to the end, notes the marker line (`# id=<name>`) found in the fixture script text and whether stdin began with the fake token, and exits with the code the test sets for that marker (`FAIL_ON=<id>:<code>`).
  - `stub_api` stub: `token` prints the configured token or nothing and exits with the configured code; `online` exits with the configured code. It records its mode and whether `GH_RUNNER_PAT` was set.
  - Fixture scripts in the scratch dir, each containing `# id=<name>`; selection lines point at them.

  **Acceptance criteria**:
  - AC-004: two entries selected run in selection order, one SSH call each, with `vm-run: running <path>` logged before each call.
  - AC-007: the first entry fails (code 3, then 255): the second never starts, the exit code equals the failure code, and the output holds `vm-run: <path> failed with exit <code>`. Then the second fails: the first ran once, the code propagates.
  - AC-011: for token-step exit codes 2, 20, 21, 22, 23, 25, 26 the run exits with that code, no SSH call, and the output holds no stub response body.
  - AC-013: the token step exiting 0 or 27 continues. When it prints a token, the `::add-mask::<token>` line is the first line of output that follows the token step, comes before the first SSH call, and the token is in no recorded argv (it appears only as the first stdin line of the token entry).
  - AC-015: a token entry that succeeds is followed by exactly one `online` call, after its SSH call; `online` exit 24 ends the run with 24 and skips later entries. A selection with only token-less entries makes zero helper calls (no `token`, no `online`).
  - AC-016: SSH exit 255 and 124 end the run with that code.
  - Token step exit 27: the scripts still run, and the run ends with 27.
  - The PAT is not in the environment of the SSH stub (the stub records `${GH_RUNNER_PAT:-unset}`).
  - Token entries use the `timeout -k 10 900` command, token-less use `timeout -k 10 840` (check the recorded argv).
  - A missing selection file fails before any helper or SSH call.

  **Constraints**: no real network and no real `dilu-env`; replace the dilu-env shell by running the text under plain bash.

- [ ] T003 [P] [US3, US4] `tests/repo.sh`: structural rules for `vm-run.yml`.

  **Goal**: `check_vm_run` and its fixtures, per the plan's rule table.

  **Files**: `tests/repo.sh` only.

  **Build**:
  - A function `check_vm_run NAME TEXT CI_TEXT` using the file's existing helpers (`add`, `any_line`, `unwrap_expr`). Line-based, like `scan_workflow`; fail closed on a missing job or step. Parse the `on:` keys, the `inputs:` block (name, `type`, `default`), the job keys, the steps in order, and each `run:` block.
  - The allowlist reader: reads `scripts/ci/vm-run.allow` and checks it against the inputs and the tree (`vmrun-allow`).
  - Call it for the real file when it exists, and fail with `[vm-run-workflow]` when `vm-run.yml` or the allowlist is missing.
  - Fixtures built from `vr=$(<.github/workflows/vm-run.yml)`, one `must_fail` per rule: `push`, `pull_request`, `schedule` and `workflow_call` added; a `string` input; a `default: true` input; a checkbox with no entry; an entry with no checkbox; a missing file path; a duplicate name; a duplicate path; an unsafe name; a path outside `scripts/vm/`; `setup.sh` listed; 26 entries; `if:` weakened (`|| true`), prefixed (`refs/heads/main2`), widened, dropped; wrong environment; extra permission; `timeout-minutes: 21` and `0`; unpinned checkout; `persist-credentials` missing; another concurrency group; `cancel-in-progress: true`; a fourth step; steps reordered; `BWS_ACCESS_TOKEN` in step 2; the token entry duplicated; `${{ inputs.runner_sh }}` in a run block; `github.event.inputs` in a run block; `GITHUB_ENV`, `GITHUB_OUTPUT`, `GITHUB_PATH`, `set -x`, `upload-artifact`; an unquoted `$GH_RUNNER_REPO`; a different dilu-runner digest in `vm-run.yml` (generic `[digest]` rule); a `DILU_KEYS` change.
  - Keep every existing fixture passing; `vm_jobs` stays 1; add a fixture that a job named `vm-run` in a second workflow does not change that count.

  **Acceptance criteria**: AC-001, 003, 008, 009 (static part), 010, 014. `tests/repo.sh` prints the failed rule tags and ends `ok repo: ...` on the real tree. Each rule in the plan table has a fixture that fails with exactly that tag.

  **Constraints**: no change to existing rules or fixtures. Avoid parsing forms the file's own YAML reader rejects (anchors, aliases, merge keys). Do not run the suite on the dev machine; `bash -n` only, then CI.

- [ ] T004 [US3] `tests/repo.sh`: the drift test. Depends on T003 (same file).

  **Goal**: `vmrun-drift` and fixtures.

  **Files**: `tests/repo.sh`.

  **Build**: `check_vm_drift CI_TEXT VR_TEXT`. Take the `vm-setup` job's text from `CI_TEXT` and the `vm-run` job's text from `VR_TEXT`. Compare, after trimming leading whitespace, the eight shared lines in plan.md "Shared lines and the drift test" (line 5 with `$(<scripts/vm/runner.sh)` read as `$(<"$script")`), the `DILU_KEYS` value and the dilu-env `shell:` line. On a difference, print `vmrun-drift: <name of the line> differs (ci.yml: <text> / vm-run.yml: <text>)`. A shared line missing from either file is a failure naming it. Run it on the real files.

  **Acceptance criteria** (AC-012, AC-014 `DILU_KEYS`):
  - The real files pass.
  - A fixture per shared line: change one word in the `vm-run.yml` copy and the check fails naming that line. Mirror fixtures change the `ci.yml` copy (a fixed `vm-setup` that the copy missed).
  - A fixture with the line removed from `vm-run.yml` fails.
  - A fixture that edits only `DILU_KEYS` in `ci.yml` fails.
  - A fixture that changes a line outside the shared set (for example the allowlist loop) passes.

  **Constraints**: fixtures work on strings read from the real files, so they follow legitimate edits. Do not write to `ci.yml`.

- [ ] T005 [P] [US1, US2, US3, US4] `vm-run.yml` and the allowlist.

  **Goal**: the workflow and the data file exactly as the contract says.

  **Files**: `.github/workflows/vm-run.yml` (new), `scripts/ci/vm-run.allow` (new).

  **Build**: copy the contract in plan.md "Interfaces". Take the dilu-runner digest and the checkout SHA from `ci.yml`; do not retype them. The allowlist has the header comment and one entry, `runner_sh scripts/vm/runner.sh token`. The input description names the script path.

  **Acceptance criteria**:
  - `bash -n` of both step texts passes (extract them by hand into a scratch file and parse).
  - `tests/repo.sh` and `tests/vm-run.sh` pass in CI (T001 to T004 in the same branch).
  - `git diff <base> -- .github/workflows/ci.yml` is empty.
  - Step 2 contains no `dilu-env`, `dilu-gcp-ssh`, `BWS_ACCESS_TOKEN` or `gh-runner-api`.
  - Only the `if:` line, the `INPUTS_JSON` entry and the token entry hold `${{`.

  **Constraints**: no free-text input, no `choice`, no input of another type. No `needs:`. Do not add a trigger, a comment mentioning other trigger names, YAML anchors or aliases. No real identifiers. `scripts/ci/gh-runner-api.sh` is run by path, so it must keep its exec bit (it has it).

- [ ] T006 [P] [US4] README.

  **Goal**: AC-019.

  **Files**: `README.md`.

  **Build**: a section "Run a VM script by hand" after "The self-hosted runner", short and in plain prose, covering: Actions tab, `vm-run`, Run workflow, ref `main`, tick scripts; the fixed order from `scripts/ci/vm-run.allow` and stop on the first failure; nothing ticked fails fast with no secret loaded; a run from another ref shows a skipped job and loads nothing; `vm-run` does not run `setup.sh`, so it needs a VM that `vm-setup` already set up; the group `vm-setup` is shared with the automatic run, and GitHub keeps one pending run per group, so a dispatch can replace a pending push run (and the reverse): do not dispatch while a deploy is pending; anyone with write access can dispatch, so each allowlist addition is reviewed; to add a script: one line in `scripts/ci/vm-run.allow`, one input block in `vm-run.yml`, one README line, and `tests/repo.sh` fails if they disagree. Add two bullets to "Layout" for the workflow, the allowlist and `tests/vm-run.sh`.

  **Acceptance criteria**: every item above is present; no em dashes, no filler; no real identifier; the existing README text is unchanged except the new section and bullets.

  **Constraints**: README only.

## Phase 2: Integration

- [ ] T007 Integrate and verify (after T001 to T006).

  **Goal**: the branch is green in CI and the diff is the planned one.

  **Steps**: `bash -n` on `tests/vm-run.sh` and `tests/repo.sh`; push the branch; open the pull request; read the `test` job log; fix findings in the owning task's file. Run `git diff <base> --stat` and confirm only the files in plan.md "Source code" changed, `ci.yml` is not among them, and `tests/public.sh` passes (CI).

  **Acceptance criteria**: the `test` job is green; the stat matches; `git diff <base> -- .github/workflows/ci.yml` is empty; the pull request text names the accepted displacement risk and the two live checks left for the owner.

  **Constraints**: never force-push; never push to `main`.

## Phase 3: Live (owner)

- [ ] T008 [OWNER] After merge: read back settings, then dispatch (quickstart).

  **Goal**: AC-020, AC-021 and the controls the tests cannot read.

  **Steps**: confirm the `vm` environment's deployment branches are limited to `main` and holds `BWS_ACCESS_TOKEN`, and the repository holds no secret (quickstart 1). Dispatch from `main` with `runner_sh` ticked (quickstart 2). Dispatch from a throwaway branch (quickstart 3). Dispatch from `main` with nothing ticked (quickstart 4). Look up GitHub's current `workflow_dispatch` input limit and record it (quickstart 5). Read the first run's log for any secret value (SC-003).

  **Acceptance criteria**: AC-020 green with `unchanged` lines and no token request; AC-021 skipped with no secret loaded; the empty run red in the first step; the limit recorded; an agent writes the results into spec.md "Status" and fixes the plan's input-limit number if it differs.

## Dependencies

- T001 then T002; T003 then T004; T005 and T006 free. The four groups run in parallel.
- T007 after T001 to T006. T008 after merge.
- Task count: 8 (7 for agents, 1 for the owner).
