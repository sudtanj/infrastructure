# Tasks: Run chosen VM scripts from a manual workflow

**Input**: [plan.md](./plan.md), [spec.md](./spec.md), [quickstart.md](./quickstart.md). The workflow text in plan.md "Interfaces" is the frozen contract for T001 to T003.

**Tests**: constitution V. The tests are written before `vm-run.yml` exists, so they fail until T003 lands; that is expected. All checks live in `tests/repo.sh`; there is no `tests/vm-run.sh`.

## Format: `[ID] [P?] [Story] [OWNER?] Description`

- **[P]**: can run in parallel (different files, no open dependency).
- **[Story]**: US1 to US4 from spec.md.
- **[OWNER]**: only the owner can do it. An agent never marks these done.

## Rules for every task

- Principle VI: no real project ID, VM name, zone, email, repository name or secret in any file, fixture, commit or PR text. Use placeholders. Copy the dilu-runner digest and the checkout SHA from `ci.yml`; they are public pins.
- The dev machine has 1 GB: no Docker, builds or test runs. Check with `bash -n` only; the `test` job in CI runs `tests/*.sh` in dilu-runner. Push the branch to see results.
- `tests/repo.sh` runs in dilu-runner: bash 5.3 builtins only. No `jq`, `grep`, `sed`, `awk`, `mktemp`, `rm`, `curl`, `git`, `gpg`, and no `command rm`.
- Do not touch `.github/workflows/ci.yml`, `scripts/vm/*.sh`, `scripts/ci/gh-runner-api.sh`, `tests/public.sh`.
- Prose: no em dashes, no filler. Commits end with the Co-Authored-By line the repository uses.
- If the contract in plan.md must change, edit plan.md in the same commit.

## Phase 1: Tests and files

Parallel groups: {T001 then T002} (`tests/repo.sh`), {T003} (workflow), {T004} (README). The three groups touch different files.

- [ ] T001 [P] [US3, US4] `tests/repo.sh`: structural rules for `vm-run.yml`.

  **Goal**: `check_vm_run` and its fixtures, per the plan's rule table, except `vmrun-drift`.

  **Files**: `tests/repo.sh` only.

  **Build**:
  - A function `check_vm_run NAME TEXT CI_TEXT` in the style of `scan_workflow` (line based, using the existing `add`, `any_line`, `unwrap_expr`). Fail closed on a missing job or step. Parse the `on:` keys, the `inputs:` block (name, `type`, `default`, `description`), the job-level `env:` lines, the job keys, the steps in order and each `run:` block.
  - Rules and tags: `vmrun-trigger`, `vmrun-input` (boolean, default false, name matches `^[a-z]+$`, the description holds no `scripts/` text), `vmrun-block` (input, `RUN_<UPPER>` env line, step-2 term, step-3 `if [[ $RUN_X == true ]]; then` line, in order, both directions), `vmrun-script` (each `scripts/vm/<f>.sh` named is a regular file; `setup.sh` and `boot.sh` never named; the block for input `<input>` names `scripts/vm/<input>.sh`), `vmrun-if`, `vmrun-env`, `vmrun-perms`, `vmrun-timeout`, `vmrun-checkout`, `vmrun-concurrency` (equals the `vm-setup` group read from `CI_TEXT`), `vmrun-steps`, `vmrun-token`, `vmrun-expr`, `vmrun-github-file`, `vmrun-runblock` (the non-blank lines of step 3's run block are exactly, per block in input order: `if [[ $RUN_<X> == true ]]; then`, the eight shared lines with `scripts/vm/runner.sh` read as `scripts/vm/<input>.sh`, and `fi`; any other line, comment included, fails and is named). The shared lines are the `vm-setup` run lines named in T002; define the helper that reads them here and let T002 use it.
  - Call it on the real file when it exists. When `vm-run.yml` is missing, fail with `[vm-run-workflow]`.
  - About ten fixtures built from `vr=$(<.github/workflows/vm-run.yml)`, one mutation each, with `must_fail` and the tag expected:
    1. a `push` trigger added (`vmrun-trigger`);
    2. a `string` input (`vmrun-input`);
    3. an input with no `RUN_` env line or `if` block (`vmrun-block`);
    4. the job `if:` weakened with `|| true` (`vmrun-if`);
    5. `environment: prod` (`vmrun-env`);
    6. `scripts/vm/setup.sh` named in the run step (`vmrun-script`);
    7. `${{ inputs.runner }}` inside a `run:` block (`vmrun-expr`);
    8. a `scripts/vm/runner.sh` path in the input description (`vmrun-input`; critic B1);
    9. (the drift fixtures are fixture 9 and belong to T002);
    10. an extra `echo "$GCP_SA_KEY"` line inside the `if` block (`vmrun-runblock`), and a comment line inside it.
  - Add one passing case: the real file.
  - Keep every existing fixture passing; `vm_jobs` stays 1.

  **Acceptance criteria**: AC-001, 002 (static part), 003, 007 (static part), 008, 009, 010, 014 (the `vm-run.yml` rules). `tests/repo.sh` prints the failed tags and ends `ok repo: ...` on the real tree. Fixtures 1 to 8 and 10 fail with exactly their tag.

  **Constraints**: no change to existing rules or fixtures. Avoid YAML forms the file's own reader rejects (anchors, aliases, merge keys). `bash -n` only; CI runs it. Do not add a 25-input test and do not add `tests/vm-run.sh`.

- [ ] T002 [US3] `tests/repo.sh`: the drift test. Depends on T001 (same file).

  **Goal**: `vmrun-drift` and its fixtures.

  **Files**: `tests/repo.sh`.

  **Build**: `check_vm_drift CI_TEXT VR_TEXT`. From `CI_TEXT` take the `vm-setup` job's run block. Drop blank lines and the line that holds `scripts/vm/setup.sh`. Trim whitespace on the rest (eight lines). They must appear, trimmed, in order and contiguously, in the `Run the VM scripts` step of `VR_TEXT`. On a miss print `vmrun-drift: <first missing or differing line>` with the line text. Use the same compare for the `DILU_KEYS` value, the dilu-env `shell:` line, and (in `vmrun-concurrency`) the group. Run it on the real files. Fixtures:
  - one word changed in a shared line of the `vm-run.yml` copy: fails, names that line;
  - one shared line removed: fails, names it;
  - a change to the `ci.yml` copy (a fixed `vm-setup` the copy missed): fails;
  - an extra blank line in step 3: passes (blank lines are ignored; a comment line fails `vmrun-runblock`, T001).

  **Acceptance criteria**: AC-012, 013 (the mask line sits in the shared block before the `printf` line), 015 (the online line is in it), 014 (`DILU_KEYS`). The real files pass.

  **Constraints**: fixtures use strings read from the real files, so they follow legitimate edits. Never write to `ci.yml`. The comment in the code must say plainly that the test catches accidental drift only; review and the `main` ruleset are the real control.

- [ ] T003 [P] [US1, US2, US3, US4] The workflow `.github/workflows/vm-run.yml`.

  **Goal**: the workflow exactly as the contract says.

  **Files**: `.github/workflows/vm-run.yml` (new).

  **Build**: copy the contract in plan.md "Interfaces". Copy the real dilu-runner digest and the real checkout SHA from `ci.yml`: no placeholder, no `<digest>` text and no shortened value may remain in the file (a placeholder fails the digest rule and the `pin` rule in CI). Copy the eight shared lines from `ci.yml`'s `vm-setup` run block (do not retype them) into the `if` block. The input is `runner`; the description is `runner.sh (register or repair the self-hosted runner)` with no `scripts/` path (critic B1).

  **Acceptance criteria**:
  - `bash -n` passes on both step texts when extracted by hand into a scratch file.
  - `tests/repo.sh` passes in CI together with T001 and T002.
  - `git diff <base> -- .github/workflows/ci.yml` is empty.
  - Step 2 contains no `dilu-env`, `dilu-gcp-ssh`, `BWS_ACCESS_TOKEN` or `gh-runner-api`.
  - `${{` appears only on the job-level `RUN_RUNNER` line and the token entry.

  **Constraints**: no free-text input, no `choice`, no other type. No `needs:`. No other trigger, and no comment that spells another trigger name, YAML anchors or aliases. No allowlist file, no `toJSON`, no handoff file; step 3's run block holds only the `if` line, the eight shared lines and `fi` (no comment lines). No real identifiers. `scripts/ci/gh-runner-api.sh` runs by path and keeps its exec bit (it has it); `runner.sh` is mode 644 and is only read with `$(<...)`, so its path must not appear anywhere except inside that read.

- [ ] T004 [P] [US4] README.

  **Goal**: AC-019.

  **Files**: `README.md`.

  **Build**: a section "Run a VM script by hand" after "The self-hosted runner", short and in plain prose: Actions tab, `vm-run`, Run workflow, ref `main`, tick scripts; the textual run order and stop on the first failure; nothing ticked fails fast with no secret loaded; a run from another ref shows a skipped job and loads nothing; `vm-run` does not run `setup.sh`, so the VM must already be set up by `vm-setup`; anyone with write access can dispatch; the group `vm-setup` is shared with the automatic run, GitHub keeps one pending run per group, so a dispatch can replace a pending push run and the reverse: do not dispatch while a deploy is pending, and after any dispatch check that `vm-setup` has run since the last push to `main`; to add a script: one input, one `env:` line and one `if` block (with its term in the step-2 check) in `vm-run.yml`, and `tests/repo.sh` fails if they disagree. One bullet in "Layout" for the workflow.

  **Acceptance criteria**: every item present; no em dashes, no filler; no real identifier; the existing README text is unchanged except the new section and bullet.

  **Constraints**: README only.

## Phase 2: Integration

- [ ] T005 Integrate and verify (after T001 to T004).

  **Goal**: the branch is green in CI, the diff is the planned one, and the token path is checked.

  **Steps**:
  - `bash -n tests/repo.sh`; push the branch; open the pull request; read the `test` job log; fix findings in the owning task's file.
  - `git diff <base> --stat`: only `vm-run.yml`, `tests/repo.sh`, `README.md` and `specs/008-vm-run/` changed. `ci.yml` is not among them.
  - Security L6: read `scripts/vm/runner.sh` and confirm that the token it receives in `RUNNER_REG_TOKEN` reaches the registration command unchanged (no base64, no splitting, no re-encoding) and is never printed. Record the result (a line in the pull request text, not a new file).

  **Acceptance criteria**: the `test` job is green; the stat matches; `git diff <base> -- .github/workflows/ci.yml` is empty; the pull request text names the accepted displacement risk, the L6 result and the live checks left for the owner.

  **Constraints**: never force-push; never push to `main`.

## Phase 3: Live (owner)

- [ ] T006 [OWNER] After merge: settings, H1 check, dispatches (quickstart).

  **Goal**: AC-020, AC-021, AC-022 and the controls the tests cannot read.

  **Steps** (quickstart numbers): 1 settings read-back (environment, secrets, ruleset, least privilege); 2 the H1 branch with the `if:` removed must be refused; 3 dispatch from `main` with `runner` ticked; 4 dispatch from a throwaway branch, then the M4 gate (a branch dispatch while a push run is pending); 5 nothing ticked; 6 read the first runs for secrets.

  **Acceptance criteria**: each step's expected result in quickstart. If the M4 gate fails, open a follow-up change that moves `vm-run` to its own group `vm-run`, updates `vmrun-concurrency` and the README. An agent writes the results into spec.md "Status".

## Dependencies

- T001 then T002; T003 and T004 free. The three groups run in parallel.
- T005 after T001 to T004. T006 after merge.
- Task count: 6 (5 for agents, 1 for the owner).
