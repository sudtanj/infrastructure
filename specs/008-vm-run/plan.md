# Implementation Plan: Run chosen VM scripts from a manual workflow

**Branch**: `008-vm-run` | **Date**: 2026-12-27 | **Spec**: [spec.md](./spec.md)

**Scope of this document**: plan only. No workflow, script or test is written here. [tasks.md](./tasks.md) holds one engineer brief per task. [quickstart.md](./quickstart.md) holds the live checks.

**Decisions applied from the lead** (they settle spec "Open questions"):

1. Copy the token, deploy and online lines into `vm-run.yml`. A drift test in `tests/repo.sh` fails when the copy differs from `ci.yml` `vm-setup`. `ci.yml` stays unchanged.
2. A wrong ref gives a skipped job, enforced by a job-level `if:` and by the `vm` environment's branch limit. No guard job.
3. The pending-run displacement in the shared `vm-setup` concurrency group is an accepted risk, with a README note.

**Test placement changes against the spec**: the spec puts AC-009 (allowlist and checkbox consistency) and AC-012 (drift) in `tests/vm-run.sh`. The lead put the drift test in `tests/repo.sh`, and AC-009 reads the same workflow text, so both move to `tests/repo.sh`. `tests/vm-run.sh` keeps the behaviour tests that run the step scripts against stubs (AC-002, 004 to 007, 011, 013, 015, 016).

## Summary

A new workflow `.github/workflows/vm-run.yml` has one trigger, `workflow_dispatch`, and one boolean input per allowed script. One job, `vm-run`, runs in the pinned dilu-runner image, in the `vm` environment, on `main` only, in the concurrency group `vm-setup`. It has three steps: the SHA-pinned checkout, a plain-bash step that turns the ticked inputs into a selection (and fails when nothing is ticked, before any secret loads), and a `dilu-env` step that requests the registration token if a ticked script needs one, then runs each selected script over `dilu-gcp-ssh` in allowlist order and stops at the first failure.

The allowlist is a small data file, `scripts/ci/vm-run.allow`, one line per script: input name, path, and `token` or `-`. It holds one line, for `scripts/vm/runner.sh`. The file order is the run order. `tests/repo.sh` keeps the file, the workflow inputs and the repository tree in step, and checks that the token, SSH and online lines in `vm-run.yml` match `vm-setup`.

Nothing else changes: `ci.yml`, `runner.sh`, `gh-runner-api.sh` and the existing `tests/repo.sh` rules stay as they are. Files touched: one new workflow, one new data file, one new test, additions to `tests/repo.sh`, a README section.

## Technical Context

**Execution Environment**: dilu-runner, pinned by digest, as in `ci.yml`. The VM side is `runner.sh` as spec 002 left it. Tests run in dilu-runner: bash 5.3 builtins only, no `jq`, coreutils, `curl`, `git`, `gpg` and no `command rm`.

**Language/Version**: GitHub Actions YAML with bash step scripts; bash tests.

**Secrets**: `BWS_ACCESS_TOKEN` only, a secret of the `vm` environment, on the `env:` of the `dilu-env` step. Bitwarden keys through `DILU_KEYS`, the same six as `vm-setup`: `GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME GH_RUNNER_PAT GH_RUNNER_REPO`.

**Dependencies**: `dilu-env`, `dilu-gcp-ssh`, `scripts/ci/gh-runner-api.sh` (all existing). No new action, tool or image.

**Testing**: `tests/vm-run.sh` (new, stubs) and `tests/repo.sh` (new rules and fixtures). `ci.yml` already runs every `tests/*.sh`. Live checks are in quickstart.

**Target Platform**: GitHub-hosted `ubuntu-24.04` host running the dilu-runner container; the 1 GB VM behind IAP SSH.

**Performance Goals**: result in under 5 minutes on a converged VM (SC-001).

**Constraints**: job `timeout-minutes` 20. The VM has 1 GB RAM: one SSH session at a time. No build, Docker or test run on the planning or engineering machine; CI runs the suites.

**Scale/Scope**: one VM, one allowlisted script today, at most 25 inputs (GitHub limit, see devops assessment).

## Constitution Check

| Principle | Result |
|-----------|--------|
| I. dilu-runner by digest | PASS. Same digest as `ci.yml` (existing `cross_check` fails on any other). Secrets through `dilu-env`, `DILU_KEYS` listed, `BWS_ACCESS_TOKEN` on that step only. |
| II. One CI secret | PASS. No other `secrets.` context. |
| III. Nothing private in logs | PASS with work. Token masked before use, response bodies never printed, `INPUTS_JSON` holds booleans only, step 2 prints script paths from the allowlist, not input text. |
| IV. Simplicity | PASS with two justified items (Complexity Tracking): the token-less transport branch and the allowlist file. |
| V. Tested changes | PASS. Every AC maps to a test; AC-020 and AC-021 are live, guarded by text checks in `tests/repo.sh` (AC-003, 010, 014). |
| VI. Public repo | PASS. Placeholders only; `tests/public.sh` stays green. |

Re-checked after design: no change.

## Project Structure

### Documentation (this feature)

```text
specs/008-vm-run/
├── spec.md
├── plan.md
├── tasks.md
└── quickstart.md
```

research.md, data-model.md and contracts/ are not needed: no unknown is left open (the two GitHub facts that need a live look are in Open risks), the only entity is the allowlist line, and the only interface is the workflow below.

### Source code

```text
.github/workflows/vm-run.yml     new   the workflow
scripts/ci/vm-run.allow          new   the allowlist (data, not executed)
tests/vm-run.sh                  new   behaviour tests with stubs
tests/repo.sh                    edit  vm-run.yml rules, allowlist consistency, drift test, fixtures
README.md                        edit  "Run a VM script by hand" section, Layout lines
```

Unchanged on purpose: `.github/workflows/ci.yml`, `scripts/vm/*.sh`, `scripts/ci/gh-runner-api.sh`, `tests/public.sh`, the constitution, `CLAUDE.md`.

## Architecture decision

**Chosen**: a separate workflow whose step scripts live in the YAML, plus a data-file allowlist.

- The step scripts stay in the workflow because `tests/repo.sh` and the drift test read workflow text, and the lead ruled out a shared script (decision 1). `tests/vm-run.sh` runs the same text by extracting the `run:` block of each step and evaluating it under stubs, so the tested text is the shipped text.
- The allowlist is a file, not YAML inside the workflow, so a test can swap in a fixture allowlist by replacing one path string, and adding a script is one data line.
- Step 2 hands the selection to step 3 through a file in `$RUNNER_TEMP`, not `GITHUB_OUTPUT` or `GITHUB_ENV` (both forbidden by AC-010). One parser, no second copy of the matching code.
- Stop-on-fail uses `set -e` plus an `ERR` trap that names the script. This keeps the SSH, token and online lines byte-equal to `vm-setup` (no `|| rc=$?` appended), so the drift test can compare them whole.
- Inputs reach the shell as one `env:` entry, `INPUTS_JSON: ${{ toJSON(inputs) }}`. The workflow has only boolean inputs (enforced), so the value holds names and `true`/`false`. Step 2 matches `"name": true` per allowlist line. A new script needs no new `env:` line.

**Rejected**:

| Alternative | Why not |
|-------------|---------|
| Reusable workflow or shared script for token and online logic | Edits `vm-setup` and its `tests/repo.sh` rules. The lead said leave them. |
| One env entry per input (`IN_RUNNER: ${{ inputs.runner_sh }}`) | A third place to edit per new script, and a test to keep it in step. `toJSON(inputs)` needs none. |
| Allowlist inside the workflow as a YAML or env block | Tests need a text-parse of the env block to swap in a fixture. A file path replacement is simpler. |
| Selection through `GITHUB_OUTPUT` | Forbidden by FR-013 and AC-010. |
| Step 3 recomputes the selection | Two copies of the match code. |
| `choice` input or free text script path | Spec non-goal. Free text is an injection surface. |
| A guard job that fails on non-main | Lead decision 2. Costs a second container start per run. |
| Add `workflow_dispatch` to `ci.yml` `vm-setup` | `tests/repo.sh` `dispatch` rule forbids it, and the owner ruled out changing `vm-setup`. |
| `needs: test` | Not applicable across workflows. `main` passed `ci.yml` to merge (spec Assumptions). |

## Interfaces

### Allowlist `scripts/ci/vm-run.allow`

One entry per line: `<input_name> <path> <token|->`, separated by single spaces. Blank lines and lines starting with `#` are ignored. The line order is the run order.

```text
# input_name  path  token|-
runner_sh scripts/vm/runner.sh token
```

Rules (checked by `tests/repo.sh`): `input_name` matches `^[a-z][a-z0-9_]*$`; `path` matches `^scripts/vm/[A-Za-z0-9_.-]+\.sh$` and is a regular file; the flag is `token` or `-`; no duplicate name or path; at most 25 entries; `setup.sh` and `boot.sh` are not listed (a test names them as forbidden for now; removing that test line is the review point when the owner wants them).

### Workflow `.github/workflows/vm-run.yml`

This is the frozen contract between tasks T001 to T005. The step texts are normative: tests extract and run them.

```yaml
name: vm-run

on:
  workflow_dispatch:
    inputs:
      runner_sh:
        description: scripts/vm/runner.sh (register or repair the self-hosted runner)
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
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:<digest copied from ci.yml>
      options: --user 1001
    steps:
      - uses: actions/checkout@<same 40-char SHA as ci.yml> # v7.0.1
        with:
          persist-credentials: false

      - name: Select scripts
        shell: bash --noprofile --norc -euo pipefail {0}
        env:
          INPUTS_JSON: ${{ toJSON(inputs) }}
        run: |
          sel=$RUNNER_TEMP/vm-run.sel
          : >"$sel"
          n=0
          while read -r name path takes; do
            [[ -z $name || $name == '#'* ]] && continue
            re="\"$name\":[[:space:]]*\"?true\"?"
            [[ $INPUTS_JSON =~ $re ]] || continue
            printf '%s %s\n' "$path" "$takes" >>"$sel"
            echo "vm-run: selected $path"
            n=$((n + 1))
          done <scripts/ci/vm-run.allow
          ((n > 0)) || { echo "vm-run: tick at least one script in the Run workflow form"; exit 1; }

      - name: Run the VM scripts
        shell: dilu-env bash --noprofile --norc -euo pipefail {0}
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
          DILU_KEYS: "GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME GH_RUNNER_PAT GH_RUNNER_REPO"
        run: |
          mapfile -t sel <"$RUNNER_TEMP/vm-run.sel"
          script=start
          trap 'rc=$?; echo "vm-run: $script failed with exit $rc" >&2' ERR
          need=0
          for e in "${sel[@]}"; do [[ $e != *' token' ]] || need=1; done
          pat=$GH_RUNNER_PAT; unset GH_RUNNER_PAT
          tok=; vrc=0
          if ((need)); then
            vrc=0; tok=$(GH_RUNNER_PAT=$pat scripts/ci/gh-runner-api.sh token) || vrc=$?
            ((vrc == 0 || vrc == 27)) || exit "$vrc"
            [[ -z $tok ]] || echo "::add-mask::$tok"
          fi
          for e in "${sel[@]}"; do
            script=${e% *}
            echo "vm-run: running $script"
            if [[ $e == *' token' ]]; then
              printf '%s\n%s\n%s\n' "$tok" "$GH_RUNNER_REPO" "$(<"$script")" |
                dilu-gcp-ssh --command 'sudo timeout -k 10 900 bash -c '\''set +x; IFS= read -r t; IFS= read -r r; export RUNNER_REG_TOKEN=$t RUNNER_REPO=$r; exec bash -c "$(cat)"'\'''
              GH_RUNNER_PAT=$pat scripts/ci/gh-runner-api.sh online
            else
              dilu-gcp-ssh --command 'sudo timeout -k 10 840 bash -c "$(cat)"' <"$script"
            fi
          done
          exit "$vrc"
```

Notes the engineer must keep:

- `n=$((n + 1))`, not `((n++))`: `((n++))` returns 1 when `n` is 0 and `set -e` kills the step.
- Write `[[ $e != *' token' ]] || need=1` (an `||` list), not `&& need=1`: a loop that ends on a false `&&` test returns 1, which is fragile under `set -e`.
- The `ERR` trap does not fire for the `|| vrc=$?` line or the `if` condition, which is wanted. It fires for the failing SSH pipeline (pipefail, so the SSH exit code) and for the `online` line; the shell then exits with that command's status.
- Paths and the allowlist path are repository text and trusted (main only, checked by tests). The input names are validated by `tests/repo.sh` to a safe character set, so the regex in step 2 cannot be injected.
- `INPUTS_JSON` may spell a boolean as `true` or `"true"` (the dispatch API sends strings). The regex accepts both. A missed match means nothing ticked and a fail-fast, the safe direction.
- Avoid the words `workflow_call`, `pull_request`, `schedule`, `push` as bare YAML keys or in comments, and `&x`, `*x`, `<<:` forms: `tests/repo.sh` scans line by line and fails closed on them.

### Shared lines and the drift test

After trimming leading whitespace, these eight lines of `vm-run.yml` MUST equal lines of the `vm-setup` job in `ci.yml`, in this order:

1. `pat=$GH_RUNNER_PAT; unset GH_RUNNER_PAT`
2. `vrc=0; tok=$(GH_RUNNER_PAT=$pat scripts/ci/gh-runner-api.sh token) || vrc=$?`
3. `((vrc == 0 || vrc == 27)) || exit "$vrc"`
4. `[[ -z $tok ]] || echo "::add-mask::$tok"`
5. the `printf '%s\n%s\n%s\n' ... |` line, with `$(<scripts/vm/runner.sh)` in `ci.yml` read as `$(<"$script")`
6. the `dilu-gcp-ssh --command 'sudo timeout -k 10 900 ...` line
7. `GH_RUNNER_PAT=$pat scripts/ci/gh-runner-api.sh online`
8. `exit "$vrc"`

Also equal: the `DILU_KEYS` value, the `shell:` line of the dilu-env step, the image line, the checkout line, `timeout-minutes`, and the `concurrency` group string. The failure message names the first line that differs and which file it came from, and prints the line text (workflow text is public, so printing it is safe). The token-less SSH line (`timeout -k 10 840`) is not in `vm-setup`'s runner session; it copies the `setup.sh` form and is not drift-tested.

### Behaviour contract (what `tests/vm-run.sh` relies on)

- Step names are exactly `Select scripts` and `Run the VM scripts`.
- Step 2 reads `INPUTS_JSON`, `RUNNER_TEMP` and the path `scripts/ci/vm-run.allow`; it writes `$RUNNER_TEMP/vm-run.sel` as lines `<path> <token|->`.
- Step 3 reads that file, `GH_RUNNER_PAT`, `GH_RUNNER_REPO`, and calls `scripts/ci/gh-runner-api.sh` and `dilu-gcp-ssh`. The test replaces the helper path text with a function name `stub_api`, and exports a function `dilu-gcp-ssh`.
- Exit codes: step 2 exits 1 on an empty selection. Step 3 exits with the helper's code (token step: 2, 20, 21, 22, 23, 25, 26; online: 24), with the SSH exit code (255, 124 and others), or with `vrc` at the end.
- Log lines the tests match: `vm-run: selected <path>`, `vm-run: running <path>`, `vm-run: <path> failed with exit <n>`, `vm-run: tick at least one script`.

### `tests/repo.sh` additions

A function `check_vm_run NAME TEXT CI_TEXT` runs on `.github/workflows/vm-run.yml` and fails (when the file is missing or a rule breaks) with a tag per rule. Rules, with the tag and the AC:

| Tag | Rule | AC |
|-----|------|----|
| `vmrun-trigger` | the only key under `on:` is `workflow_dispatch`; no `push`, `pull_request`, `schedule`, `workflow_call` | 001 |
| `vmrun-input` | every input has `type: boolean` and `default: false`; none other | 009, FR-002 |
| `vmrun-allow` | allowlist and inputs agree both ways; names and paths unique; each path a regular file; name and path patterns; flag value; at most 25 entries; `setup.sh` and `boot.sh` absent | 009 |
| `vmrun-if` | the job `if:` equals `github.ref == 'refs/heads/main'` after the usual quote and comment normalisation | 003 |
| `vmrun-env` | `environment: vm` | 014 |
| `vmrun-perms` | job and workflow `permissions` hold `contents: read` and nothing else | 014 |
| `vmrun-timeout` | `timeout-minutes` is an integer from 1 to 20 | 014 |
| `vmrun-checkout` | the first step is the SHA-pinned checkout with `persist-credentials: false` | 014 |
| `vmrun-concurrency` | the group string equals the `vm-setup` group read from `ci.yml`; `cancel-in-progress: false` | 008 |
| `vmrun-steps` | exactly three steps in the order checkout, `Select scripts`, `Run the VM scripts`; step 2 has no `BWS_ACCESS_TOKEN`, no `dilu-env`, no `dilu-gcp-ssh` | 002 |
| `vmrun-token` | `secrets.BWS_ACCESS_TOKEN` appears exactly once, as the `env:` entry of the step whose shell starts with `dilu-env` | 010 |
| `vmrun-expr` | no `${{` inside any `run:` block; the only `${{` outside is `INPUTS_JSON` (`toJSON(inputs)`), the token entry, and the `if:`; no `inputs.` and no `github.event.inputs` anywhere inside a `run:` block | 010 |
| `vmrun-github-file` | no `GITHUB_ENV`, `GITHUB_PATH`, `GITHUB_OUTPUT`, no `set -x`, no `xtrace`, no `upload-artifact` | 010 |
| `vmrun-quote` | `$GCP_`, `$GH_RUNNER_REPO` quoted, as for `vm-setup` | 010 |
| `vmrun-drift` | the shared lines above | 012 |
| `vmrun-keys` | `DILU_KEYS` equals the `vm-setup` list | 014 |

Existing generic rules already cover `vm-run.yml` because `scan_workflow` runs on every workflow: digest pin and cross-file digest equality, `secrets.` other than `BWS_ACCESS_TOKEN`, `id-token`, `vars.`, host key checking, YAML anchors and aliases, SHA pins, exec bits. Existing `vm-setup` rules stay: `vm_jobs` stays 1 (the job is named `vm-run`), and the `dispatch` rule still applies to the file that holds `vm-setup`.

Fixtures: `tests/repo.sh` builds them from the real `vm-run.yml` text (`vr=$(<.github/workflows/vm-run.yml)`), one mutation per rule, using the existing `mutate`/`must_fail` style. Drift fixtures change one word in either file's copy of each shared line. A passing fixture proves the real files pass.

### README section

"Run a VM script by hand" under "How it runs": how to open Actions, pick `vm-run`, tick scripts, run from `main`; the fixed order and stop-on-fail; nothing ticked fails fast; the skipped job on a wrong ref; the pending-run warning; the three-place edit to add a script (allowlist line, input block, README line). Two Layout bullets: the workflow and `scripts/ci/vm-run.allow`/`tests/vm-run.sh`.

## Complexity Tracking

| Item | Why | Simpler option rejected |
|------|-----|-------------------------|
| Token-less transport branch (`else` in step 3) | FR-003 and AC-015 require "takes the token" to be a per-script flag, and a second script will be token-less. Dead in production today, covered by a fixture allowlist. One line, copied from the `setup.sh` form. | Drop it and treat every script as token-taking: breaks AC-015 and FR-012. |
| Allowlist file | Lets tests substitute a fixture, and keeps "add a script" to one data line. | Inline in the workflow. |
| `ERR` trap | Keeps SSH and online lines byte-equal to `vm-setup`. | `|| rc=$?` on each call, which breaks the drift test. |
| `RUNNER_TEMP` handoff file | One parser, no forbidden outputs. | Recompute in step 3. |

## Implementation steps

Tasks are in tasks.md; this is the order.

- **S1 (parallel A)** T001, T002: `tests/vm-run.sh`. Needs only the contract above.
- **S1 (parallel B)** T003, then T004: `tests/repo.sh` rules, then the drift test (same file, so sequential).
- **S1 (parallel C)** T005: workflow and allowlist.
- **S1 (parallel D)** T006: README.
- **S2** T007: integrate. Push the branch, read the `test` job log, fix. Review that `git diff main -- .github/workflows/ci.yml` is empty (AC-017).
- **S3** T008 (owner): after merge, the two live dispatches and the settings check.

A, B, C and D touch different files and run in parallel once the contract is frozen. If a contract detail has to change during S1, the engineer who changes it updates plan.md in the same commit and tells the others.

## Test plan (what qa runs)

| Level | What | Where |
|-------|------|-------|
| Syntax | `bash -n` on the new and changed `.sh` | `ci.yml` test job (globstar loop) |
| Static | every rule in the table above, with a mutation fixture each, and the passing real-file case | `tests/repo.sh` |
| Static | no real identifier in any new file | `tests/public.sh` |
| Behaviour | step 2: none, one, all ticked, in any tick order, name-prefix inputs (`runner_sh` vs `runner_sh_2`), `"true"` string form, comments and blank lines in the allowlist | `tests/vm-run.sh` |
| Behaviour | step 3: order, stop on first failure (first, then second), one session per script, token requested only for token scripts, token masked first and absent from argv, every token-step exit code, SSH exit 255 and 124, online exit 24, `vrc` 27 ends non-zero after the scripts ran | `tests/vm-run.sh` |
| Diff | `ci.yml` unchanged against the base branch | review, T007 |
| Live | AC-020, AC-021, plus the nothing-ticked dispatch | quickstart, T008 |

No Docker, no network, no build in any static or behaviour test. qa must not run suites on the 1 GB VM; CI runs them in dilu-runner.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|------|---------------|-----------|-----------|------|
| Dispatch | ref is not `main` | job `if:` | job skipped, no secret | `vmrun-if`; live AC-021 |
| Step 2 | nothing ticked | `n == 0` | exit 1, message, no secret loaded | `vm-run.sh` select none |
| Step 2 | allowlist missing or unreadable | `done <file` fails under `set -e` | step fails before any secret | `vm-run.sh` missing allowlist |
| Step 2 | `$RUNNER_TEMP` not writable | `: >"$sel"` fails | step fails before any secret | live AC-020 (unverified path, see risks) |
| Step 3 | selection file missing | `mapfile` redirect fails | step fails, trap names `start` | `vm-run.sh` |
| Step 3 | Bitwarden down or key missing | `dilu-env` exits non-zero | job red, no SSH | existing `dilu-env` tests; not repeated |
| Token | PAT rejected, repo not found, GitHub failed, odd answer, repo public, repo is this one, bad input | exits 20 to 26, 2 | job fails with that code, no SSH, no body printed | `vm-run.sh` per code (AC-011) |
| Token | exit 27 | `vrc == 27` | continue, run scripts, exit 27 at the end | `vm-run.sh` |
| SSH | IAP down, VM unreachable, remote timeout | non-zero from `dilu-gcp-ssh` | trap names the script, later scripts skipped, exit code kept | `vm-run.sh` 255 and 124 (AC-016) |
| SSH | script fails on the VM | non-zero | same | `vm-run.sh` (AC-007) |
| Online | runner not online after the script | helper exit 24 | job red, later scripts skipped | `vm-run.sh` (AC-015) |
| Job | hangs | remote `timeout -k`, job `timeout-minutes: 20` | killed | `vmrun-timeout` |
| Concurrency | pending run replaced | GitHub | one pending run kept | accepted risk, README |
| Drift | `vm-setup` token lines edited, copy not | drift test | `tests/repo.sh` red, names the line | `vmrun-drift` fixtures |
| Allowlist | checkbox and entry disagree | `vmrun-allow` | `tests/repo.sh` red, names it | fixtures per case |
| Dispatch API | key that is not an input | GitHub | rejected before the job | none (GitHub behaviour) |

## Pre-mortem

Assume it shipped and broke. The five likeliest causes:

1. **A feature-branch dispatch reached the secret.** Prevented by the job `if:` (`vmrun-if`, exact text, fixtures for `main2`, `|| true`, a dropped clause), by the `vm` environment's branch limit set by the owner, and by the live AC-021 dispatch. A branch author can edit `vm-run.yml` on their branch and delete the `if:`; only the environment limit stops that. T008 makes the owner confirm the limit and read it back.
2. **Copy drift: someone fixes the token logic in `vm-setup` and the copy rots.** Prevented by `vmrun-drift` over eight lines, with a fixture per line. The test fails closed when it cannot find a shared line.
3. **A step script bug that tests miss because the real `dilu-env` shell and `RUNNER_TEMP` differ from the test.** Prevented by running the shipped text in the tests and by the live AC-020 dispatch before the owner relies on it. `set -e` traps (`((n++))`) are named in the contract.
4. **Wrong script order or an extra script runs.** Prevented by file-order iteration, tick-order permutation tests, and the name-prefix test (`runner_sh` against `runner_sh_2`).
5. **A secret in the log.** Prevented by `dilu-env` masking, the mask line before any use of the token, the token never in argv (it goes on a pipe), no `set -x`, no response bodies, and the first-10-runs read (SC-003).

## Invariants (qa turns these into property tests)

- I1: for every subset of a fixture allowlist and every tick order, the scripts run are exactly the ticked ones, each once, in file order.
- I2: an empty subset makes zero `dilu-gcp-ssh` calls and zero helper calls, and exits non-zero.
- I3: if script k exits non-zero, scripts k+1.. never start, and the exit code of the run is k's code.
- I4: the helper `token` mode is called zero times when no token script is selected, and at most once otherwise, before the first SSH call.
- I5: the token value never appears in any argv, and the `::add-mask::` line precedes every other use.
- I6: the PAT is unset from the step environment before the first SSH call.
- I7: `INPUTS_JSON` never reaches an `eval`, a `run:` expansion or a command line; step 2 only matches names that came from the allowlist file.
- I8: allowlist names and paths are unique, safe in character set, and every path is a regular file under `scripts/vm/`.
- I9: the set of checkboxes equals the set of allowlist names.
- I10: the eight shared lines of `vm-run.yml` equal those of `vm-setup`.
- I11: `ci.yml` is byte-identical to the base branch, and `vm_jobs` is 1.
- I12: `vm-run.yml` has no trigger but `workflow_dispatch`.

## feiyi-edge-cases checklist

- **Inputs**: handled. Zero ticked (`vm-run.sh` none), one, all, permutations; name-prefix clash; `true` and `"true"` forms; blank and comment lines in the allowlist; booleans only so no Unicode, NUL or newline value exists (`vmrun-input`); duplicates fail `vmrun-allow`; one over the 25 limit fails `vmrun-allow`.
- **State**: handled. First run on a bare VM: `runner.sh` stops at its Docker check, `vm-run` does not run `setup.sh` (README says so). Crash mid-run: `runner.sh` is idempotent, a repeat finishes it. Partial failure: scripts before the failing one stay applied, later ones do not run, the log names the failing one. Retry: safe. A stale selection file: step 2 truncates it first, and each job gets a fresh `RUNNER_TEMP`.
- **Time and concurrency**: handled with one accepted risk. Shared group, `cancel-in-progress: false`, one pending run kept (displacement accepted, README). Double click queues two runs, the second replaces the first pending one. Every call has a bound: helper 20 s with 2 retries and 24 online polls, remote `timeout -k`, job 20 minutes. Several slow token scripts can exceed 20 minutes in total; the job limit then ends the run and the remote `timeout` ends the session. No clock logic.
- **Resources**: handled. One SSH session at a time for the 1 GB VM. Log output is script names and `vm-runner:` lines. The selection file holds at most 25 lines.
- **Permissions and trust**: handled. Write access can dispatch; secrets reach only `main` through the job `if:` and the environment branch limit; the PAT is unset before SSH; inputs are booleans and pass only as one env value; paths come from the repository allowlist, not from the caller. No `pull_request` trigger, so a fork cannot run it.
- **UI**: handled. GitHub renders one unticked checkbox per script; a wrong ref shows a skipped job (accepted, README says to look for it); no custom UI.

## Assessments

Both assessments are a self-review by the planner on the lead's checklist. They have not been checked by a second reviewer.

### Devops assessment

| Item | Finding | Result |
|------|---------|--------|
| Runner image digest | `vm-run.yml` carries the digest `ci.yml` pins. The existing `cross_check` fails when any two workflows differ, and `ci.yml` has the digest in both of its jobs already. T003 adds a fixture with a different digest in `vm-run.yml`. A digest bump is one commit that edits three places (two in `ci.yml`, one here); the README line "update every pin" already says so. | Pass |
| Timeouts | Job `timeout-minutes: 20`, the repo cap. Remote `timeout -k 10 900` for token scripts (same as `vm-setup`), 840 for token-less. The helper bounds its own calls. One script fits; with more than one slow script the total can pass 20 minutes and the job limit cuts it. That is safe (remote `timeout` ends the session) and is revisited when a second script lands (spec Assumptions). | Pass |
| Concurrency | Group `vm-setup`, `cancel-in-progress: false`, job-level on both workflows. A manual run and a push run serialise. GitHub keeps one pending run per group, so a pending run can be replaced by a newer one. Accepted by the lead; README names it. A job skipped by `if:` should not enter the group (GitHub evaluates job `concurrency` for jobs that start); unverified, see risks. | Pass, accepted risk |
| Dispatch input limits | GitHub allows at most 25 top-level inputs per `workflow_dispatch` (raised from 10 in late 2025; recorded here from the spec and memory, not looked up, since the planning machine has no network) and a 65,535-character dispatch payload. Boolean inputs are far under the payload cap. `vmrun-allow` fails at 26 entries, so the owner learns it in a pull request. The engineer or owner confirms the number in GitHub's docs at T008. | Pass, number unverified |
| The Run workflow button | A `workflow_dispatch` workflow appears in the Actions UI only once the file is on the default branch. The first dispatch therefore happens after merge (the quickstart says so). | Note |
| Runner capacity | The job runs on a GitHub-hosted runner and holds one VM session; it does not touch the self-hosted runner's capacity. | Pass |
| Logs | Public. Only script paths and `vm-runner:` lines are added. | Pass |

Required changes folded in: the digest fixture (T003), the 25-entry limit test (T003), the README pending-run note (T006), the unverified concurrency and limit items in Open risks and in T008.

### Security assessment

| Item | Finding | Result |
|------|---------|--------|
| Who can dispatch | Anyone with write access to the repository. The owner is the only collaborator today (spec). No change to repository roles is made. A future collaborator with write access gains a route to the VM credentials, limited to allowlisted scripts. The README says so. | Pass, residual risk noted |
| `vm` environment secret | `BWS_ACCESS_TOKEN` is the only secret, in the environment, not the repository (constitution II, spec 002 FR-027). `vmrun-token` allows `secrets.BWS_ACCESS_TOKEN` once, on the `dilu-env` step; the existing generic rule rejects any other `secrets.` name. | Pass |
| Input interpolation | The only caller values are booleans. They enter as `INPUTS_JSON` through `env:`; the file never uses `${{ inputs.x }}` or `github.event.inputs` in a `run:` block (`vmrun-expr`). Step 2 builds its regex from allowlist names that `vmrun-allow` restricts to `[a-z0-9_]`. Script paths come from the allowlist and match `^scripts/vm/...sh$`, so no caller text reaches a shell word. | Pass |
| Booleans via env, never `${{ }}` in `run:` | Same rule. A mutation fixture adds `${{ inputs.runner_sh }}` to a run block and must fail. | Pass |
| Masking | `dilu-env` masks loaded values. The registration token gets `::add-mask::` before use (line 4 of the shared lines, drift-tested) and travels on a pipe, never argv. The PAT is unset before SSH. No `set -x`. The helper prints no response bodies (existing tests). | Pass |
| Non-main ref | Job `if:` skips the job, so no secret loads. The `vm` environment limits deployment to `main`, which is the real wall: a branch author can edit `vm-run.yml` on their branch (removing the `if:`) and dispatch it, and only the environment rule stops the secret. The owner confirms the rule in T008 and the plan treats it as a required control, not a nice-to-have. A tag ref also fails the `if:`. | Pass, depends on the owner setting |
| Supply chain | No new action or image. | Pass |
| Allowlist growth | Each new script runs as root on the VM for any write-access user. Review each addition for its behaviour when run alone, out of order or twice (spec Risks). `setup.sh` and `boot.sh` are barred by a test until the owner removes that line on purpose. | Pass |
| Handoff file | `$RUNNER_TEMP/vm-run.sel` holds paths from the allowlist, no secret. | Pass |
| Finding folded in | Add a fixture that edits the `if:` (the branch-author case) so the test makes the `if:` text immutable on `main`; add the `vmrun-quote` rule; add the 25-entry and character-set checks to `vmrun-allow`. | Folded into T003 |

## Assumptions not stated elsewhere

- The `vm` environment already has the secret and the branch limit (spec 002). T008 reads them back.
- `$RUNNER_TEMP` is writable by uid 1001 in the container, as the workspace is. Unverified; AC-020 proves it.
- `toJSON(inputs)` prints booleans as `true` and `false`. The regex accepts a quoted form too.
- The planner copied no digest, SHA or identifier into this plan; the engineer copies them from `ci.yml`.

## Rollout and rollback

**Rollout**: one pull request with all files. `ci.yml`'s `test` job runs the new tests. After merge the workflow appears in the Actions tab. The owner dispatches from `main` with `runner_sh` ticked (AC-020), then from a throwaway branch (AC-021), then with nothing ticked. SC-002 sets a 30-day review.

**Rollback**: revert the pull request. Nothing on the VM changes, the allowlisted script is idempotent, and `ci.yml` was never touched. To disable without a revert, the owner removes the `vm` environment's secret access for the workflow or disables the workflow in the Actions tab.

## Open risks

- **Displaced runs** in the shared group (accepted, README).
- **GitHub input limit** of 25 is from memory. A wrong number only moves the point where the test fails. Confirm at T008.
- **A skipped job and the group**: believed not to claim the concurrency group. If it does, a wrong-ref dispatch could displace a pending push run. Check once: dispatch from a branch while a push run is pending.
- **`RUNNER_TEMP` permissions** in the container job. AC-020 proves it. Fallback if it fails: a file under the workspace.
- **Copy drift** if someone weakens `vmrun-drift`. The fixtures per line make that visible in review.
- **`vm` environment branch limit** is an owner setting the tests cannot read. T008 records the read-back.
- **Dispatch through the API** sends boolean inputs as strings; the regex covers both, and an unticked run fails fast.
- **A token-less branch** runs in production only when a second script is added. The fixture covers it; the first real use is also its first live run.
