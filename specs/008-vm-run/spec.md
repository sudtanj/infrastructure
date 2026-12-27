# Feature Specification: Run chosen VM scripts from a manual workflow

**Feature Branch**: `008-vm-run`

**Created**: 2026-12-27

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
- Adding a script is a small edit: one allowlist entry and one new checkbox. A repo test fails when a checkbox and the allowlist disagree, or when an input names a script that does not exist.
- Ticked scripts run in a fixed order. The first failure stops the rest and the run goes red. A run with nothing ticked fails fast with a clear message and makes no SSH call.
- The job runs in the pinned dilu-runner container (the digest `ci.yml` uses), with `environment: vm`, on `main` only. It uses the same Bitwarden keys and the `dilu-gcp-ssh` transport as `vm-setup`. `runner.sh` gets the same registration-token step and "online" check as `vm-setup`.
- The run shares the `vm-setup` concurrency group, so a manual run never overlaps the automatic one.
- The automatic `vm-setup` job in `ci.yml` stays unchanged.

### Session 2026-12-27 (PM calls, made without the owner)

- The new job is named `vm-run`, not `vm-setup`. `tests/repo.sh` counts jobs named `vm-setup` (exactly one, in `ci.yml`) and forbids `workflow_dispatch` in the workflow that holds it. A differently named job in a different file leaves that rule untouched. The concurrency group is only a string, so `vm-run` can still join the group `vm-setup`. The rule stays as it is; a new rule covers `vm-run.yml` (AC-014).
- "Reuse, do not fork" is met by a drift test, not by editing `ci.yml`. The token and online lines are copied into `vm-run.yml` and a test fails when the copy differs from the lines in `ci.yml` `vm-setup` (AC-012). Moving the logic into a shared script or reusable workflow would change `vm-setup`, which the owner ruled out. See Open questions.
- A non-main ref is refused by a job-level `if:` guard, the same form as `vm-setup`. The job is skipped and no secret loads. See Open questions for the visibility cost.
- A script's allowlist entry says whether it takes the registration token. Only `runner.sh` does. A run that does not tick a token script requests no token.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Run one script now (Priority: P1)

The owner opens the Actions tab, picks `vm-run`, ticks the `runner.sh` checkbox on `main` and starts the run. The job requests a token only if the runner is offline, runs `runner.sh` on the VM, and confirms the runner is online.

**Why this priority**: This is the feature. Without it the owner still has to push a commit.

**Independent Test**: On a converged VM, dispatch `vm-run` from `main` with `runner.sh` ticked. The run goes green, `runner.sh` prints `unchanged` for each step, no registration token is requested, and the runner shows `online`.

**Acceptance Scenarios**:

1. **Given** the runner is online, **When** the owner runs `vm-run` with `runner.sh` ticked, **Then** the run goes green and no registration token is requested.
2. **Given** the runner is offline or deleted in GitHub, **When** the same run starts, **Then** the job requests one token, `runner.sh` registers the runner, and the online check passes.
3. **Given** the PAT is expired, **When** the run starts, **Then** it fails with the token step's message and makes no SSH call.

---

### User Story 2 - Pick several scripts in one run (Priority: P1)

The owner ticks more than one checkbox. The scripts run one after another in a fixed order, whatever order the owner ticked them in. If one fails, the rest do not run and the run goes red.

**Why this priority**: The owner asked for multi-select. With one script in the allowlist it has no visible effect, but the order and stop rules must exist and be tested before the second script arrives.

**Independent Test**: Against a stub transport with a two-entry allowlist, tick both, make the first fail, and check the second never runs.

**Acceptance Scenarios**:

1. **Given** two scripts are ticked, **When** the run starts, **Then** they run in allowlist order and the log names each before it starts.
2. **Given** the first script fails, **When** the run continues, **Then** the second does not start and the run ends red with the first script's name in the message.

---

### User Story 3 - A wrong click does nothing harmful (Priority: P1)

The owner starts the run from a feature branch, or with nothing ticked. The run refuses before it loads a secret or opens an SSH session.

**Why this priority**: The job holds the VM credentials. A mis-click must not reach them.

**Independent Test**: Dispatch from a branch other than `main`: the job is skipped. Dispatch from `main` with nothing ticked: the run fails in the first step with a message that names the checkboxes.

**Acceptance Scenarios**:

1. **Given** the run starts on a ref other than `refs/heads/main`, **When** GitHub evaluates the job, **Then** the job does not start and loads no secret.
2. **Given** nothing is ticked, **When** the first step runs, **Then** it exits non-zero with a message and no `dilu-gcp-ssh` call is made.

---

### User Story 4 - Add a script by editing two places (Priority: P2)

A future script (say `scripts/vm/foo.sh`) joins the list by one allowlist entry and one checkbox. A test keeps the two in step.

**Why this priority**: It keeps the feature small. The list will grow, and a checkbox nobody maps to a script is a silent failure.

**Independent Test**: Add a checkbox with no allowlist entry: the test fails and names it. Add an entry whose file does not exist: the test fails and names it.

**Acceptance Scenarios**:

1. **Given** a checkbox with no allowlist entry, **When** `tests/` run, **Then** a test fails and names the input.
2. **Given** an allowlist entry with no checkbox, **When** `tests/` run, **Then** a test fails and names the entry.
3. **Given** an entry whose path is not a file in the repository, **When** `tests/` run, **Then** a test fails and names the path.

---

### Edge Cases

Answers to the `feiyi-edge-cases` checklist, one line per group.

- **Inputs**: applies, handled. Zero ticked fails fast (AC-002). One ticked and all ticked both run (AC-005, AC-006). Inputs are booleans only, so there is no free text, no Unicode, no newline and no length to attack; a test fails on any input that is not `type: boolean` (AC-009). Duplicate allowlist entries or paths fail the consistency test (AC-009). An allowlist over GitHub's input limit (25 at the time of writing, to verify in plan) fails the test, so the owner learns it in a pull request, not on dispatch. A dispatch through the API with a key that is not an input is rejected by GitHub before the job starts.
- **State**: applies, handled. The first manual run on a VM that `setup.sh` never touched: `runner.sh` itself checks that Docker answers and stops with the `vm-runner: docker` message (spec 002 AC-001); `vm-run` does not run `setup.sh`. A run that dies halfway leaves what `runner.sh` leaves: its steps are idempotent, so a repeat finishes the work (spec 002 US2). A crash of the job mid-script is cut by `timeout -k` on the VM, as in `vm-setup`. Running the same selection twice is safe for the same reason.
- **Time and concurrency**: applies, handled. The shared group serialises manual and automatic runs with `cancel-in-progress: false` (AC-008). GitHub keeps at most one pending run per group and replaces an older pending run with a newer one. A manual dispatch can therefore displace a pending automatic run, and the reverse; see Risks. A double click on Run workflow queues two manual runs and the second pending one replaces the first. Every external call has a bound: the API calls inside `gh-runner-api.sh` time out at 20 s with 2 retries, the online poll stops after 24 polls, each VM session runs under `timeout -k`, and the job has `timeout-minutes` of 20 or less (AC-009). Clock and time zone play no part.
- **Resources**: applies, handled. The VM has 1 GB of RAM, so the job opens one SSH session per ticked script and runs them one at a time, never in parallel. The log carries only the script names and each script's own "vm-runner:" lines; nothing grows without bound. A slow or down dependency (IAP, GitHub API, Bitwarden) ends in a named non-zero exit, never a hang (AC-011).
- **Permissions and trust boundaries**: applies, handled. Anyone with write access to the repository can press Run workflow; the `vm` environment limited to `main` (owner setting, spec 002 FR-027) and the job guard stop any other ref from reaching the secret. Inputs are the only caller-supplied values, they are booleans, and they reach the shell as environment variables, never spliced into a `run:` line (AC-010). The script list comes from the repository's allowlist, not from the caller. A pull request cannot run this workflow: no `pull_request` trigger (AC-001).
- **UI**: applies, partly. The GitHub run form shows one checkbox per script, all unticked by default. Loading, disabled and offline states belong to GitHub. A skipped job on a wrong ref is the one unclear state; see Open questions.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: `.github/workflows/vm-run.yml` MUST trigger only on `workflow_dispatch`. It MUST NOT have `push`, `pull_request`, `schedule` or `workflow_call`.
- **FR-002**: The workflow MUST offer one boolean input per allowed script, default `false`, with a description naming the script path. It MUST offer no input of any other type.
- **FR-003**: One allowlist in the repository MUST list every allowed script: its path under `scripts/vm/`, its checkbox input name, and whether it takes the registration token. The allowlist order is the run order. At first it holds one entry, `scripts/vm/runner.sh`.
- **FR-004**: A test in `tests/` MUST fail when a checkbox has no allowlist entry, an entry has no checkbox, an allowlist path is not a regular file in the repository, an input is not boolean, or the allowlist has a duplicate name or path.
- **FR-005**: A first step with no secret MUST read the ticked inputs, and when none is ticked MUST exit non-zero with a message that says to tick at least one script, before any step that loads a secret or opens an SSH session.
- **FR-006**: Ticked scripts MUST run in allowlist order, one at a time, whatever order they were ticked in. The log MUST name each script before it starts.
- **FR-007**: When a script exits non-zero the job MUST stop, run no later script, and fail with that script's name. The job MUST NOT continue past a failure.
- **FR-008**: The job MUST run in the dilu-runner image at the digest `ci.yml` uses, with `options: --user 1001`, `environment: vm`, `permissions: contents: read`, a SHA-pinned checkout with `persist-credentials: false`, and a `timeout-minutes` of 20 or less.
- **FR-009**: The job MUST run only when `github.ref == 'refs/heads/main'`, matched exactly. Any other ref MUST load no secret and open no session.
- **FR-010**: The job MUST join the concurrency group `vm-setup` with `cancel-in-progress: false`.
- **FR-011**: The job MUST load the same Bitwarden keys as `vm-setup` through `dilu-env`, with `BWS_ACCESS_TOKEN` set only in the `env:` of that step, and MUST reach the VM only through `dilu-gcp-ssh`.
- **FR-012**: For a ticked script that takes the token, the job MUST ask `gh-runner-api.sh token` first, with the same exit-code handling as `vm-setup` (0 and 27 continue, any other code stops the job), mask the token before use, send the token and the repository to the VM over the SSH stream as `vm-setup` does, and after the script succeeds run `gh-runner-api.sh online`. The token and online text MUST match `vm-setup` (AC-012).
- **FR-013**: The PAT MUST be unset from the step environment before the first SSH call, and nothing derived from a secret MUST reach a log, an artifact, `GITHUB_ENV`, `GITHUB_OUTPUT` or `GITHUB_PATH`. No input value may appear inside a `${{ }}` expression in a `run:` line.
- **FR-014**: The automatic `vm-setup` job in `ci.yml`, and the `tests/repo.sh` rules that guard it, MUST stay as they are. `tests/repo.sh` MUST gain rules for `vm-run.yml` (AC-014).
- **FR-015**: The README MUST say how to run a script by hand and how to add one to the allowlist, in the same pull request (constitution, Development Workflow).
- **FR-016**: No real project ID, VM name, zone, email, repository name or secret MUST appear in any tracked file or commit; docs and fixtures use placeholders (constitution VI).

### Key Entities

- **Allowlist entry**: the script path, its checkbox input name, and a flag for "takes the registration token". Its position gives the run order.
- **Checkbox input**: a boolean `workflow_dispatch` input, one per entry.
- **Selection**: the ordered list of entries whose checkbox is ticked, built by the first step.

## Acceptance Criteria

Each row maps to a test. "Static" tests are bash scripts in `tests/`, run in dilu-runner with stubs only (no Docker, no network, no build). "Live" checks need the real VM and GitHub and run by dispatch on `main`.

| ID | Criterion | Test |
|----|-----------|------|
| AC-001 | WHEN `vm-run.yml` is read, THE SYSTEM SHALL show `workflow_dispatch` as its only trigger, with no `push`, `pull_request`, `schedule` or `workflow_call` | `tests/repo.sh`: text check and mutation fixtures for each forbidden trigger |
| AC-002 | WHEN no checkbox is ticked, THE SYSTEM SHALL exit non-zero in the first step with a message that says to tick a script, before `dilu-env` runs, and make no `dilu-gcp-ssh` call and no API call | `tests/vm-run.sh`: run the selection step against a stub `dilu-gcp-ssh` that records calls; `tests/repo.sh`: the step order and no `BWS_ACCESS_TOKEN` in the selection step |
| AC-003 | WHEN the run starts on any ref other than exactly `refs/heads/main` (another branch, a tag, a ref such as `refs/heads/main2`), THE SYSTEM SHALL start no job step and load no secret | `tests/repo.sh`: the job `if:` equals the expected guard text, with fixtures for a weakened, prefixed or `|| true` guard |
| AC-004 | WHEN several scripts are ticked in any order, THE SYSTEM SHALL run them in allowlist order, one at a time, naming each before it starts | `tests/vm-run.sh`: stub transport records the call order for every tick order of a two-entry fixture allowlist |
| AC-005 | WHEN exactly one script is ticked, THE SYSTEM SHALL run that script and no other | `tests/vm-run.sh`: stub transport, each single tick |
| AC-006 | WHEN all scripts are ticked, THE SYSTEM SHALL run every script once | `tests/vm-run.sh`: stub transport, all ticked |
| AC-007 | WHEN a script exits non-zero, THE SYSTEM SHALL start no later script and end the run non-zero with that script's name in the message | `tests/vm-run.sh`: stub transport fails on the first entry, then on the second; checks later calls and the exit code |
| AC-008 | WHEN the workflow is read, THE SYSTEM SHALL show `concurrency.group` equal to the group of `vm-setup` in `ci.yml` and `cancel-in-progress: false` | `tests/repo.sh`: compare the group string read from both files; fixtures for another group and for `cancel-in-progress: true` |
| AC-009 | WHEN `tests/` run, THE SYSTEM SHALL fail if a checkbox has no allowlist entry, an entry has no checkbox, an entry path is not a regular file, an input is not `type: boolean`, or an allowlist name or path repeats; and SHALL fail when the allowlist has more entries than GitHub's input limit | `tests/vm-run.sh`: one fixture per failure, each must name the offender; one passing fixture |
| AC-010 | WHEN the workflow is read, THE SYSTEM SHALL show no `${{ }}` inside any `run:` block, each input passed to the shell only as an `env:` entry, `BWS_ACCESS_TOKEN` in exactly one place (the `env:` of the `dilu-env` step), no `set -x`, and no write to `GITHUB_ENV`, `GITHUB_PATH` or `GITHUB_OUTPUT` | `tests/repo.sh`: text checks with mutation fixtures, in the style of the `vm-setup` rules |
| AC-011 | WHEN the token step exits 20 (PAT rejected), 21 (repository not found), 22 (GitHub failed), 23 (unexpected answer), 25 (repository public), 26 (repository is this one) or 2 (bad input), THE SYSTEM SHALL fail the run with that code, make no SSH call, and print no response body | `tests/vm-run.sh`: stub `gh-runner-api.sh` per code; checks exit code, no transport call, no body in output |
| AC-012 | WHEN the token, SSH and online lines in `vm-run.yml` differ from the same lines in `ci.yml` `vm-setup`, THE SYSTEM SHALL fail a test that names the first differing line | `tests/vm-run.sh`: extract both blocks, compare; fixtures with one changed word |
| AC-013 | WHEN the token step exits 0 or 27, THE SYSTEM SHALL continue; WHEN it prints a token, THE SYSTEM SHALL emit `::add-mask::` for it before any other use | `tests/vm-run.sh`: stub helper prints a token; checks the mask line comes first and the token is in no argv |
| AC-014 | WHEN `tests/repo.sh` runs, THE SYSTEM SHALL still find exactly one job named `vm-setup`, in `ci.yml`, SHALL still fail a `workflow_dispatch` added to `ci.yml`, and SHALL check `vm-run.yml` for: the dilu-runner digest equal to the one in `ci.yml`, `environment: vm`, `permissions: contents: read` only, `timeout-minutes` 1 to 20, a SHA-pinned checkout with `persist-credentials: false`, and the `DILU_KEYS` list equal to the one in `vm-setup` | `tests/repo.sh`: existing fixtures untouched, new fixtures for each `vm-run.yml` rule |
| AC-015 | WHEN `runner.sh` was ticked and succeeded, THE SYSTEM SHALL run the online check and fail with the helper's code (24 when not online) if it does not pass; WHEN `runner.sh` was not ticked, THE SYSTEM SHALL request no token and run no online check | `tests/vm-run.sh`: stub helper and transport, with a token-less fixture entry for the second case |
| AC-016 | WHEN `dilu-gcp-ssh` exits non-zero for a script (IAP down, VM unreachable, remote timeout), THE SYSTEM SHALL stop and fail the run with that exit code | `tests/vm-run.sh`: stub transport exits 255 and 124 |
| AC-017 | WHEN the repository is checked, THE SYSTEM SHALL show `ci.yml` `vm-setup` byte-identical to the base branch and `tests/repo.sh` and `tests/public.sh` still green | Review check on the diff; `tests/repo.sh`, `tests/public.sh` |
| AC-018 | WHEN a real project ID, VM name, zone, email or repository name is added to any tracked file in this change, THE SYSTEM SHALL fail `tests/public.sh` | `tests/public.sh` (no extension needed) |
| AC-019 | WHEN the README is read, THE SYSTEM SHALL describe how to start a run, the fixed order, the stop-on-fail rule and the two-place edit to add a script | Review check in the pull request |
| AC-020 | WHEN the owner dispatches from `main` with `runner.sh` ticked on a converged VM, THE SYSTEM SHALL end green, print `unchanged` for each `runner.sh` step, request no token and pass the online check | Live: one dispatch after merge |
| AC-021 | WHEN the owner dispatches the same workflow from a feature branch, THE SYSTEM SHALL start no job and load no secret | Live: one dispatch from a throwaway branch |

### Gaps against Principle V

AC-020 and AC-021 need the real VM and GitHub and cannot run inside dilu-runner on a pull request. Static tests check the workflow text that guards them (AC-003, AC-010, AC-014), as Principle V allows.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: After merge, the owner runs a chosen VM script and sees the result in under 5 minutes of wall time on a converged VM, with no commit to `main`. Measured by the first live dispatch (AC-020).
- **SC-002**: Over the first 30 days, at least one manual dispatch is used to run `runner.sh` instead of a push or a hand-opened SSH session. Measured from the run list of `vm-run`. Zero uses in 30 days means the feature did not earn its keep, and the next step is to remove the workflow, not extend it.
- **SC-003**: Zero secret values appear in the logs of the first 10 runs, read by hand once and checked against the masked output.
- **SC-004**: Zero runs of `vm-run` start a job on a ref other than `main` (the run list shows only skipped jobs for other refs).
- **SC-005**: Adding a second script to the allowlist takes one allowlist line, one input block and one README line, and the consistency test is green with no other edit. Measured when the second script arrives.

## Non-Goals

- Arbitrary command input. There is no free-text input, no script path input and no argument input.
- `setup.sh` and `boot.sh`. Neither is on the allowlist, and nothing here makes it easier to expose them than one line plus a checkbox later.
- Any change to the automatic `vm-setup` job, its `needs: test`, its guard or its tests.
- A shared script or reusable workflow for the token and online logic (see Open questions).
- Parallel script runs, per-script retries, a dry-run mode, a dropdown or free selection of the run order.
- A job summary, artifact, notification or issue.
- Runs from a branch or pull request for testing a script change before merge.
- Running a script on more than one VM.

## Assumptions

- The VM is already set up by `vm-setup` (Docker present, swap, firewall). `vm-run` is a repeat tool, not a first-run tool. On a bare VM `runner.sh` stops at its Docker check.
- The `vm` environment already limits deployments to `main` (spec 002 FR-027), so a second layer exists behind the job guard.
- The manual run does not use `schedule`, so the helper's version-pin check (exit 27) never fires here. The 0-or-27 handling is copied anyway so the text stays identical.
- GitHub's limit on `workflow_dispatch` inputs is 25 at the time of writing; the plan confirms it.
- The manual run needs no `test` job: the code on `main` already passed `ci.yml` to merge.
- The 20-minute job timeout fits one script. A second slow script means the plan revisits the timeout, within the repo's cap of 20.

## Open questions for the owner

Both have a default the spec already uses. Change them only if you disagree.

1. **Drift test or shared code.** The spec copies the token and online lines into `vm-run.yml` and tests that the copy matches `vm-setup`. The alternative is to move those lines into one script or a reusable workflow that both jobs call. That removes the copy but edits `vm-setup` and the `tests/repo.sh` rules that read its steps, which you said to leave alone. Default: drift test.
2. **A wrong ref is skipped, not red.** A `vm-run` started from a feature branch shows a skipped job, which is easy to miss. A louder refusal needs a second job (in dilu-runner, no secret) that fails on non-main, so every run pays for one extra container start. Default: skipped job, plus the environment's own branch limit.

## Risks

- **Displaced runs.** GitHub holds one pending run per group and replaces an older pending run with a newer one, even with `cancel-in-progress: false`. A manual dispatch queued behind a running push can be replaced by a later push, and a manual dispatch can replace a pending automatic run. The automatic run's next push or Monday's schedule recovers it, but the owner should not dispatch while a deploy is pending. Mitigation: say so in the README.
- **Copy drift.** Two copies of the token logic rely on the test in AC-012. If the test is weakened, a fix to one copy misses the other.
- **More power in one click.** The workflow is a second route to the VM credentials. The guard, the environment, the boolean-only inputs and the lack of any free text hold the line; each has a test.
- **Silent skip** on a wrong ref (open question 2).
- **Allowlist growth.** Each script added widens what a write-access user can run on the VM. Review each addition for what the script does when run alone, out of order, or twice.
