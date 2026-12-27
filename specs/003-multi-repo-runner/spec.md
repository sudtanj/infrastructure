# Feature Specification: One runner container for several private repositories

**Feature Branch**: `003-multi-repo-runner`

**Created**: 2026-12-27

**Status**: Draft (planning only: no Dockerfile, script or workflow is written by this work)

**Input**: Feature 002 ([specs/002-vm-gh-runner](../002-vm-gh-runner/spec.md)) runs one self-hosted runner for one private repository. The owner has a second private repository and wants the same VM to serve both.

## Who and why

The owner has two private repositories (placeholders: `owner/repo-a`, `owner/repo-b`) and one free-tier e2-micro with 1 GB of RAM. The runner from 002 serves one repository. A second container would double the idle memory, and an organisation-level runner is not available. So one container runs one `Runner.Listener` process per repository. Only one job runs at a time across all repositories, because the machine cannot run two.

Design for 1 to 3 repositories. The owner expects 2.

## Decisions fixed by the owner (not open)

- One container, one `Runner.Listener` per repository inside it. Not one container per repository. Not an organisation-level runner.
- Only one job runs at a time across all repositories. A job in one repository waits while a job in another repository runs.
- Memory stays at `--memory 512m --memory-swap 512m`.
- Every listed repository is private and has the same owner. Untrusted repositories are never listed.

## Defaults chosen by the lead and kept

- `GH_RUNNER_REPO` becomes a space-separated list of `owner/repo` values. A single value keeps working.
- One fine-grained PAT covers all repositories.
- State lives in `/state/<slug>/`. A 002 layout is migrated without re-registration.
- A lock on a tmpfs, shared by all listeners, serialises jobs.

## Changes to those defaults found during planning

See plan.md, "Decisions that differ from the lead's defaults". In short: the runner root cannot be a directory of symlinks (the .NET host resolves symlinks to find its root), so each slot gets a real, hard-linked `bin` baked into the image; roots are keyed by slot number, not slug; the container receives its slugs as arguments; and the "no other Worker is live at reap time" assumption is false, so `reap.sh` also protects other Workers.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Two repositories, one runner (Priority: P1)

The owner lists `owner/repo-a owner/repo-b` in `GH_RUNNER_REPO`. After the next `vm-setup` run both runners show online, and a job queued in either repository runs on the VM.

**Independent test**: AC-301, AC-304, AC-306, AC-317, AC-323.

**Acceptance scenarios**:
1. Given one repository listed and online, when the list grows to two, then the second runner registers and both are online.
2. Given two online runners, when a job is queued in each repository at the same moment, then one runs, the other waits, and both finish.

### User Story 2 - Nothing breaks for the single-repository setup (Priority: P1)

The owner's current setup has one repository in `GH_RUNNER_REPO` and a registered runner in the 002 layout. After this feature ships, that runner keeps working with no new registration and no change to the Bitwarden value.

**Independent test**: AC-301, AC-314, AC-322.

**Acceptance scenarios**:
1. Given a registered 002 runner and an unchanged single-value `GH_RUNNER_REPO`, when `vm-setup` runs, then the credentials move to the per-repository layout, the runner stays online and CI requests no registration token.
2. Given the same VM, when the change is rolled back to 002, then the runner is re-registered once, automatically.

### User Story 3 - A job waits, and a stuck job cannot wedge the runner (Priority: P1)

A job in repository B waits for the job in repository A. If A's Worker dies, B does not wait for ever.

**Independent test**: AC-307, AC-308, AC-309, AC-310.

**Acceptance scenarios**:
1. Given a job running in A, when a job starts in B, then B's job-started hook waits and A's job-completed hook does not kill B's Worker.
2. Given A's Worker was killed without running its completion hook, when B polls, then B takes the lock within one poll.
3. Given A runs longer than the wait bound, when B's wait reaches the bound, then B's job fails with a message that says the runner was busy.

### User Story 4 - Removing a repository (Priority: P2)

The owner deletes `owner/repo-b` from the list. The VM drops its credentials and stops its listener. The stale runner entry in GitHub is removed by hand, or by GitHub after 14 days offline.

**Independent test**: AC-315, AC-321.

### User Story 5 - It still fits on the e2-micro (Priority: P1)

Three idle listeners and one job fit in 512 MiB. The run output reports the container's memory so the owner can see it.

**Independent test**: AC-305, AC-320, AC-323.

### Edge Cases

- A single repository, three repositories, zero, four. Zero and four are refused before any change.
- Duplicates, including `Owner/Repo` and `owner/repo`. Refused.
- A separator other than a space (comma, tab, newline). Refused.
- Names whose slugs would collide under a naive replacement (`a_/_b` against `a/__b`). The slug uses `+`, which a repository name cannot contain.
- A listener that exits, a Worker that dies mid-job, a container restart in the middle of a job, a VM reboot.
- Two jobs that start in the same second and try to take the lock together.
- A lock owner whose pid was reused by another process.
- State partly migrated when the run is killed.
- A registration that fails for the second of two repositories.
- The registration token for one repository is offered for another (position mismatch).
- The state volume holds a directory for a repository that is no longer listed.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-301**: `GH_RUNNER_REPO` MUST be read as a list of one to three `owner/name` values separated by single spaces. CI and `runner.sh` MUST both validate each value against the 002 character class, refuse `.` and `..` parts, lower-case it, refuse duplicates after lower-casing, and refuse a list of zero or more than three. A single value MUST behave as in 002.
- **FR-302**: One container MUST run one `Runner.Listener` per listed repository. Each listener MUST have its own runner root, state, work directory and diagnostics directory.
- **FR-303**: The runner root MUST be a real directory whose `bin` files are hard links of the shared `bin`, created at image build time, because the .NET host resolves symlinks before it derives the root. The image smoke test MUST prove that each listener reports its own root, before any other step relies on it.
- **FR-304**: Credentials MUST live in `/state/<slug>/` (`.runner`, `.credentials`, `.credentials_rsaparams`), root-owned directory, files `0400` and owned by uid 10001. The slug is the lower-cased repository with `/` replaced by `+`. A slug MUST be deterministic, filename-safe and unique per repository, and MUST NOT be printed in any CI log.
- **FR-305**: A 002 state (`/state/.runner` at the top) MUST be copied into the matching `/state/<slug>/` without re-registering. The 002 files MUST stay until the new container has passed its health checks, then be removed.
- **FR-306**: The entrypoint `run` mode MUST take the slugs as arguments, start one listener per slug, and supervise them. When any listener exits, the container MUST stop the others and exit non-zero so Docker restarts it. A TERM from `docker stop` MUST reach every listener.
- **FR-307**: Only one job MUST run at a time across all repositories. The job-started hook MUST take a lock on a tmpfs shared by all listeners, waiting at most 900 s, and MUST fail the job with a clear message at the bound. The job-completed hook MUST release it last.
- **FR-308**: The lock MUST record the owning Worker's pid. A lock whose owner is not a live `Runner.Worker` MUST be taken over, and taking it over MUST be safe when two jobs try at once. The container start-up MUST clear the lock.
- **FR-309**: `reap.sh` MUST keep every `Runner.Listener` and its ancestors, and every process inside another `Runner.Worker`'s tree, in addition to what it kept in 002. It MUST still kill the strays of its own Worker and every orphan.
- **FR-310**: `clean.sh` MUST wipe only the current slot's work directory (plus HOME and `/tmp`, as in 002). The container start-up MUST wipe every slot's work directory, the leftovers of the 002 layout and HOME.
- **FR-311**: `runner.sh` MUST register every repository whose runner is offline, one token per repository, read from stdin, never in argv, environment of a child, a file or fd 3. It MUST keep the 002 replacement, rollback, firewall, isolation and limit behaviour, and bump `CONFIG_REV`.
- **FR-312**: `runner.sh` MUST remove the state of unlisted repositories after the new container is healthy, and MUST replace the container when the listed set differs from the running one. Deregistering in GitHub is manual (FR-318).
- **FR-313**: `gh-runner-api.sh` MUST offer `repos` (the normalised list), `token` (one line, one token or `-` per repository, in list order) and `online` (all repositories online, same poll budget as 002). It MUST check every repository for privacy and against the infra repository. The PAT MUST travel only on curl's stdin config.
- **FR-314**: In `ci.yml` the `vm-setup` job MUST keep its two steps, its `DILU_KEYS` and its guard. It MUST mask each normalised repository and each token before use, and MUST NOT put a PAT, token or repository in a `--command` string.
- **FR-315**: Every message on fd 3, in the helper's output, and in CI logs MUST name a repository by its position ("repository 2 of 3"), never by name.
- **FR-316**: After a container start the script MUST check that the count of `Runner.Listener` processes equals the count of repositories, and MUST print the container's memory use.
- **FR-317**: The entrypoint MUST verify, after starting the listeners, that each listener's executable resolves to its own slot (`/proc/<pid>/exe`), and MUST exit non-zero otherwise.
- **FR-318**: Docs MUST state: the shared-uid trade-off, that only private same-owner repositories may be listed, how to remove a runner entry by hand, and the 14-day automatic removal of an offline runner.
- **FR-319**: The image MUST not grow by a copy of `bin` per slot. The compressed and unpacked ceilings in `smoke.sh` apply, adjusted only with measured evidence in the pull request.

### Key Entities

- **Slot**: index 0 to 2. Owns `/home/runner/slots/<i>/` (root), `/home/runner/_work/slot<i>/`, `/home/runner/_diag/<i>/`, `/run/gh/<i>/`. Assigned by sorting the slugs.
- **Slug**: `owner+name`, lower case. Names the state directory.
- **Lock**: `/run/gh/lock`, a file holding `<worker pid> <slot>`, guarded by `/run/gh/guard` (flock).

## Acceptance Criteria

"Static" tests are bash scripts in `tests/`. "Smoke" cases run in `images/gh-runner/smoke.sh` in the image workflow, because they need Docker, `flock` and real processes. A `tests/image.sh` check proves each smoke case title exists. "Live" checks run after merge, from the quickstart.

| ID | Criterion | Test |
|----|-----------|------|
| AC-301 | A single repository value works as in 002 end to end: helper output, wire format, container args | `tests/runner-api.sh`, `tests/vm-runner.sh`: one-value cases, 002 cases kept |
| AC-302 | Empty list, four repositories, a duplicate (any case), a bad entry, `.`/`..` parts, tab, newline or comma separators: exit 2, no API call, no stub call after `docker version` | `tests/runner-api.sh`, `tests/vm-runner.sh`: bad-input table and a property over generated lists |
| AC-303 | The slug of a repository is deterministic, matches `^[a-z0-9._-]+\+[a-z0-9._-]+$`, and two different (case-folded) repositories never share a slug; `runner.sh`, the entrypoint and the migration agree | `tests/vm-runner.sh` and `tests/image.sh`: table plus property; `smoke.sh`: `register` writes `/state/<slug>/` |
| AC-304 | Each listener reports `Well known directory 'Root'` equal to its slot directory; a control with a symlinked `bin` reports the shared root | `smoke.sh` case `root-resolution`; `tests/image.sh` checks the case exists |
| AC-305 | Every file of each slot's `bin` is a hard link of the shared one (link count 4); install trees are not writable; image within the size ceilings | `smoke.sh` cases `slot-links`, size check |
| AC-306 | `run` takes 1 to 3 valid slugs (else exit 2, before the probe), needs `/state/<slug>/.runner` for each (else 78), starts one listener each with `GH_RUNNER_SLOT` set, exits 1 when one exits, forwards TERM, and fails when a listener's exe is not its slot | `smoke.sh` cases with a stub listener; `tests/image.sh`: refusal paths |
| AC-307 | A second job-started waits while the lock is held, proceeds when it is released, and fails with exit 1 and a message after `GH_LOCK_WAIT` | `smoke.sh` case `lock-wait` |
| AC-308 | A lock owned by a dead pid or a non-Worker pid is taken over; one owned by a live Worker is not; of N simultaneous takers of a dead owner's lock exactly one wins | `smoke.sh` cases `lock-stale`, `lock-race` |
| AC-309 | Container start clears the lock, every slot's work directory, legacy top-level work entries and HOME, and keeps no `_temp` | `smoke.sh` case `startup-wipe` |
| AC-310 | `reap.sh` run by Worker A keeps all Listeners, their ancestors and every process under another Worker; kills A's strays and orphans; a new process appearing under another Worker during the freeze passes is also kept | `tests/image.sh` with fake `/proc`; `smoke.sh` case `reap-multi` with real processes |
| AC-311 | `clean.sh` with a slot wipes that slot's work directory only; a missing or invalid `GH_RUNNER_SLOT` exits 1 and removes nothing | `tests/image.sh`, `smoke.sh` |
| AC-312 | job-started order is probe, lock, reap, clean; a failure after the lock releases it; job-completed order is reap, clean, release, and exits 0 whatever fails | `tests/image.sh` with stubs |
| AC-313 | `runner.sh` registers exactly the repositories with a token, in list order, each over stdin to its own container; no token in argv, environment, fd 3 or log; no repository name on fd 3 | `tests/vm-runner.sh`: argv and env checker, I3 property |
| AC-314 | A 002 state is copied into its slug directory, the legacy files are removed only after the health step, and a second run changes nothing | `tests/vm-runner.sh` step-order cases; `smoke.sh` case `migrate` |
| AC-315 | After health, state directories not in the list are removed; only names matching the slug class are touched; nothing at all is removed when a step before fails | `tests/vm-runner.sh` |
| AC-316 | The container is replaced when `CONFIG_REV`, the image or the `io.gh-runner.repos` label differs, and only then; its flags hold the 002 limits plus the `/run/gh` tmpfs | `tests/vm-runner.sh`: argv checker, I5, I8, I20 |
| AC-317 | The helper checks every repository (private, not infra), prints one aligned token line, polls all for `online`, keeps exit codes 20 to 27, and names no repository | `tests/runner-api.sh` |
| AC-318 | `ci.yml` keeps two steps, the same `DILU_KEYS`, the same guard, masks repositories and tokens before use, and uses the plural wrapper names | `tests/vm-setup.sh`, `tests/repo.sh` |
| AC-319 | No output channel of the scripts holds a repository name or a token, for any list | `tests/vm-runner.sh`, `tests/runner-api.sh`: property |
| AC-320 | The health step fails and rolls back when the listener count is wrong, and prints a `mem` line | `tests/vm-runner.sh` |
| AC-321 | README and the 003 quickstart state the shared-uid trade-off, the private same-owner rule, manual runner removal and the 14-day removal | `tests/repo.sh` text check |
| AC-322 | Every 002 behaviour test still passes: busy exit 75, replacement and restore, firewall, isolation, swap, boot order | `tests/vm-runner.sh` existing cases |
| AC-323 | Two repositories online; two simultaneous jobs run one after the other; a 002 runner migrates with no new token; idle memory with 2 and 3 listeners recorded | Live: quickstart Q1 to Q5 |

## Success Criteria

- With two repositories listed, a run of `vm-setup` ends with both runners online.
- A second run on a converged VM prints `unchanged` for every step and requests no token.
- Two jobs queued together finish one after the other, none fails because of the lock.
- Idle memory with two listeners is below 200 MiB of the 512 MiB (an estimate to confirm in Q5).

## Out of Scope

- One container per repository, an organisation-level runner, ephemeral runners.
- Parallel jobs across repositories.
- Isolating repositories from each other (they share uid 10001; see plan.md R1).
- Deregistering a removed repository through the API (the removed repository is no longer in the list CI reads, and the PAT may not go to the VM).
- A process manager, per-listener restart, a scheduler or fair queueing.
- More than three repositories.
- Changing the firewall, the swap, the boot hook or the base image.
