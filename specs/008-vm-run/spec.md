# Feature Specification: Run chosen VM scripts from a manual workflow

**Feature Branch**: `008-vm-run`

**Created**: 2026-12-27

**Revised**: 2026-12-27 (critic's smaller design S1 to S4, critic B1, security H1, M2, M4, L6)

**Status**: Draft (planning only: no workflow, script or test is written by this work)

**Input**: User description: "add a manual ci pipeline trigger with dilu runner for selecting which script i want to run on the gcp vm. Make it i can select multiple at once if possible."

## Who and why

The reader is the repository owner, the only person who runs this infrastructure. Today the scripts under `scripts/vm/` reach the VM only through the `vm-setup` job in `ci.yml`. That job runs on a push to `main` or on the weekly schedule, and it runs `setup.sh` and `runner.sh` together. To run one script by hand (re-register the runner, for example), the owner must push a commit to `main` or wait for Monday. The other route is to open an IAP SSH session by hand with credentials that live in Bitwarden, which defeats the reason those credentials stay in CI.

Evidence from the repository:

- `ci.yml` `vm-setup` has no manual trigger, and `tests/repo.sh` (rule `dispatch`) fails any workflow that holds `vm-setup` and also has `workflow_dispatch`.
- The runner's registration token and the "online" check live inline in `vm-setup`, so a second caller has to share them or copy them.
- `specs/002-vm-gh-runner` makes `runner.sh` idempotent ("unchanged" on a converged VM), so a manual re-run is safe to offer.

This feature is a hypothesis: a manual, checkbox-driven run is what the owner needs when a VM script must run now. We measure it in Success Criteria.

## Clarifications

### Session 2026-12-27 (owner decisions, not open for debate)

- Form: a new workflow `.github/workflows/vm-run.yml`, triggered only by `workflow_dispatch`, with one boolean checkbox input per allowed script. Ticking several checkboxes is the multi-select.
- Allowed scripts for now: `scripts/vm/runner.sh` only. `setup.sh` and `boot.sh` are not exposed.
- Ticked scripts run in a fixed order. The first failure stops the rest and the run goes red. A run with nothing ticked fails fast with a clear message and makes no SSH call.
- The job runs in the pinned dilu-runner container (the digest `ci.yml` uses), with `environment: vm`, on `main` only. It uses the same Bitwarden keys and the `dilu-gcp-ssh` transport as `vm-setup`. `runner.sh` gets the same registration-token step and "online" check as `vm-setup`.
- The run shares the `vm-setup` concurrency group, so a manual run never overlaps the automatic one. This is conditional on the check in quickstart step 4 (see Risks).
- The automatic `vm-setup` job in `ci.yml` stays unchanged.

### Session 2026-12-27 (PM calls, then lead decisions)

- The new job is named `vm-run`, not `vm-setup`. `tests/repo.sh` counts jobs named `vm-setup` (exactly one, in `ci.yml`) and forbids `workflow_dispatch` in the workflow that holds it. A differently named job in a different file leaves that rule untouched. The rule stays as it is; new rules cover `vm-run.yml` (AC-014).
- "Reuse, do not fork" is met by a drift test, not by editing `ci.yml` (lead decision 1). The token, SSH and online lines are copied verbatim into `vm-run.yml` and a test fails when the copy differs from `vm-setup` (AC-012). The test catches accidental drift only. It does not stop a deliberate change; review and the `main` ruleset do (see Risks).
- A non-main ref is refused by a job-level `if:` guard plus the `vm` environment's branch limit (lead decision 2). The job is skipped and no secret loads. No guard job.
- The pending-run displacement in the shared group is an accepted risk with a README note (lead decision 3), with the gate in Risks.
- The smaller design (critic S1 to S4, adopted by the lead): there is no allowlist file, no token flag and no behaviour harness. The workflow text is the allowlist. Each script has one boolean input, one job-level `env:` line and one `if` block in the run step, and runs in textual order. Stop-on-fail comes from `bash -euo pipefail`. All tests live in `tests/repo.sh`.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Run one script now (Priority: P1)

The owner opens the Actions tab, picks `vm-run`, ticks the `runner` checkbox on `main` and starts the run. The job requests a token only if the runner is offline, runs `runner.sh` on the VM, and confirms the runner is online.

**Why this priority**: This is the feature. Without it the owner still has to push a commit.

**Independent Test**: On a converged VM, dispatch `vm-run` from `main` with `runner` ticked. The run goes green, `runner.sh` prints `unchanged` for each step, no registration token is requested, and the runner shows `online`.

**Acceptance Scenarios**:

1. **Given** the runner is online, **When** the owner runs `vm-run` with `runner` ticked, **Then** the run goes green and no registration token is requested.
2. **Given** the runner is offline or deleted in GitHub, **When** the same run starts, **Then** the job requests one token, `runner.sh` registers the runner, and the online check passes.
3. **Given** the PAT is expired, **When** the run starts, **Then** it fails with the token line's exit code and makes no SSH call.

---

### User Story 2 - Pick several scripts in one run (Priority: P1)

The owner ticks more than one checkbox. The scripts run one after another in the order they appear in the workflow, whatever order the owner ticked them in. If one fails, the rest do not run and the run goes red.

**Why this priority**: The owner asked for multi-select. With one script it has no visible effect. The order and stop rules come from the shell flags and the textual order, so they cost nothing to keep; they get a live check when the second script arrives.

**Independent Test**: When the second script is added, tick both and check the order in the log; make the first fail and check the second never starts. Until then, `tests/repo.sh` checks that the shell line carries `-euo pipefail` and that the run block holds only the allowed lines (FR-012).

**Acceptance Scenarios**:

1. **Given** two scripts are ticked, **When** the run starts, **Then** they run in workflow order.
2. **Given** the first script fails, **When** the step continues, **Then** the second does not start and the run ends red.

---

### User Story 3 - A wrong click does nothing harmful (Priority: P1)

The owner starts the run from a feature branch, or with nothing ticked. The run refuses before it loads a secret or opens an SSH session.

**Why this priority**: The job holds the VM credentials. A mis-click must not reach them.

**Independent Test**: Dispatch from a branch other than `main`: the job is skipped. Dispatch from `main` with nothing ticked: the run fails in the first step with a message that says to tick a script.

**Acceptance Scenarios**:

1. **Given** the run starts on a ref other than `refs/heads/main`, **When** GitHub evaluates the job, **Then** the job does not start and loads no secret.
2. **Given** nothing is ticked, **When** the first step runs, **Then** it exits non-zero with a message and no `dilu-gcp-ssh` call is made.
3. **Given** a branch whose `vm-run.yml` has the `if:` removed, **When** someone dispatches it, **Then** GitHub refuses the deployment to the `vm` environment before any step runs.

---

### User Story 4 - Add a script by editing the workflow (Priority: P2)

A future script (say `scripts/vm/foo.sh`) joins by one input, one `env:` line and one `if` block (and its term in the step-2 check). A test keeps them in step.

**Why this priority**: The list will grow, and a checkbox nobody maps to a block is a silent failure.

**Independent Test**: Add an input with no `env:` line or `if` block: the test fails and names it. Name a script that does not exist: the test fails and names the path.

**Acceptance Scenarios**:

1. **Given** an input with no matching `env:` line, `if` block or step-2 term, **When** `tests/` run, **Then** a test fails and names the input.
2. **Given** an `env:` line or `if` block with no matching input, **When** `tests/` run, **Then** a test fails and names it.
3. **Given** a `scripts/vm/*.sh` path in `vm-run.yml` that is not a file, or that names `setup.sh` or `boot.sh`, **When** `tests/` run, **Then** a test fails and names the path.

---

### Edge Cases

Answers to the `feiyi-edge-cases` checklist, one line per group.

- **Inputs**: applies, handled. Zero ticked fails fast (AC-002). Inputs are booleans only, so there is no free text, no Unicode, no newline and no length to attack; a test fails on any input that is not `type: boolean` (AC-009). Each input reaches the shell as an `env:` value that is only compared with `== true`, never executed. A dispatch through the API with a key that is not an input is rejected by GitHub before the job starts. GitHub's cap on inputs is not tested: with a few scripts it is out of reach.
- **State**: applies, handled. The first manual run on a VM that `setup.sh` never touched: `runner.sh` checks that Docker answers and stops with the `vm-runner: docker` message (spec 002 AC-001); `vm-run` does not run `setup.sh`. A run that dies halfway leaves what `runner.sh` leaves; its steps are idempotent, so a repeat finishes the work. A crash mid-script is cut by `timeout -k` on the VM. Running the same selection twice is safe for the same reason.
- **Time and concurrency**: applies, handled. The shared group serialises manual and automatic runs with `cancel-in-progress: false` (AC-008). GitHub keeps one pending run per group and replaces an older pending run with a newer one; see Risks. A double click on Run workflow queues two runs and the second pending one replaces the first. Every external call has a bound: API calls time out at 20 s with 2 retries, the online poll stops after 24 polls, each VM session runs under `timeout -k`, and the job has `timeout-minutes` of 20 or less (AC-014). Clock and time zone play no part.
- **Resources**: applies, handled. The VM has 1 GB of RAM, so the job opens one SSH session per script and runs them one at a time. The log carries only each script's own `vm-runner:` lines. A slow or down dependency ends in a named non-zero exit, never a hang.
- **Permissions and trust boundaries**: applies, handled. Anyone with write access can press Run workflow. The `vm` environment limited to exactly `main` (owner setting) stops any other ref from reaching the secret, even if the branch's copy of the workflow has no `if:` (AC-022). Inputs are the only caller-supplied values, they are booleans, and they reach the shell only as environment variables, never spliced into a `run:` line (AC-010). A pull request cannot run this workflow: no `pull_request` trigger (AC-001).
- **UI**: applies, partly. The run form shows one checkbox per script, all unticked. A skipped job on a wrong ref is the one unclear state (Risks).

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: `.github/workflows/vm-run.yml` MUST trigger only on `workflow_dispatch`. It MUST NOT have `push`, `pull_request`, `schedule` or `workflow_call`.
- **FR-002**: The workflow MUST offer one boolean input per allowed script, default `false`, with a description that names the script by file name only (`runner.sh`), never by a `scripts/...sh` path. The exec-bit scan in `tests/repo.sh` reads every workflow line, and `runner.sh` is mode 644. It MUST offer no input of any other type.
- **FR-003**: The workflow text is the allowlist. Each allowed script has one boolean input, one job-level `env:` line `RUN_<INPUT>: ${{ inputs.<input> }}`, one `if [[ $RUN_<INPUT> == true ]]; then ... fi` block in the run step, and one `$RUN_<INPUT> == true` term in the step-2 check. Textual order of the `if` blocks is the run order, and it equals the order of the inputs. An input name matches `^[a-z]+$`, `RUN_<INPUT>` is its uppercase form, and the input `<input>` runs `scripts/vm/<input>.sh`. At first there is one script, `scripts/vm/runner.sh`, input `runner`.
- **FR-004**: `tests/repo.sh` MUST fail when an input has no matching `env:` line, `if` block or step-2 term (or the reverse), when an input is not boolean or its name does not match `^[a-z]+$`, when a block does not reference `scripts/vm/<input>.sh`, when a `scripts/vm/*.sh` path named in `vm-run.yml` is not a regular file, or when `setup.sh` or `boot.sh` is named.
- **FR-005**: A first step with no secret MUST fail when no `RUN_*` value equals `true`, with a message that says to tick at least one script, before any step that loads a secret or opens an SSH session.
- **FR-006**: Ticked scripts MUST run in textual order, one at a time, whatever order they were ticked in.
- **FR-007**: When a script exits non-zero the job MUST stop and run no later script. Both steps MUST use `bash --noprofile --norc -euo pipefail`, and the exact-lines rule in FR-012 leaves no room for `set +e`, `trap` or `|| true`.
- **FR-008**: The job MUST run in the dilu-runner image at the digest `ci.yml` uses, with `options: --user 1001`, `environment: vm`, `permissions: contents: read`, a SHA-pinned checkout with `persist-credentials: false`, and a `timeout-minutes` of 20 or less.
- **FR-009**: The job MUST run only when `github.ref == 'refs/heads/main'`, matched exactly. Any other ref MUST load no secret and open no session.
- **FR-010**: The job MUST join the concurrency group `vm-setup` with `cancel-in-progress: false`, unless the check in quickstart step 4 shows that a skipped `vm-run` job takes the group; then it MUST use its own group `vm-run`.
- **FR-011**: The job MUST load the same Bitwarden keys as `vm-setup` through `dilu-env`, with `BWS_ACCESS_TOKEN` set only in the `env:` of that step, and MUST reach the VM only through `dilu-gcp-ssh`.
- **FR-012**: The run step MUST hold, inside the `runner` block, every non-blank line of the `vm-setup` run block except the `setup.sh` line, trimmed, in order and contiguous. That gives the token request, the exit-code handling (0 and 27 continue, any other code stops), the mask before use, the token and repository sent over the SSH stream, the online check, and the final exit. The run step's lines MUST be exactly, per script block, the line `if [[ $RUN_<INPUT> == true ]]; then`, those lines (with `scripts/vm/<input>.sh` as the script), and `fi`. Nothing else, no comment line, may sit in the run block.
- **FR-013**: The PAT MUST be unset from the step environment before the first SSH call, and nothing derived from a secret MUST reach a log, an artifact, `GITHUB_ENV`, `GITHUB_OUTPUT` or `GITHUB_PATH`. No input value may appear inside a `${{ }}` expression in a `run:` line; `${{ inputs.* }}` appears only in the job-level `env:`.
- **FR-014**: The automatic `vm-setup` job in `ci.yml`, and the `tests/repo.sh` rules that guard it, MUST stay as they are. `tests/repo.sh` MUST gain rules for `vm-run.yml` (AC-014).
- **FR-015**: The README MUST say how to run a script by hand, the fixed order, the stop-on-fail rule, the pending-run risk, and how to add a script: one input, one `env:` line and one `if` block (with its step-2 term) in `vm-run.yml`. No other file changes.
- **FR-016**: No real project ID, VM name, zone, email, repository name or secret MUST appear in any tracked file or commit; docs and fixtures use placeholders (constitution VI).

### Key Entities

- **Script block**: an input, its `RUN_<INPUT>` env line, its step-2 term and its `if` block in the run step. The block's position gives the run order.

## Acceptance Criteria

"Static" tests are in `tests/repo.sh`, run in dilu-runner on text only (no Docker, no network, no build). "Live" checks need the real VM and GitHub and run by dispatch after merge (quickstart). There is no behaviour harness: criteria it would have proven are live checks, or are guaranteed by shell flags and verbatim lines and checked as text.

| ID | Criterion | Test |
|----|-----------|------|
| AC-001 | WHEN `vm-run.yml` is read, THE SYSTEM SHALL show `workflow_dispatch` as its only trigger | Static: `tests/repo.sh`, fixture adding `push` |
| AC-002 | WHEN no checkbox is ticked, THE SYSTEM SHALL exit non-zero in the first step with a message to tick a script, before `dilu-env` runs, and make no `dilu-gcp-ssh` or API call | Static: step order, step 2 holds no `BWS_ACCESS_TOKEN`, `dilu-env`, `dilu-gcp-ssh` or `gh-runner-api`, and holds the `== true \|\| { echo ...; exit 1; }` check. Live: quickstart 5 |
| AC-003 | WHEN the run starts on any ref other than exactly `refs/heads/main`, THE SYSTEM SHALL start no job step and load no secret | Static: the job `if:` equals the expected text, fixture with a weakened guard. Live: AC-021 |
| AC-004 | WHEN several scripts are ticked, THE SYSTEM SHALL run them in workflow order, one at a time | Static: `if` blocks appear in input order. Live when the second script arrives |
| AC-005 | WHEN one script is ticked, THE SYSTEM SHALL run that script and no other | Live only (AC-020 for the single script today) |
| AC-006 | WHEN all scripts are ticked, THE SYSTEM SHALL run every script once | Live only, when the second script arrives |
| AC-007 | WHEN a script exits non-zero, THE SYSTEM SHALL start no later script and end the run non-zero | Static: both shell lines carry `-euo pipefail`; the run block holds only the allowed lines (FR-012), so no `set +e`, `trap` or `\|\| true`. Live when the second script arrives |
| AC-008 | WHEN the workflow is read, THE SYSTEM SHALL show the `concurrency.group` of `vm-setup` (or `vm-run`, per FR-010) and `cancel-in-progress: false` | Static: `tests/repo.sh` compare |
| AC-009 | WHEN `tests/` run, THE SYSTEM SHALL fail if an input is not boolean, an input has no `env:` line, `if` block or step-2 term (or the reverse), a named `scripts/vm/*.sh` is not a file, or `setup.sh` or `boot.sh` is named | Static: `tests/repo.sh`, fixtures per FR-004 group |
| AC-010 | WHEN the workflow is read, THE SYSTEM SHALL show no `${{ }}` inside any `run:` block, `BWS_ACCESS_TOKEN` in exactly one place (the `env:` of the `dilu-env` step), no `set -x`, no write to `GITHUB_ENV`, `GITHUB_PATH` or `GITHUB_OUTPUT`, and no `scripts/...sh` path in an input description | Static: `tests/repo.sh`, fixtures for a `${{ inputs.* }}` in a run block and a path in a description |
| AC-011 | WHEN the token line exits 2, 20, 21, 22, 23, 25 or 26, THE SYSTEM SHALL fail the run with that code and make no SSH call | Static: the lines are verbatim from `vm-setup` (AC-012) and the helper's codes are tested in `tests/runner-api.sh`. Live: quickstart 3 (optional, expired PAT) |
| AC-012 | WHEN the shared lines in `vm-run.yml` differ from `vm-setup`'s run block, THE SYSTEM SHALL fail a test that names the first differing or missing line | Static: `tests/repo.sh` drift test, fixture with one changed word. The test catches accidental drift only |
| AC-013 | WHEN the token step prints a token, THE SYSTEM SHALL mask it before any other use | Static: the mask line sits in the contiguous shared block, before the `printf` line (AC-012) |
| AC-014 | WHEN `tests/repo.sh` runs, THE SYSTEM SHALL still find exactly one job named `vm-setup`, in `ci.yml`, still fail a `workflow_dispatch` added to `ci.yml`, and check `vm-run.yml` for: the dilu-runner digest equal to `ci.yml`'s, `environment: vm`, `permissions: contents: read` only, `timeout-minutes` 1 to 20, a SHA-pinned checkout with `persist-credentials: false`, and the `DILU_KEYS` list equal to `vm-setup`'s | Static: existing fixtures untouched; the digest rule is the existing cross-file check; the new rules use the same compare helper as AC-012 |
| AC-015 | WHEN `runner` was ticked and its script succeeded, THE SYSTEM SHALL run the online check and fail with the helper's code (24 when not online) if it does not pass | Static: the online line is in the verbatim block (AC-012). Live: AC-020 |
| AC-016 | WHEN `dilu-gcp-ssh` exits non-zero for a script, THE SYSTEM SHALL stop and fail the run with that code | Static: `-euo pipefail` (AC-007). Live only for the behaviour |
| AC-017 | WHEN the repository is checked, THE SYSTEM SHALL show `ci.yml` byte-identical to the base branch and `tests/repo.sh` and `tests/public.sh` green | Review check on the diff; `tests/repo.sh`, `tests/public.sh` |
| AC-018 | WHEN a real project ID, VM name, zone, email or repository name is added to any tracked file, THE SYSTEM SHALL fail `tests/public.sh` | `tests/public.sh` |
| AC-019 | WHEN the README is read, THE SYSTEM SHALL describe how to start a run, the order, the stop-on-fail rule, the pending-run risk and the add-a-script edit (one input, one `env:` line, one `if` block) | Review check in the pull request |
| AC-020 | WHEN the owner dispatches from `main` with `runner` ticked on a converged VM, THE SYSTEM SHALL end green, print `unchanged` for each `runner.sh` step, request no token and pass the online check | Live: quickstart 3 |
| AC-021 | WHEN the owner dispatches the same workflow from a feature branch, THE SYSTEM SHALL start no job and load no secret | Live: quickstart 4 |
| AC-022 | WHEN someone dispatches a branch whose `vm-run.yml` has the `if:` removed, THE SYSTEM SHALL be refused by the `vm` environment before any step runs | Live: quickstart 2 (security H1) |

### Gaps against Principle V

AC-005, AC-006, AC-011 (behaviour), AC-016 (behaviour), AC-020, AC-021 and AC-022 are live only. AC-002, AC-004 and AC-007 have static text checks and a live check. AC-013 and AC-015 are static only through the verbatim-lines test. Static tests check the workflow text that guards each live check, as Principle V allows.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: After merge, the owner runs a chosen VM script and sees the result in under 5 minutes of wall time on a converged VM, with no commit to `main`. Measured by the first live dispatch (AC-020).
- **SC-002**: Over the first 30 days, at least one manual dispatch is used to run `runner.sh` instead of a push or a hand-opened SSH session. Measured from the run list of `vm-run`. Zero uses in 30 days means the feature did not earn its keep, and the next step is to remove the workflow, not extend it.
- **SC-003**: Zero secret values appear in the logs of the first 10 runs, read by hand once and checked against the masked output.
- **SC-004**: Zero runs of `vm-run` start a job on a ref other than `main` (the run list shows only skipped jobs for other refs).
- **SC-005**: Adding a second script takes one input, one `env:` line and one `if` block (plus its step-2 term) in `vm-run.yml` and a README line, and `tests/repo.sh` is green with no other edit except the drift rule's contiguous-block form (see plan, "Adding the second script"). Measured when the second script arrives.

## Non-Goals

- Arbitrary command input. No free-text input, no script path input, no argument input.
- `setup.sh` and `boot.sh`.
- Any change to the automatic `vm-setup` job, its `needs: test`, its guard or its tests.
- A shared script or reusable workflow for the token and online logic.
- An allowlist file, a per-script token flag, a behaviour test harness, a test of GitHub's input cap.
- Parallel runs, per-script retries, a dry-run mode, a dropdown or free choice of order.
- A job summary, artifact, notification or issue.
- Runs from a branch or pull request for testing a script change before merge.
- Running a script on more than one VM.

## Assumptions

- The VM is already set up by `vm-setup` (Docker present, swap, firewall). `vm-run` is a repeat tool, not a first-run tool.
- The `vm` environment limits deployments to exactly `main` (owner setting, spec 002 FR-027); AC-022 and quickstart 1 check it. It is the control that stops a branch author who edits the workflow file.
- The manual run does not use `schedule`, so the helper's version-pin check (exit 27) never fires here. The 0-or-27 handling is copied anyway so the text stays identical.
- The manual run needs no `test` job: the code on `main` already passed `ci.yml` to merge.
- The 20-minute job timeout fits one script. A second slow script means revisiting the timeout, within the repo's cap of 20.
- `runner.sh` sends the token to the registration command unchanged (no base64, no splitting), so GitHub's exact-value masking holds. A one-time read of `runner.sh` checks it (security L6, plan T005).

## Open questions for the owner

None open. The lead settled both earlier questions: drift test over shared code, and a skipped job over a guard job.

## Risks

- **Displaced runs.** GitHub holds one pending run per group and replaces an older pending run with a newer one, even with `cancel-in-progress: false`. A manual dispatch can replace a pending automatic run, and the reverse. Accepted. Mitigation: the README says not to dispatch while a deploy is pending, and to check after any dispatch that `vm-setup` has run since the last push to `main`. Gate: if the skipped-job check in quickstart step 4 shows that a skipped `vm-run` takes the group, `vm-run` moves to its own group `vm-run` (FR-010).
- **Copy drift.** The drift test catches accidental drift only. A deliberate edit that weakens the test, or the copy, is stopped by review and the `main` ruleset (pull request required, `test` required, no bypass), not by the test.
- **More power in one click.** The workflow is a second route to the VM credentials. The `if:`, the environment's branch limit, boolean-only inputs, the exact-lines rule on the run block and the `main` ruleset hold the line.
- **Branch author removes the `if:`.** Only the `vm` environment's branch limit stops it. AC-022 proves it after merge.
- **Silent skip** on a wrong ref. Accepted; README says to look for the skipped job.
- **Selection handoff file** (security M2): moot. The smaller design has no handoff file.
- **Allowlist growth.** Each script added widens what a write-access user can run as root on the VM. Review each addition for what the script does alone, out of order or twice.
