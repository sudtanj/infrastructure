# Tasks: One runner process that rotates between private repositories

**Input**: [plan.md](./plan.md), [spec.md](./spec.md), [devops-assessment.md](./devops-assessment.md), [security-assessment.md](./security-assessment.md), and the 002 docs for conventions.

**Tests**: Requested (Principle V). In every phase the test task comes before the code it checks. Case titles carry their AC tag.

## Format: `[ID] [P?] [Step] Description`

- **[P]**: can run in parallel (different files, no open dependency).
- **[Step]**: S1 to S9 from plan.md.
- **[OWNER]**: only the owner can do it.

## Rules that apply to every task

- Principle VI: no real repository name, project ID, VM name, zone, email, token or PAT in any file, test, fixture, commit or PR text. Use `owner/repo-a` and `example-owner+example-repo`.
- The dev machine has 1 GB. No Docker, builds or test runs there. Check with `bash -n`; CI runs the suites and the image workflow runs the smoke test.
- Tests under `tests/` use bash builtins only (dilu-runner has no `grep`, `sed`, `mktemp`, `rm`, `mkdir`, `tar`). Cases that need those go in `images/gh-runner/smoke.sh`, with a check in `tests/image.sh` that the case title exists.
- Test overrides are read only under `GH_TEST=1` (and `.test-mode` in the image); no workflow sets `GH_TEST`.
- VM scripts keep the 002 shape: only comments, `main()` and the last line at the top level.
- Prose: no em dashes, no filler. Commits end with the Co-Authored-By line the repository uses.
- PR-A is Phase 1 and 2 (image). PR-B is Phase 3 to 6, opened after PR-A has merged and published.

## Phase 1: Gate (S1, PR-A, first)

- [ ] T301 [S1] Tests first, `tests/image.sh`: fail unless `smoke.sh` holds the case titles `credential-chain`, `graceful-stop`, `heap-limit`, `state-checks`, `rotation`, `fast-failure`, `slow-exit`, `migrate`, `register-twice`, `diag-wipe`, `reap-supervisor`, `knobs-off`; Dockerfile text rules (proto label, `/run/gh` symlinks, heap edit with a `grep -q`, no `.test-mode` in any `COPY`); `.dockerignore` lists `.test-mode` (AC-305, AC-308, AC-315, AC-325).
- [ ] T302 [S1] `tests/fixtures/gh-runner/layout.args` (the container's layout flags, one per line).
- [ ] T303 [S1] Dockerfile, `slugs.sh`, `.test-mode`, `.dockerignore`.
- [ ] T304 [S1] `smoke.sh` cases `credential-chain`, `graceful-stop` (SIGTERM asserted, SIGINT recorded), `heap-limit`; adapt the 002 cases to the new links and to `run <slug>`.
- [ ] T305 [S1] Gate: the image workflow of PR-A is green with `graceful-stop`. If the real listener does not stop on SIGTERM within 30 s with the shutdown trace, stop and report to the lead. Nothing in Phase 2 merges before this passes.

## Phase 2: Entrypoint, hooks (S2, S3, PR-A)

T306 to T309 can run in parallel by file.

- [ ] T306 [P] [S2] `tests/image.sh`: entrypoint refusals (`run` with no slug, three slugs, a duplicate, a bad slug; `register` bad token or repository; `migrate` bad input; unknown mode; all exit 2 and echo nothing); slug table and property I2; fake-`/proc` tests of the window logic (AC-303, AC-306).
- [ ] T307 [P] [S2] `smoke.sh` cases `rotation`, `fast-failure`, `slow-exit`, `state-checks`, `migrate`, `register-twice`, `diag-wipe` (AC-304, AC-306, AC-307, AC-310, AC-312).
- [ ] T308 [P] [S3] `tests/image.sh` fake tree with tini, supervisor, Listener, Worker, hook, stray, orphan; knob-gate cases for `reap.sh`, `clean.sh`, `probe.sh`, hooks (AC-309, AC-325, I9, I14).
- [ ] T309 [P] [S3] `smoke.sh` cases `reap-supervisor` and `knobs-off`.
- [ ] T310 [S2] `entrypoint.sh`: `register` (stage, URL check, exchange), `migrate`, `state-ok`, `run` with the supervisor.
- [ ] T311 [S3] Knob gate in `reap.sh`, `clean.sh`, `probe.sh`, hooks.
- [ ] T312 [S2] Integrate: image workflow green; sizes in the PR text; merge; `publish` runs; record the new digest.

## Phase 3: CI helper (S4, PR-B, can start with Phase 1)

- [ ] T313 [S4] `tests/runner-api.sh` first: bad-list table; `repos` sorted by slug (pairs whose text order and slug order differ); per-repository private, fork, owner (any case), infra checks with exits 25, 29, 28, 26; `token` two lines and properties I3, I4; `online` first-online and budget (I15); deadline; advisory PAT warning; knobs gated (AC-301, 302, 303, 311, 317, 318, 320, 325).
- [ ] T314 [S4] `scripts/ci/gh-runner-api.sh`.

## Phase 4: VM script and boot hook (S5, PR-B, parallel with Phase 3)

- [ ] T315 [S5] `tests/fixtures/runner-002.sh`: a frozen copy of the 002 `scripts/vm/runner.sh` (from `git show 746a546:scripts/vm/runner.sh`), with a header comment saying it is a fixture and must not be edited.
- [ ] T316 [S5] `tests/vm-runner.sh` first: argv checker with every FR-315 flag and the layout fixture (I6, AC-315); bad-input table; step order (firewall, proto, volumes, migrate, register, container, isolation, health, cleanup); proto mismatch exits before volumes; tar-pipe argv; tokens on stdin only; the flag-1 case; failure of repository 2 restores the old container; health poll with a stubbed clock (returns on the first Listener, rolls back at 120 s); optional steps skipped after 700 s; converged run changes nothing (I5); no name or token on fd 3 or in the log (I3); firewall list equal in both scripts with mutation cases (I13); `rollback-002` (AC-322); the 002 cases that still apply (AC-326).
- [ ] T317 [S5] `scripts/vm/runner.sh` and `scripts/vm/boot.sh` (`CONFIG_REV` 3, `BOOT_REV` 5, `BOOT_REV_EXPECTED` 5).

## Phase 5: Workflow and docs (S6, S8, PR-B)

- [ ] T318 [S6] `tests/vm-setup.sh` and `tests/repo.sh` first: the wrapper with three reads, the four-line stream, masks before first use, the two crons and the exact guard, the daily branch before any SSH, no `GITHUB_ENV`, `GITHUB_OUTPUT` or summary write, `DILU_KEYS` unchanged, two steps, no workflow sets `GH_TEST` (AC-319, 320, 325).
- [ ] T319 [S6] `.github/workflows/ci.yml`.
- [ ] T320 [P] [S8] `tests/repo.sh` text checks on README and quickstart (R1 statements, same writers, fork-PR workflows off, SHA pins, PAT setup, compromise procedure, manual removal, 14 days, boot-hook re-paste, rollback order and the digest; AC-321, AC-322), then the docs.
- [ ] T321 [S7] Replace the digest in `runner.sh` with the one T312 recorded, in its own commit, after PR-A is published. Update any test pin.
- [ ] T322 Open PR-B when T313 to T321 are done and the `test` job is green.

## Phase 6: Live proof (S9, owner, after PR-B merges)

- [ ] T323 [OWNER] Re-paste `scripts/vm/boot.sh` into the startup-script metadata key (rev 5).
- [ ] T324 [OWNER] Add the second repository to `GH_RUNNER_REPO`, and create or edit the PAT: "Only select repositories" set to exactly the listed ones, Administration read and write, at most 90 days.
- [ ] T325 [OWNER] Q1 to Q5 of plan.md. An agent writes the numbers into plan.md (R-C, R-D, R2) replacing the estimates, sets the memory cap to `memory.peak` times 1.2 rounded up to 64 MiB in a follow-up change (`CONFIG_REV` 4), and records AC-323 and AC-324.

## Dependencies and order

```text
T301 -> T302 -> T303 -> T304 -> T305 (gate) -> T306..T309 (parallel) -> T310, T311 (each after its tests) -> T312 (PR-A merges, publishes)
T313 -> T314                              (can start with Phase 1)
T315 -> T316 -> T317                      (can start with Phase 1; needs the entrypoint interface in plan.md only)
T318 -> T319 (after T314, T317)
T320 (after T317)
T321 (after T312)
T322 (after T314, T317, T319, T320, T321)
T323..T325 (after T322 merges)
```

## Test and acceptance map

Every requirement has an acceptance criterion and a test (spec.md table). Summary by file:

| File | AC |
|------|----|
| `tests/runner-api.sh` | 301, 302, 303, 311, 317, 318, 320, 325 |
| `tests/vm-runner.sh` | 301, 303, 304, 311 to 318, 320, 322, 326 |
| `tests/vm-setup.sh`, `tests/repo.sh` | 319 to 322, 325 |
| `tests/image.sh` | 303, 306, 309, 325, existence of smoke titles |
| `smoke.sh` | 304 to 310, 312, 315, 325 |
| Live | 323, 324 |

## Test-first map (written before any code)

| Tests that fail first | Because the code is missing |
|-----------------------|-----------------------------|
| T301 | no new smoke titles, no label, no `/run/gh` links |
| T306, T308 | the entrypoint has no `run <slug>` supervisor or gate |
| T313 | the helper has no `repos`, no second line, no owner or fork checks |
| T316 | `runner.sh` takes one repository and one token |
| T318 | `ci.yml` has the 002 wrapper, one cron and no daily branch |
| T320 | README has no R1 text |

A red `test` job is the to-do list; no test is skipped or marked.

## Implementation strategy

Settle S1 first: the whole rotation depends on the real listener stopping on SIGTERM, and the check is cheap. The image and the CI side then proceed in parallel. PR-A publishes the digest PR-B pins. The owner's live proof replaces the memory and CPU estimates with measurements and sets the final memory cap.
