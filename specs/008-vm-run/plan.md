# Implementation Plan: Run chosen VM scripts from a manual workflow

**Branch**: `008-vm-run` | **Date**: 2026-12-27 | **Spec**: [spec.md](./spec.md)

**Scope of this document**: plan only. No workflow, script or test is written here. [tasks.md](./tasks.md) holds one engineer brief per task. [quickstart.md](./quickstart.md) holds the live checks.

> **Revision 2026-12-27 (critic and security review of commit 2b05198).** The critic's smaller design is adopted (S1 to S4): no allowlist file, no `toJSON(inputs)`, no handoff file, no `mapfile` or `ERR` trap, no token-less branch, no input-cap test, no `tests/vm-run.sh`. Critic B1 (no `scripts/...sh` path in the input description) and security H1, M2, M4, L6 and finding 3 are folded in; the table "Review findings" maps each to its place. Security failed the first plan; the second self-review is under "Security assessment".

**Decisions applied from the lead**:

1. Copy the token, deploy and online lines into `vm-run.yml`. A drift test in `tests/repo.sh` fails when the copy differs from `ci.yml` `vm-setup`. `ci.yml` stays unchanged.
2. A wrong ref gives a skipped job, enforced by a job-level `if:` and by the `vm` environment's branch limit. No guard job.
3. The pending-run displacement in the shared `vm-setup` group is an accepted risk, with a README note and the gate in quickstart step 4.

## Summary

A new workflow `.github/workflows/vm-run.yml` has one trigger, `workflow_dispatch`, and one boolean input per allowed script (today `runner`). One job, `vm-run`, runs in the pinned dilu-runner image, in the `vm` environment, on `main` only, in the concurrency group `vm-setup`. The job carries one `env:` line per input, `RUN_RUNNER: ${{ inputs.runner }}`. It has three steps:

1. the SHA-pinned checkout;
2. `Select scripts`, plain bash with no secret: `[[ $RUN_RUNNER == true ]] || { echo "vm-run: tick at least one script"; exit 1; }`;
3. `Run the VM scripts`, the `dilu-env` step: `vm-setup`'s run block, verbatim, minus the `setup.sh` line, wrapped in `if [[ $RUN_RUNNER == true ]]; then ... fi`.

Order is textual order. Stop-on-fail comes from `bash -euo pipefail`. `tests/repo.sh` holds every check: the trigger, boolean inputs, input-to-block consistency, scripts that exist, the guards, and a drift test that the shared lines still match `vm-setup`.

Nothing else changes: `ci.yml`, `runner.sh`, `gh-runner-api.sh` and the existing `tests/repo.sh` rules stay. Files touched: one new workflow, additions to `tests/repo.sh`, a README section.

## Technical Context

**Execution Environment**: dilu-runner, pinned by digest, as in `ci.yml`. Tests run in dilu-runner: bash 5.3 builtins only, no `jq`, coreutils, `curl`, `git`, `gpg`, and no `command rm`.

**Language/Version**: GitHub Actions YAML with bash step scripts; bash test.

**Secrets**: `BWS_ACCESS_TOKEN` only, a secret of the `vm` environment, on the `env:` of the `dilu-env` step. Bitwarden keys through `DILU_KEYS`, the same six as `vm-setup`: `GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME GH_RUNNER_PAT GH_RUNNER_REPO`.

**Dependencies**: `dilu-env`, `dilu-gcp-ssh`, `scripts/ci/gh-runner-api.sh` (all existing). No new action, tool or image.

**Testing**: additions to `tests/repo.sh`, which `ci.yml` already runs. Live checks are in quickstart.

**Constraints**: job `timeout-minutes` 20. The VM has 1 GB RAM: one SSH session at a time. No build, Docker or test run on the planning or engineering machine; CI runs the suites.

## Constitution Check

| Principle | Result |
|-----------|--------|
| I. dilu-runner by digest | PASS. Same digest as `ci.yml` (the existing cross-file digest check fails on any other). Secrets through `dilu-env`, `DILU_KEYS` listed, `BWS_ACCESS_TOKEN` on that step only. |
| II. One CI secret | PASS. No other `secrets.` context. |
| III. Nothing private in logs | PASS. Token masked before use, response bodies never printed, step 2 prints a fixed message. |
| IV. Simplicity | PASS. No new abstraction; Complexity Tracking is empty. |
| V. Tested changes | PASS with gaps: several ACs are live only (spec "Gaps against Principle V"); text checks in `tests/repo.sh` guard each. |
| VI. Public repo | PASS. Placeholders only. |

## Project Structure

```text
specs/008-vm-run/{spec,plan,tasks,quickstart}.md
.github/workflows/vm-run.yml     new   the workflow
tests/repo.sh                    edit  vm-run.yml rules, drift test, fixtures
README.md                        edit  "Run a VM script by hand" section, Layout line
```

Unchanged on purpose: `ci.yml`, `scripts/vm/*.sh`, `scripts/ci/gh-runner-api.sh`, `tests/public.sh`, the constitution, `CLAUDE.md`. research.md, data-model.md and contracts/ are not needed: no unknown is open and the only interface is the workflow below.

## Architecture decision

**Chosen**: a separate workflow with the allowlist in its own text, and one test file.

- A script's presence in the allowlist is its `if` block. Adding one is an input, an `env:` line, an `if` block and a term in the step-2 check. `tests/repo.sh` keeps the four in step.
- Inputs enter the shell as `env:` values that the scripts only compare with `== true`. No `toJSON`, no regex built from input names, no handoff file.
- The run step is `vm-setup`'s own text. The drift test makes that a checked fact, not a promise.
- Stop-on-fail is the shell flags. The run block is an exact allowlist of lines (`vmrun-runblock`), so nothing can turn it off or add a command by accident.

**Rejected**:

| Alternative | Why not |
|-------------|---------|
| Allowlist file, `toJSON(inputs)`, regex, `$RUNNER_TEMP` handoff, `mapfile`, `ERR` trap, token flag | Critic S1, S2: about 60 lines of machinery for one script, and a token-less branch nobody runs. Cut. |
| `tests/vm-run.sh` behaviour harness | Critic S4: it tests a shell the workflow does not have any more. The text checks and live checks cover the same ground. |
| Test of GitHub's 25-input cap | Critic S3: out of reach with a handful of scripts. |
| Reusable workflow or shared script for the token logic | Edits `vm-setup` and its rules. Lead said leave them. |
| A guard job that fails on non-main | Lead decision 2. |
| `workflow_dispatch` on `ci.yml` `vm-setup` | The `dispatch` rule forbids it and the owner ruled out changing `vm-setup`. |
| `needs: test` | Not available across workflows; `main` passed `ci.yml` to merge. |

## Interfaces

### Workflow `.github/workflows/vm-run.yml`

Frozen contract for T001 to T004. The step texts are normative. Copy the digest and the checkout SHA from `ci.yml`.

```yaml
name: vm-run

on:
  workflow_dispatch:
    inputs:
      runner:
        description: runner.sh (register or repair the self-hosted runner)
        type: boolean
        default: false

permissions:
  contents: read

jobs:
  vm-run:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    timeout-minutes: 20
    environment: vm
    concurrency:
      group: vm-setup
      cancel-in-progress: false
    permissions:
      contents: read
    env:
      RUN_RUNNER: ${{ inputs.runner }}
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:<digest copied from ci.yml>
      options: --user 1001
    steps:
      - uses: actions/checkout@<same 40-char SHA as ci.yml> # v7.0.1
        with:
          persist-credentials: false

      - name: Select scripts
        shell: bash --noprofile --norc -euo pipefail {0}
        run: |
          [[ $RUN_RUNNER == true ]] || { echo "vm-run: tick at least one script"; exit 1; }

      - name: Run the VM scripts
        shell: dilu-env bash --noprofile --norc -euo pipefail {0}
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
          DILU_KEYS: "GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME GH_RUNNER_PAT GH_RUNNER_REPO"
        run: |
          if [[ $RUN_RUNNER == true ]]; then
            pat=$GH_RUNNER_PAT; unset GH_RUNNER_PAT
            vrc=0; tok=$(GH_RUNNER_PAT=$pat scripts/ci/gh-runner-api.sh token) || vrc=$?
            ((vrc == 0 || vrc == 27)) || exit "$vrc"
            [[ -z $tok ]] || echo "::add-mask::$tok"
            printf '%s\n%s\n%s\n' "$tok" "$GH_RUNNER_REPO" "$(<scripts/vm/runner.sh)" |
              dilu-gcp-ssh --command 'sudo timeout -k 10 900 bash -c '\''set +x; IFS= read -r t; IFS= read -r r; export RUNNER_REG_TOKEN=$t RUNNER_REPO=$r; exec bash -c "$(cat)"'\'''
            GH_RUNNER_PAT=$pat scripts/ci/gh-runner-api.sh online
            exit "$vrc"
          fi
```

Notes for the engineer:

- The file carries the real digest and the real checkout SHA from `ci.yml`; the `<...>` text above is only the plan's way of saying "copy". A placeholder left in the file fails CI.
- The eight lines from `pat=` to `exit "$vrc"` are `vm-setup`'s lines, verbatim apart from indentation. Copy them from `ci.yml`; do not retype them. The `setup.sh` line is the only line of `vm-setup`'s run block left out.
- **B1**: the input `description:` holds `runner.sh` and no `scripts/` path. `tests/repo.sh`'s exec-bit scan reads every workflow line and `runner.sh` is mode 644, so a path in the description fails the whole test file.
- Avoid the words `push`, `pull_request`, `schedule`, `workflow_call` as YAML keys or in comments, and `&x`, `*x`, `<<:` forms: `tests/repo.sh` reads line by line and fails closed on them.
- `RUN_RUNNER` is only ever compared with `== true`. No input value is passed to a command, an `eval` or a path.
- Step 2 holds no secret, no `dilu-env`, no `dilu-gcp-ssh` and no `gh-runner-api`. A dispatch through the API sends the boolean as a string; `${{ inputs.runner }}` gives `true` or `false` either way.
- The final `exit "$vrc"` inside the `if` ends the step. That is right for one script.

### Adding the second script

An input `foo`, a job-level line `RUN_FOO: ${{ inputs.foo }}`, a term `|| $RUN_FOO == true` in the step-2 check, and a second `if [[ $RUN_FOO == true ]]; then ... fi` block after the first. Because the first block ends in `exit "$vrc"`, the second author moves that `exit` to the end of the step and the drift rule changes from "the last line is `exit "$vrc"`" to "the block is contiguous". The task that adds the script owns that change and its review; it is not built now (YAGNI). The first live use of order and stop-on-fail is that task's live check.

### `tests/repo.sh` additions

A function `check_vm_run NAME TEXT CI_TEXT`, run on `.github/workflows/vm-run.yml`, with these rules (tag, rule, AC):

| Tag | Rule | AC |
|-----|------|----|
| `vmrun-trigger` | the only key under `on:` is `workflow_dispatch` | 001 |
| `vmrun-input` | every input is `type: boolean` with `default: false`; its name matches `^[a-z]+$` (so `RUN_<X>` is the uppercased name); its description holds no `scripts/` text (B1) | 009, 010 |
| `vmrun-block` | for every input `x` in order: a job-level `RUN_X: ${{ inputs.x }}` line, a `$RUN_X == true` term in step 2, and an `if [[ $RUN_X == true ]]; then` line in step 3; and no `RUN_*` env line, term or `if` block without an input; blocks in input order | 004, 009 |
| `vmrun-script` | every `scripts/vm/<f>.sh` named in `vm-run.yml` is a regular file; `setup.sh` and `boot.sh` are not named; the block for input `<input>` names `scripts/vm/<input>.sh` (so `runner` maps to `scripts/vm/runner.sh`) | 009 |
| `vmrun-if` | the job `if:` equals `github.ref == 'refs/heads/main'` after the usual quote and comment normalisation | 003 |
| `vmrun-env` | `environment: vm` | 014 |
| `vmrun-perms` | job and workflow `permissions` hold `contents: read` and nothing else | 014 |
| `vmrun-timeout` | `timeout-minutes` is an integer from 1 to 20 | 014 |
| `vmrun-checkout` | the first step is the SHA-pinned checkout with `persist-credentials: false` | 014 |
| `vmrun-concurrency` | group equals the `vm-setup` group read from `ci.yml` (or `vm-run` after the M4 gate), `cancel-in-progress: false` | 008 |
| `vmrun-steps` | three steps in order: checkout, `Select scripts`, `Run the VM scripts`; step 2 has no `BWS_ACCESS_TOKEN`, `dilu-env`, `dilu-gcp-ssh`, `gh-runner-api`; step 2 holds the `== true \|\| { echo ...; exit 1; }` check; step 2's shell line is `bash --noprofile --norc -euo pipefail {0}` | 002, 007 |
| `vmrun-token` | `secrets.BWS_ACCESS_TOKEN` appears once, as the `env:` of the step whose shell starts with `dilu-env` | 010 |
| `vmrun-expr` | no `${{` inside a `run:` block; `${{ inputs.` only on job-level `RUN_*` lines | 010 |
| `vmrun-github-file` | no `GITHUB_ENV`, `GITHUB_PATH`, `GITHUB_OUTPUT`, `set -x`, `xtrace`, `upload-artifact` | 010 |
| `vmrun-runblock` | the non-blank lines of step 3's `run:` block are exactly, per block in input order: `if [[ $RUN_<X> == true ]]; then`, the 8 shared lines (trimmed, in order, with `scripts/vm/runner.sh` read as `scripts/vm/<input>.sh`), and `fi`. Any other line, including a comment, fails and is named (security low-1, finding 3) | 007, 012 |
| `vmrun-drift` | see below | 012, 013, 015 |

Existing generic rules already cover `vm-run.yml` because `scan_workflow` runs on every workflow: digest pin and cross-file digest equality (AC-014 digest), `secrets.` names, `id-token`, `vars.`, host key checking, YAML anchors and aliases, SHA pins, exec bits. The `vm-setup` rules stay: `vm_jobs` stays 1 (the job is named `vm-run`) and the `dispatch` rule still applies to the file holding `vm-setup`.

**Drift test.** Take the `vm-setup` run block from `ci.yml` and drop blank lines and the line that holds `scripts/vm/setup.sh`. Trim leading and trailing whitespace on what is left (eight lines). These must appear, trimmed, in order and contiguously, in the `Run the VM scripts` step of `vm-run.yml`. On a miss, print `vmrun-drift: <first missing or differing line>` with the line text (workflow text is public). `DILU_KEYS`, the dilu-env `shell:` line and the concurrency group use the same compare helper.

**What the drift test is.** It catches accidental drift: someone fixes `vm-setup` and forgets the copy, or the reverse. It does not stop a person who edits the workflow and the test together. Review and the `main` ruleset (pull request required, `test` required, no bypass) are the real control (quickstart 1).

**Fixtures** (about ten, each built from the real `vm-run.yml` text by one mutation, in the file's `mutate`/`must_fail` style):

1. a `push` trigger added (`vmrun-trigger`);
2. a `string` input (`vmrun-input`);
3. an input with no `RUN_` env line or `if` block (`vmrun-block`);
4. the job `if:` weakened with `|| true` (`vmrun-if`);
5. `environment: prod` (`vmrun-env`);
6. `scripts/vm/setup.sh` named in the run step (`vmrun-script`);
7. `${{ inputs.runner }}` inside a `run:` block (`vmrun-expr`);
8. a `scripts/vm/runner.sh` path in the input description (`vmrun-input`; B1);
9. one word changed in a shared line, and, as a second fixture, one shared line removed (`vmrun-drift`);
10. an extra `echo "$GCP_SA_KEY"` line inside the `if` block (`vmrun-runblock`).

Rules without their own fixture (`vmrun-concurrency`, `vmrun-timeout`, DILU_KEYS) use the compare helper or the existing helpers that fixtures 9 and the existing `vm-setup` fixtures already exercise. Keep every existing fixture passing.

### README section

"Run a VM script by hand" under "How it runs": Actions, `vm-run`, Run workflow, ref `main`, tick scripts; the order and stop-on-fail; nothing ticked fails fast; a wrong ref shows a skipped job; `vm-run` does not run `setup.sh`; anyone with write access can dispatch; the shared group keeps one pending run, so a dispatch can replace a pending push run (and the reverse): do not dispatch while a deploy is pending, and after any dispatch check that `vm-setup` has run since the last push to `main`; to add a script: one input, one `env:` line and one `if` block (with its step-2 term). One Layout bullet for the workflow.

## Complexity Tracking

Empty. The critic's cuts removed every item the first plan listed.

## Implementation steps

- **S1 (parallel)**: T001 then T002 (`tests/repo.sh`, same file, sequential); T003 (workflow); T004 (README).
- **S2**: T005 integrate: push, read CI, review the diff, read `runner.sh` for the token path (L6).
- **S3**: T006 (owner), after merge: settings read-back, H1 check, live dispatches (quickstart).

## Test plan (what qa runs)

| Level | What | Where |
|-------|------|-------|
| Syntax | `bash -n` on `tests/repo.sh` | `ci.yml` test job |
| Static | every rule in the table, the ten fixtures, the passing real-file case | `tests/repo.sh` |
| Static | no real identifier in any new file | `tests/public.sh` |
| Diff | `ci.yml` unchanged against the base branch | review, T005 |
| Live | AC-020, 021, 022, nothing-ticked run, the M4 gate | quickstart, T006 |

### Trace of acceptance criteria that lost their behaviour test

| AC | Before | Now |
|----|--------|-----|
| 002 | stub run of the select step | static text rules (`vmrun-steps`); live quickstart 5 |
| 004 | stub call order | static block order (`vmrun-block`); live when a second script exists |
| 005, 006 | stub transport | live only |
| 007 | stub failure on entry 1 and 2 | static flags and exact lines (`vmrun-steps`, `vmrun-runblock`); live when a second script exists |
| 011 | stub helper per exit code | static verbatim lines (`vmrun-drift`); helper codes already tested in `tests/runner-api.sh`; optional live with an expired PAT |
| 013 | stub mask order | static (the mask line is in the contiguous block, before the `printf`) |
| 015 | stub online, token-less fixture | online line static (verbatim); live AC-020; second clause dropped with the token flag |
| 016 | stub exit 255 and 124 | static flags; live only |
| 009 | 25-input and file fixtures | 25-input test dropped (S3); the rest static |

**Live only**: AC-005, AC-006, AC-016 (behaviour), AC-011 (behaviour), AC-020, AC-021, AC-022. Static plus live: AC-002, AC-004, AC-007. Static only through the verbatim lines: AC-013, AC-015. Dropped: AC-015's second clause, the 25-input part of AC-009.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|------|---------------|-----------|-----------|------|
| Dispatch | ref is not `main` | job `if:` | job skipped, no secret | `vmrun-if`; live AC-021 |
| Dispatch | branch copy has the `if:` removed | `vm` environment branch rule | GitHub refuses before any step | live AC-022 |
| Step 2 | nothing ticked | `[[ ... == true ]]` fails | exit 1, message, no secret loaded | `vmrun-steps`; live |
| Step 3 | Bitwarden down or key missing | `dilu-env` exits non-zero | job red, no SSH | existing `dilu-env` behaviour |
| Token | PAT rejected, repo not found, GitHub failed, odd answer, repo public, repo is this one, bad input | exit 20 to 26, 2 | step exits with that code, no SSH | verbatim lines; helper tests |
| Token | exit 27 | `vrc == 27` | continue, run, exit 27 at the end | verbatim lines |
| SSH | IAP down, VM unreachable, remote timeout, script fails | non-zero (pipefail) | step stops with that code | flags static; live |
| Online | runner not online | helper exit 24 | step red | verbatim line; live |
| Job | hangs | remote `timeout -k`, `timeout-minutes: 20` | killed | `vmrun-timeout` |
| Concurrency | pending run replaced; skipped job takes the group | GitHub | one pending run kept | accepted; gate quickstart 4 |
| Drift | `vm-setup` lines edited, copy not | drift test | `tests/repo.sh` red, names the line | fixture 9 |
| Input/block | input without block, or reverse | `vmrun-block` | `tests/repo.sh` red | fixture 3 |
| Dispatch API | key that is not an input | GitHub | rejected before the job | none |

## Pre-mortem

Assume it shipped and broke. The five likeliest causes:

1. **A branch dispatch reached the secret.** Prevented by the `if:` (fixtures for a weakened guard), by the `vm` environment limited to exactly `main`, and by the live H1 check (a branch with the `if:` removed must be refused). The environment rule is the real wall and the owner sets it.
2. **Drift or a deliberate weakening of the copy.** The drift test names accidental drift. A deliberate change passes only through a pull request that edits workflow and test together; the ruleset (no bypass) and review stop it.
3. **`tests/repo.sh` red from the first push.** Cause: a path in the input description (B1), or a YAML form the line parser rejects. Prevented by the B1 rule and fixture, the note on forbidden forms, and the CI run in T005 before merge.
4. **A wrong click displaces a push deploy.** A dispatch replaces a pending `vm-setup` run. Accepted; README note; the quickstart 4 gate moves `vm-run` to its own group if a skipped job claims the shared one.
5. **A secret in the log.** Prevented by `dilu-env` masking, the mask line in the verbatim block before the token is used, the token on a pipe not argv, no `set -x`, and a one-time read of `runner.sh` (L6) that it passes the token to registration unchanged, so exact-value masking holds. SC-003 reads the first ten runs.

## Invariants (qa turns these into property tests)

- I1: for every input `x` there is exactly one `RUN_X` env line, one step-2 term and one `if` block, and no other `RUN_*` exists.
- I2: step 2 never mentions a secret, `dilu-env`, `dilu-gcp-ssh` or the helper.
- I3: every shared line of `vm-setup` appears in order and contiguously in the run step.
- I4: the run block holds only the `if` lines, the shared lines and `fi`; any extra line fails.
- I5: both shell lines carry `-euo pipefail`; an input name matches `^[a-z]+$` and its block names `scripts/vm/<input>.sh`.
- I6: every input is a boolean; no `${{ inputs.` outside job-level `RUN_*` lines.
- I7: every `scripts/vm/*.sh` named is a file; `setup.sh` and `boot.sh` are never named.
- I8: the only trigger is `workflow_dispatch`; `ci.yml` is byte-identical to the base branch; `vm_jobs` is 1.
- I9: the job `if:` is exactly the `main` guard.

Property tests are mutation loops over these in `tests/repo.sh`: for each, one mutation of the real text must fail with the named tag.

## feiyi-edge-cases checklist

- **Inputs**: handled. Zero ticked: step 2 (`vmrun-steps`, live quickstart 5). Booleans only, so no Unicode, NUL, newline or length (`vmrun-input`). Values are only compared, never executed. Duplicate or unknown inputs: `vmrun-block`. GitHub's input cap: not tested, out of reach (S3).
- **State**: handled. First run on a bare VM: `runner.sh` stops at its Docker check; `vm-run` does not run `setup.sh`. Crash or failure mid-run: `runner.sh` is idempotent, a repeat finishes it. Retry: safe. No file handoff, so no stale state between steps.
- **Time and concurrency**: handled with one accepted risk (displacement, gate quickstart 4). `cancel-in-progress: false`. Double click queues two runs, the second pending replaces the first. Every call is bounded: helper 20 s with 2 retries and 24 polls, remote `timeout -k`, job 20 minutes. No clock logic.
- **Resources**: handled. One SSH session at a time; the log carries script output lines only.
- **Permissions and trust**: handled. Write access dispatches; the secret reaches `main` only (`if:` plus environment limit, proven by H1). Inputs are booleans through env. No `pull_request` trigger. Residual risk: a write-access user can run the allowlisted scripts as root on the VM; review each addition.
- **UI**: handled. One unticked checkbox per script; a wrong ref shows a skipped job (README).

## Assessments

Both are a self-review by the planner on the lead's checklist, redone after the critic and security findings. A second reviewer has not seen them.

### Devops assessment

| Item | Finding | Result |
|------|---------|--------|
| Runner image digest | `vm-run.yml` carries the digest `ci.yml` pins; the existing `cross_check` fails when two workflows differ. A bump is one commit across `ci.yml` (two places) and `vm-run.yml` (one), as the README already says. | Pass |
| Timeouts | Job `timeout-minutes: 20`, the repo cap. Remote `timeout -k 10 900`, copied. The helper bounds its calls. | Pass |
| Concurrency | Group `vm-setup`, `cancel-in-progress: false`, job-level on both workflows. GitHub keeps one pending run per group (displacement accepted). If a skipped `vm-run` job takes the group, `vm-run` moves to its own group. The README says to confirm after any dispatch that `vm-setup` ran since the last push. | Pass, gated |
| Dispatch input limits | GitHub caps `workflow_dispatch` inputs (25 at the time of writing, from memory) and the dispatch payload (65,535 characters). One boolean per script is far below both. No test (S3). | Pass |
| Run workflow button | Appears only once the file is on the default branch, so every live check follows the merge. | Note |
| Runner capacity | The job runs on a GitHub-hosted runner and holds one VM session. | Pass |
| Logs | Public. Only a fixed message and `vm-runner:` lines are added. | Pass |

### Security assessment

First pass failed. Second pass:

| Item | Finding | Result |
|------|---------|--------|
| Dispatch limited to write access | GitHub's rule. The owner is the only collaborator. | Pass, residual risk noted |
| `vm` environment secret | `BWS_ACCESS_TOKEN` only, in the environment (`vmrun-token`; the generic rule rejects any other `secrets.` name). | Pass |
| No input interpolated into a shell | `${{ inputs.* }}` appears only on a job-level `RUN_*` env line (`vmrun-expr`). The shell only compares it to `true`. | Pass |
| Booleans through env | Same. Fixture 7 must fail. | Pass |
| Masking | `dilu-env` masks loaded values; the token is masked before use (verbatim block); no `set -x`; no response bodies. L6: read `runner.sh` once to confirm it sends the token to registration unchanged. | Pass after T005 read |
| Non-main ref (H1) | The `if:` skips the job. The environment limited to exactly `main` is the real wall, because a branch author can edit the workflow file. H1 adds a live check: dispatch a branch with the `if:` removed and expect GitHub to refuse. Owner settings listed in quickstart 1. | Pass after live check |
| M2 handoff file | Moot: the smaller design has none. | Closed |
| M4 concurrency | Gate in quickstart 4: a branch dispatch while a push run is pending. If the skipped job takes the group, move to group `vm-run`. README note kept. | Open, gated |
| Finding 3 (weakening the copy) | `vmrun-runblock`: step 3's run block may hold only the `if` line, the 8 shared lines and `fi`. Drift test catches accidental drift only; review and ruleset are the control. | Folded in |
| Least privilege | `GH_RUNNER_PAT` scoped to the runner repository (Administration only); the service account IAP-SSH only. Owner read-back in quickstart 1. | Owner check |
| Supply chain | No new action or image. | Pass |

## Review findings

| Finding | Where it lands |
|---------|----------------|
| Critic B1 (path in description) | `vmrun-input` rule, fixture 8, contract note, spec FR-002 |
| Critic S1 to S4 | whole plan; spec Clarifications, FR-003, FR-004, ACs |
| Security H1 | quickstart 2, AC-022, T006 |
| Security M2 | closed, handoff file removed |
| Security M4 | quickstart 4 gate, FR-010, README, T004, T006 |
| Security L6 | T005 read of `runner.sh`, spec Assumptions |
| Security finding 3, low-1 | `vmrun-runblock` (exact line allowlist replaced the token list), drift wording |
| Critic nits 1 to 5 | tasks.md `${{` criterion, fixture numbering, `^[a-z]+$` and `scripts/vm/<input>.sh` mapping, whole-word matching moot, T003 copies the real digest |

## Rollout and rollback

**Rollout**: one pull request with all files. The `test` job runs the new rules. After merge the owner follows the quickstart: settings read-back, the H1 branch, the `main` dispatch, a non-main dispatch with the M4 gate, a nothing-ticked dispatch. SC-002 sets a 30-day review.

**Rollback**: revert the pull request. Nothing on the VM changes, `runner.sh` is idempotent and `ci.yml` was never touched. To disable without a revert, disable the workflow in the Actions tab.

## Open risks

- **Displaced runs** in the shared group (accepted, README, gate).
- **Skipped job and the group**: unverified; quickstart 4 decides group `vm-setup` or `vm-run`.
- **Drift test is weak against a deliberate change.** Review and the `main` ruleset are the control; the owner confirms the ruleset (quickstart 1).
- **Environment branch limit** is an owner setting the tests cannot read; quickstart 1 and 2 check it.
- **Line parser** in `tests/repo.sh` may reject a YAML form; T005 finds out from CI.
- **Token masking** relies on `runner.sh` not transforming the token (L6, T005).
- **Second script** needs a small rewrite of the wrapped block's final `exit` and the drift rule (see "Adding the second script"). Owned by that change.
