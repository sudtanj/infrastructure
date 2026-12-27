# Tasks: One runner container for several private repositories

**Input**: [plan.md](./plan.md), [spec.md](./spec.md), and the 002 docs for conventions.

**Tests**: Requested (Principle V). In every phase the test task comes before the code it checks. Case titles carry their AC tag.

## Format: `[ID] [P?] [Step] Description`

- **[P]**: can run in parallel (different files, no open dependency).
- **[Step]**: S1 to S8 from plan.md.
- **[OWNER]**: only the owner can do it.

## Rules that apply to every task

- Principle VI: no real repository name, project ID, VM name, zone, email, token or PAT in any file, test, fixture, commit or PR text. Use `owner/repo-a` style placeholders and `example-owner+example-repo` slugs.
- The dev machine has 1 GB. No Docker, builds or test runs there. Check with `bash -n`; CI runs the suites and the image workflow runs the smoke test.
- Tests under `tests/` use bash builtins only (dilu-runner has no `grep`, `sed`, `mktemp`, `rm`, `mkdir`, `flock`). Cases that need those go in `images/gh-runner/smoke.sh`, with a check in `tests/image.sh` that the case title exists.
- VM scripts keep the 002 shape: only comments, `main()` and the last line at the top level.
- Prose: no em dashes, no filler. Commits end with the Co-Authored-By line the repository uses.
- PR-A is Phase 1 and 2 (image). PR-B is Phase 3 to 6, opened after PR-A has merged and published.

## Phase 1: Feasibility gate (S1, PR-A, first)

- [ ] T301 [S1] Tests first: in `tests/image.sh`, fail unless `smoke.sh` contains the case titles `root-resolution`, `slot-links` (AC-304, AC-305); text rules on the Dockerfile: three slots, `cp -al` of `bin` in the `fetch` stage in the same `RUN` as the extraction, no `/home/runner/.runner*` symlink left, `/run/gh` created.
- [ ] T302 [S1] Dockerfile slots and symlinks; `slots.sh` (`slug_of`, `slug_ok`, `prepare_slot`).
- [ ] T303 [S1] `smoke.sh` cases `root-resolution` (two slots plus a symlink control) and `slot-links` (link count 4, not writable, symlink targets). Record unpacked and compressed sizes before and after in the PR text.
- [ ] T304 [S1] Gate: the image workflow of PR-A is green with both cases. If not, apply fallback F1, F2, F3 of plan.md in order. Nothing in Phase 2 merges before this passes.

## Phase 2: Image runtime (S2, PR-A)

Tests first, then code. T305 to T312 can run in parallel by file.

- [ ] T305 [P] [S2b] Fake `/proc` fixtures and `tests/image.sh` cases for `reap.sh` (AC-310): two Workers, three Listeners, strays, orphans, a process spawned under another Worker during a freeze pass, property I9.
- [ ] T306 [P] [S2c] `tests/image.sh` cases for `clean.sh` per slot, missing and invalid slot, `all` mode (AC-309, AC-311, I10).
- [ ] T307 [P] [S2a] `tests/image.sh` cases for the hooks with stubbed `probe`, `lock.sh`, `reap.sh`, `clean.sh`: order, release on failure after acquire, job-completed exit 0 (AC-312).
- [ ] T308 [P] [S2d] `tests/image.sh` entrypoint refusals: `run` with no slug, four slugs, a duplicate, a bad slug, `register` bad token or repo, `migrate` bad input, unknown mode, all exit 2 and echo nothing; slug table and property I2 (AC-303, AC-306).
- [ ] T309 [P] [S2a] `smoke.sh` cases `flock-present`, `lock-wait`, `lock-stale`, `lock-race`, release by a non-owner (AC-307, AC-308), with `tests/image.sh` title checks.
- [ ] T310 [P] [S2b] `smoke.sh` case `reap-multi` with real processes named `Runner.Worker` and `Runner.Listener` (copies of `bash`).
- [ ] T311 [P] [S2c] `smoke.sh` case `startup-wipe` (slots, legacy entries, lock, `_home`; AC-309).
- [ ] T312 [P] [S2d] `smoke.sh` cases `run-supervisor`, `migrate`, `register-twice` adapted, and the 002 refusal cases adapted to `run <slug>` (AC-306, AC-314).
- [ ] T313 [S2a] `lock.sh`, the two hooks, Dockerfile copy of `lock.sh`.
- [ ] T314 [S2b] `reap.sh` with the `kept` function.
- [ ] T315 [S2c] `clean.sh`.
- [ ] T316 [S2d] `entrypoint.sh` (`register`, `migrate`, `run`, supervisor, exe check).
- [ ] T317 [S2] Integrate: image workflow green on PR-A; sizes in the PR text; merge; `publish` runs; record the new digest.

## Phase 3: CI helper (S3, PR-B, can start with Phase 1)

- [ ] T318 [S3] `tests/runner-api.sh`: stub `curl` keyed by URL path; bad-list table (AC-302); `repos`; per-repository private and infra checks; aligned token line and property I4; `online` over N repositories; exit codes; no name in any output channel (AC-301, AC-317, AC-319, I1, I3).
- [ ] T319 [S3] `scripts/ci/gh-runner-api.sh`: list parsing, `repos`, per-repository loop, positions in messages, version check once.

## Phase 4: VM script (S4, PR-B, parallel with Phase 3)

- [ ] T320 [S4] `tests/vm-runner.sh`: update the argv checker (`--tmpfs /run/gh`, the label, `run <slugs>`), the wrapper names, the bad-input table, step order (migrate, register, container, isolation, health, cleanup), tokens on stdin per repository, label-differs replacement, registration failure at repository k with restore, health count failure with rollback, cleanup limited to the slug class and to after health, no name on fd 3 or in the log, converged run changes nothing (AC-301 to AC-303, AC-313 to AC-316, AC-319, AC-320, AC-322; I3, I5, I6, I12, I13).
- [ ] T321 [S4] `scripts/vm/runner.sh`: `CONFIG_REV=3`, list validation, `migrate`, per-repository `register`, label and args, `/run/gh` tmpfs, `_diag` 32m, health count and `mem` line, legacy and prune step. `BOOT_REV_EXPECTED` stays 4; `boot.sh` unchanged.

## Phase 5: Workflow and docs (S5, S7, PR-B)

- [ ] T322 [S5] `tests/vm-setup.sh` and `tests/repo.sh`: wrapper with plural names, stream order, masks of repositories and tokens before first use, no `pat`, `tok` or `repos` in a `--command`, `DILU_KEYS` unchanged, two steps (AC-318).
- [ ] T323 [S5] `.github/workflows/ci.yml` run block.
- [ ] T324 [P] [S7] `tests/repo.sh` text check on README (trade-off, private same-owner rule, manual removal, 14 days; AC-321), then README and the 002 quickstart.
- [ ] T325 [S6] Replace the digest in `runner.sh` with the one T317 recorded, in its own commit, after PR-A is published. Update any test pin.
- [ ] T326 [S5] Open PR-B when T318 to T325 are done and the `test` job is green.

## Phase 6: Live proof (S8, owner, after PR-B merges)

- [ ] T327 [OWNER] Q1 to Q5 of plan.md: two repositories online after one run; a second run changes nothing and requests no token; two jobs queued together run one after the other; a 002 runner migrates with no token; `mem` line with two listeners idle and during a job with a waiting job; with three if listed. An agent writes the numbers into plan.md R2 (replacing the estimates) and the AC-323 result into this file.
- [ ] T328 [OWNER] Add the second repository to `GH_RUNNER_REPO` and to the PAT's repository access before T327.

## Dependencies and order

```text
T301 -> T302 -> T303 -> T304 (gate) -> T305..T312 (parallel) -> T313..T316 (parallel, each after its test) -> T317 (PR-A merges, publishes)
T318 -> T319                              (can start with Phase 1)
T320 -> T321                              (can start with Phase 1; needs the S2d interface in plan.md only)
T322 -> T323 (after T319, T321)
T324 (after T321)
T325 (after T317)
T326 (after T319, T321, T323, T324, T325)
T327, T328 (after T326 merges)
```

## Test and acceptance map

| AC | Test file | Case tag | Needs live or CI smoke |
|----|-----------|----------|------------------------|
| AC-301 | `tests/runner-api.sh`, `tests/vm-runner.sh` | one-value cases | no |
| AC-302 | `tests/runner-api.sh`, `tests/vm-runner.sh` | bad-list table, property | no |
| AC-303 | `tests/vm-runner.sh`, `tests/image.sh`, `smoke.sh` | slug table, property, `register` directory | smoke for the directory |
| AC-304, AC-305 | `smoke.sh` | `root-resolution`, `slot-links` | yes (image workflow) |
| AC-306 | `smoke.sh`, `tests/image.sh` | `run-supervisor`, refusals | smoke |
| AC-307, AC-308 | `smoke.sh` | `lock-wait`, `lock-stale`, `lock-race` | yes |
| AC-309 | `smoke.sh` | `startup-wipe` | yes |
| AC-310 | `tests/image.sh`, `smoke.sh` | fake tree, `reap-multi` | smoke for real kills |
| AC-311, AC-312 | `tests/image.sh`, `smoke.sh` | clean per slot, hook order | no for the stubs |
| AC-313, AC-315, AC-316, AC-319, AC-320, AC-322 | `tests/vm-runner.sh` | argv checker, step order, properties | no |
| AC-314 | `tests/vm-runner.sh`, `smoke.sh` | step order, `migrate` | smoke |
| AC-317 | `tests/runner-api.sh` | per-repository table, I4 | no |
| AC-318 | `tests/vm-setup.sh`, `tests/repo.sh` | run block text | no |
| AC-321 | `tests/repo.sh` | README text | no |
| AC-323 | none | live Q1 to Q5 | yes |

## Test-first map (written before any code)

| Tests that fail first | Because the code is missing |
|-----------------------|-----------------------------|
| T301 | no slots, no smoke case titles |
| T305 to T308 | `reap.sh`, `clean.sh`, hooks and entrypoint do not know slots, the lock or `run <slug>` |
| T318 | the helper has no `repos`, one repository only |
| T320 | `runner.sh` takes one repository and a single token |
| T322 | `ci.yml` has the 002 wrapper |
| T324 | README has no trade-off text |

A red `test` job is the to-do list; no test is skipped or marked.

## Implementation strategy

Settle S1 first: it decides whether the whole design stands, and it is cheap. Then the image runtime and the CI side proceed in parallel. PR-A publishes the digest PR-B pins. The owner's live proof replaces the memory estimates with measurements; if Q5 shows pressure, plan.md R2 lists the levers in order.
