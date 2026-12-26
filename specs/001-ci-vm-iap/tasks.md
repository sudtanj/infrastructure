# Tasks: CI presetup on the GCP VM over IAP SSH

**Input**: [plan.md](./plan.md), [spec.md](./spec.md), [research.md](./research.md), [quickstart.md](./quickstart.md)

**Tests**: Requested. Constitution Principle V maps every acceptance criterion (AC-xxx in spec.md) to a test. Test tasks come before the code they check.

**Organization**: grouped by user story. Plan steps S1 to S7 are the pull requests; each task names its step.

## Format: `[ID] [P?] [Story] [OWNER?] Description`

- **[P]**: can run in parallel (different files, no open dependency).
- **[Story]**: US1 to US5 from spec.md.
- **[OWNER]**: only the owner can do it by hand (GCP, Bitwarden, GitHub settings, live checks). No agent can. An agent never marks these done; the owner reports the result and an agent writes it back into the docs.
- **Agent tasks** have no marker.

## Rules that apply to every task

- Principle VI: no secret, key, token, private IP, personal email or real identifier (project ID, VM name, secret ID, account email) in any file, test, fixture, commit message or PR text. Use placeholders. The only planned exception is the four Bitwarden secret IDs in `.github/workflows/ci.yml` (T018 and T019), and only with the owner's recorded override.
- The dev machine has 1 GB: no docker, builds or test runs there. Agents check with `bash -n`; the `test` job runs the suites in CI.
- Tests use bash builtins only (dilu-runner has no `grep`, `sed` or coreutils).
- Prose: no em dashes, no filler.

## Phase 1: Setup

- [ ] T001 [OWNER] Create the Bitwarden project and a machine account scoped to it, used only by this pipeline. Keep the access token out of every file and chat. Plan S5, quickstart steps 0 to 2.
- [ ] T002 [OWNER] [P] Run the bare-runner spike on a throwaway branch: `gcloud --version` and `ssh -V` on `ubuntu-24.04` with no `container:`. Record the result in `specs/001-ci-vm-iap/research.md` (an agent writes it back). Decides owner decision 11 and U6, U7. Delete the branch afterwards. Plan S5.
- [ ] T003 [OWNER] [P] Read the README of the `bitwarden/sm-action` version to pin: does it accept secret names or only IDs (U15)? Record the answer in `research.md`. Names: no ID enters the repo and T018 needs no override. IDs only: the owner writes the override at T024. Plan section "Public repository".
- [ ] T004 [OWNER] [P] Check the organisation policy on service account key creation (U17). If blocked, stop and choose the WIF fallback (owner decision 13). Plan S5, quickstart V10.

## Phase 2: Foundational (blocks every story)

**Goal**: the rules exist and are enforced before any workflow or script lands. Plan S1 and S2.

- [ ] T005 Write `tests/public.sh`: bash builtins only; walk all files with `globstar` and `dotglob`, skip `.git/`; flag private-key headers, the key file's private key field and its account type field, UUID-shaped strings (allowlist: mapping lines of the form `<id> > <KEY>` for the four keys, in `.github/workflows/ci.yml` only, with a comment citing the override), token shapes, private IPv4, and emails except `noreply@anthropic.com` and `*@users.noreply.github.com`. Print `FAIL file:line rule`, never the matched text. Build patterns from fragments so the file does not match itself. Include a self-test that feeds run-time-built strings to the line-check function. Covers: Principle VI, I14 to I16. Test: itself (self-test) plus `bash -n`.
- [ ] T006 [P] Rewrite the job tracker in `tests/repo.sh`: a line-based tracker by job name replaces the global `runs-on` versus `image:` count; dilu-runner digests must all match; the gcloud image must be `@sha256:` pinned, appear once and sit in the job named `vm-setup`; fail closed on `<<:`, anchors, aliases and flow-style job maps; forbid `id-token`, `vars.`, `pull_request_target`, `strict-host-key-checking=no`, `StrictHostKeyChecking=no`; limit `secrets.` to `BWS_ACCESS_TOKEN` and, in `vm-setup`, to the `access_token:` line of the `sm-action` step; allow `credentials_json` only as `${{ env.GCP_SA_KEY }}`; require 40-character SHA pins for third-party actions; require in `vm-setup`: `environment: vm`, the main guard `if`, `needs: test`, concurrency group with `cancel-in-progress: false`, `timeout-minutes` at most 15, no `upload-artifact`, no `${{` inside `run:`. Keep the `ponytail` note and add that these are text checks. Covers: AC-004, AC-005, AC-009, AC-010, AC-012, AC-016, I1 to I5. Test: `tests/repo.sh` passes on the current `ci.yml` and fails on each violation (use run-time-built text or small fixtures in `tests/fixtures/` that hold no secret-shaped string). Plan S2.
- [ ] T007 [P] Write `tests/vm-setup.sh`: checks on `scripts/vm/setup.sh` structure (top level only comments, `main() {` and a last line `main "$@"`; `main` starts with `umask 077` then the lock, `flock -n 9` with `exit 75`; last is `say ok`; `set -euo pipefail`; no `set -x`, `env` or `printenv`; CI channel written only through `say`; under 65536 bytes), the job command text (`--tunnel-through-iap`, `--strict-host-key-checking=yes`, `--ssh-key-expire-after`, `timeout -k 10 840`, `shell: bash`, `tee`, the `vm-setup: ok` check, no `&`, `nohup`, `start-iap-tunnel`, retry only on 255 or 4xxx before `vm-setup: start`, at most 3 attempts), and T-trunc: every proper prefix cut inside `main` fails `bash -n`. Covers: AC-006, AC-007, AC-008, AC-014, AC-017, I6, I8, I9, I12. Test: the suite itself, red until T012 and T019 land. Plan S2.
- [ ] T008 Amend `.specify/memory/constitution.md` to 1.1.0: Principle I, III and V bullets, new Principle VI with the exact text in plan.md, the Governance line on reviewing PR text and commit messages, version `1.1.0`, `Last Amended` set to the merge date. Merge with T005 or after it. Covers: FR-014. Test: `tests/repo.sh` and `tests/public.sh` stay green. Plan S1.
- [ ] T009 [P] Update `.specify/templates/plan-template.md` (Execution Environment paragraph, gate list with the exception row and a Principle VI row), `CLAUDE.md` ("Every CI job" sentence) and `README.md` (How it runs, Layout, a Public repository note). Covers: FR-014. Test: reviewer reads the diff; `tests/public.sh` green. Plan S1.
- [ ] T010 Open the foundational pull request (T005 to T009). Its description restates Principle VI and states that no value from GCP or Bitwarden appears in it. [OWNER] merges after green CI and a review of the commit messages for identifiers.

**Checkpoint**: `main` has constitution 1.1.0 and four checks that fail closed.

## Phase 3: User Story 5 - Set up and rotate without guesswork (P2, built first because the owner setup blocks every live check)

**Goal**: `scripts/gcp/bootstrap.sh` prepares GCP for a VM, repeatably. **Independent test**: `tests/bootstrap.sh` against a stub `gcloud`.

- [ ] T011 [P] [US5] Write `tests/bootstrap.sh`: no arguments prints usage, exits 2, stub never called; all-present stub gives no create, enable or write call and exit 0; all-missing stub creates each item once in the documented order; the key text never appears on stdout or stderr and the key file at the repo root holds it as one line; the script file has `set -euo pipefail`, `umask 077`, no `delete` call, and a describe or list call before each `create`. Covers: AC-018, I13. Test: itself, red until T013. Plan S4.
- [ ] T012 [P] [US1] Write `scripts/vm/setup.sh` per the VM script contract: only comments, `main() { ... }` and `main "$@"`; `flock -n 9` lock line with `exit 75`; `exec 3>&1 >>/var/log/vm-setup.log 2>&1`; `set -euo pipefail` and an ERR trap printing `vm-setup: failed <step> line <n>`; `say start`; one idempotent step that writes a version marker file and prints `changed` or `unchanged`; `say ok` last. No secrets, no network, no stdin read. Covers: AC-006, AC-008, AC-014, FR-002, FR-004, FR-009. Test: `tests/vm-setup.sh` (T007), `bash -n`. Plan S3.
- [ ] T013 [US5] Write `scripts/gcp/bootstrap.sh PROJECT_ID ZONE VM [--new-key] [--allow-broad-vm-sa]` per the bootstrap contract: usage and exit 2 before any `gcloud` call; steps 1 to 9 (self-login, OS Login and the vm-runner switch with its `Continue? [y/N]` prompt included) with check-before-create and `bootstrap: <step> created|present`; list but never delete open port 22 rules; OS Login lock-out warning before the OS Login change; key written with `umask 077` to `gcp-sa-key.json` at the repo root (gitignored), rewritten as one line, never printed, never overwritten, and left for the owner to delete after the upload to Bitwarden; bash builtins, `rm` and `gcloud` only. No project ID, VM name or email in the file. Covers: AC-018, FR-005, FR-013, FR-017, FR-019. Test: `tests/bootstrap.sh` (T011). Plan S4.
- [ ] T014 [US5] Pull request for T011, T012, T013 (plan S2 to S4). Description lists which AC each test covers.
- [ ] T015 [OWNER] [US5] In Google Cloud Shell, run `git clone https://github.com/sudtanj/infrastructure && cd infrastructure && bash scripts/gcp/bootstrap.sh PROJECT_ID ZONE VM`, then store `GCP_SA_KEY` (one line), `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME` in Bitwarden, grant the machine account read on those four only, (the bootstrap writes the key as one line to `gcp-sa-key.json` at the repo root; delete the file after the upload). Follow quickstart steps 3 to 5. Covers: AC-018 live, FR-005, FR-006, FR-013.
- [ ] T016 [OWNER] [US5] Run checks V1 to V4 and V10 from quickstart.md (tunnel works, exit code passes through, host key verified, bootstrap re-run creates nothing). An agent writes the results, the working role bindings, the `--command` quoting and the `iap_tunnel` syntax back into `quickstart.md` and `research.md`, using placeholders. Covers: U1 to U4, U11, U17, AC-018 live.
- [ ] T017 [OWNER] [US5] Create the GitHub Environment `vm` (deployment branches limited to `main`) holding the secret `BWS_ACCESS_TOKEN`, and the ruleset on `main` (pull request and `test` check required, no force push, no deletion, no bypass actors). Quickstart step 5. Covers: FR-007, FR-015, AC-015.

**Checkpoint**: GCP, Bitwarden and GitHub are ready; the VM script and the bootstrap are on `main`.

## Phase 4: User Story 1 - Converge the VM on every merge (P1)

**Goal**: a push to `main` runs the script on the VM and the job result is true. **Independent test**: `tests/vm-setup.sh` and `tests/repo.sh` on the workflow text; live run of the job.

- [ ] T018 [OWNER] [US1] Decide U15 and record it. If T003 found names only, nothing to record. If IDs are needed, write the override in the PR description of T019: the instruction quoted, covering the four Bitwarden secret IDs in `.github/workflows/ci.yml` and nothing else. If the owner declines, ask the EM for the option (b) variant with a Complexity Tracking row for `bws`. Real IDs are handed to the agent for the PR only through the owner's own commit or a local edit; they never go in chat, docs or commit messages.
- [ ] T019 [US1] Add the `vm-setup` job to `.github/workflows/ci.yml` (redefined 2026-12-26): dilu-runner image by digest, `needs: test`, `environment: vm`, main guard `if`, concurrency group with `cancel-in-progress: false`, `timeout-minutes: 20`, `permissions: contents: read`, SHA-pinned checkout with `persist-credentials: false`, and one step with `shell: dilu-env bash --noprofile --norc -euo pipefail {0}`, `BWS_ACCESS_TOKEN` and `DILU_KEYS` in its `env:`, running `dilu-gcp-ssh --command 'sudo timeout -k 10 840 bash -c "$(cat)"' < scripts/vm/setup.sh`. No retry loop, no `sm-action`, no `auth`, no secret IDs. The `test` job gains a preflight that runs `dilu-gcp-ssh` with no config and expects exit 200. Covers: AC-001, AC-005, AC-006, AC-007, AC-009, AC-010, AC-011, AC-012, AC-016, AC-017, FR-001, FR-002, FR-003, FR-008, FR-010, FR-012, FR-016. Test: `tests/repo.sh`, `tests/vm-setup.sh`, `tests/public.sh` all green in CI; the job is skipped on the pull request. Plan S6.
- [ ] T020 [OWNER] [US1] Merge T019 and read the first live run on `main`: job passes, ends with `vm-setup: ok`, no ssh or tunnel process left. Run the exit-code smoke V2 (`exit 7`) in the owner's shell only, never as a push to `main`. Covers: AC-001 live, AC-011 live (V3, V4), U6, U7, U8, U18.

## Phase 5: User Story 2 - Re-run safely (P1)

**Goal**: the second run changes nothing and runs never overlap. **Independent test**: two dispatches; lock text checks.

- [ ] T021 [OWNER] [US2] Dispatch the workflow twice and confirm the second prints `unchanged` for every step (V7). Start a second run while a `sleep` test script holds the lock, in the owner's test only, and confirm `vm-setup: busy` and exit 75. Covers: AC-003, AC-006 live, FR-004, FR-009, I6, I7.
- [ ] T022 [US2] Write the V7 result into `quickstart.md` and add a README line on re-running a failed job. Covers: User Story 2 scenario 3. Test: `tests/public.sh` green.

## Phase 6: User Story 3 - Nothing exposed (P1)

**Goal**: no internet ingress on port 22, token released only to `main`, one CI secret, working revocation. **Independent test**: `tests/repo.sh` plus owner commands.

- [ ] T023 [OWNER] [US3] Run V5, V6 and V8: dispatch from a non-`main` branch is skipped, and with the `if` removed on a test branch the Environment refuses the token (restore the `if`, delete the branch); the effective firewall rules show tcp:22 only from the IAP range; the ruleset on `main` is active with no bypass actors. Covers: AC-002, AC-005 live, AC-015, FR-005, FR-015, I5, I10.
- [ ] T024 [OWNER] [US3] Walk the rotation and revocation runbooks once (V9): create a new key, update Bitwarden, delete the old key, run; then disable the service account, see the distinct authentication failure, re-enable. Set a 90-day reminder for rotation and a quarterly one for the gcloud digest. Covers: AC-020, FR-018, R8.

## Phase 7: User Story 4 - Safe public logs (P2)

**Goal**: public logs hold step lines only and no key. **Independent test**: `tests/vm-setup.sh` rules; one real log read.

- [ ] T025 [OWNER] [US4] Read one whole run log and the run's Actions page: no key line, no secret value, no artifact, script output only `vm-setup:` lines. Note which identifiers gcloud and ssh print (owner decision 3). If any key line shows, stop, revoke, and tell the EM (U16). Covers: AC-008 live, AC-019, FR-011, U16.
- [ ] T026 [US4] Record the V9 result and the accepted identifier residue in `research.md` D8 and `quickstart.md`, with placeholders only. Test: `tests/public.sh` green.

## Phase 8: Polish and cross-cutting

- [ ] T027 [P] Update `README.md` Layout with `scripts/vm/`, `scripts/gcp/`, the four test scripts, the Public repository note, and the gcloud digest renewal reminder (R5). Covers: FR-014.
- [ ] T028 [P] Update `specs/001-ci-vm-iap/plan.md` for answers to U1 to U18 that changed a decision, and remove the provisional note on the job sketch.
- [ ] T029 Run `/speckit-analyze` over spec, plan and tasks, fix findings, then confirm every AC row maps to a green test or a recorded live check.
- [ ] T030 [OWNER] Final review: check PR text and commit messages of this feature for identifiers (the one thing `tests/public.sh` cannot read), and confirm the U15 override is recorded in the T019 PR.

## Dependencies and order

- Phase 1 owner tasks run in parallel with Phase 2. T003 and T004 decide T018 and the whole key approach.
- Phase 2 blocks everything: T005 before T008; T006 and T007 can start with T005. T007 stays red until T012 and T019 land, so merge the test PR together with T012 or mark it red knowingly in the PR.
- Phase 3 code (T011 to T013) runs in parallel with Phase 2. T015 to T017 (owner) need T013 merged.
- Phase 4 needs T012, T016, T017 and T018. T019 needs T006, T007 and T015.
- Phases 5 to 7 need T020. They are independent of each other and can run in any order.
- Phase 8 last.

## Parallel examples

- Agent batch A, after T005 starts: T006, T007, T009 and T011, T012 (different files).
- Owner batch, at the start: T001 to T004 together.
- After T020: T021, T023, T025 are independent owner sessions.

## Test and acceptance map

| AC | Task that builds it | Test |
|----|--------------------|------|
| AC-001, AC-011 | T019 | T020 live, V2 to V4 |
| AC-002 | T013, T015 | T023 live (V6) |
| AC-003 | T012 | T021 live (V7) |
| AC-004, AC-016 | T019 | `tests/repo.sh` (T006) |
| AC-005, AC-015 | T017, T019 | `tests/repo.sh`, T023 live |
| AC-006, AC-007, AC-008, AC-014, AC-017 | T012, T019 | `tests/vm-setup.sh` (T007) |
| AC-009, AC-010, AC-012 | T019 | `tests/repo.sh` (T006) |
| AC-013 | all scripts | `ci.yml` syntax step |
| AC-018 | T013 | `tests/bootstrap.sh` (T011), T016 live |
| AC-019 | T019 | T025 live (V9) |
| AC-020 | T024 | T024 live |
| Principle VI | T005, T008 | `tests/public.sh` (T005), T030 review |

## Implementation strategy

MVP is Phase 2, Phase 3 and Phase 4: constitution and checks, the bootstrap and owner setup, then the job with one working run. Stories 2, 3 and 4 add proof, not code, and run as owner sessions on the live job. Merge each PR only on green CI.
