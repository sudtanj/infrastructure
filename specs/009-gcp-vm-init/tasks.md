# Tasks: GCP VM init for tailscale and feiyi, scripts renamed to gcp-vm

**Input**: [plan.md](./plan.md), [spec.md](./spec.md), [quickstart.md](./quickstart.md). The workflow text, the VM-side contract and the rule tables in plan.md "Interfaces" are the frozen contract. If a task must change the contract, edit plan.md in the same commit.

**Tests**: constitution V. qa writes the T005 rules first (they fail until the other tasks land). All checks live in `tests/repo.sh`, plus the path and cap edits in `tests/vm-runner.sh`, `tests/vm-setup.sh` and `tests/public.sh`.

## Format: `[ID] [P?] [Story] [OWNER?] Description`

- **[P]**: can run in parallel with the other [P] tasks of its phase.
- **[Story]**: US1 to US5 from spec.md.
- **[OWNER]**: only the owner can do it. An agent never marks these done.

## Rules for every task

- Principle VI: no real project ID, VM name, zone, email, tailnet, node name, repository name or secret in any file, fixture, commit or PR text. Placeholders only. Copy the dilu-runner digest and the checkout SHA from `ci.yml`.
- The dev machine has 1 GB: no Docker, no builds, no `tests/repo.sh` run (about 10 minutes). Check syntax with `bash -n` only; push the branch and read the `test` job in CI.
- `tests/repo.sh` runs in dilu-runner: bash 5.3 builtins only. No `grep`, `sed`, `awk`, `mktemp`, `rm`, `curl`, `git`, and no `command rm`.
- The VM scripts run on the VM with its own tools, so they may use `awk`, `sed`, `grep`, `curl`, `ip`, `ss`, `cmp`, `tee`. Only `main()` and the final call at top level.
- Never print a secret value, address, hostname, tailnet, node name, tag or container id to fd 3 or to the workflow log.
- Prose: no em dashes, no filler. Commits end with the Co-Authored-By line the repository uses. Never force-push, never push to `main`.
- Do not edit `scripts/gcp/bootstrap.sh`, anything under `specs/` except `specs/009-gcp-vm-init/`, or the constitution (plan D2).

## Phase 1: The rename (sequential, blocks everything)

- [ ] T001 [US1] Rename and follow every reference. Files: all listed here.

  **Goal**: AC-001, AC-002, FR-001, FR-002. No behaviour change.

  **Build**:
  - `git mv scripts/vm scripts/gcp-vm`; `git mv .github/workflows/vm-run.yml .github/workflows/gcp-vm-run.yml`. Keep file modes (all 644).
  - `.github/workflows/ci.yml`: `environment: gcp-vm` (line 78) and the two script paths (lines 102, 103). Nothing else. Job and group stay `vm-setup`.
  - `scripts/gcp-vm/{setup,runner,boot}.sh`: comment paths only (the `setup.sh` header comment, the `boot.sh` plan comment if it names a path). Do not change any output prefix (plan D1).
  - `tests/vm-runner.sh` lines 2, 16, 17; `tests/vm-setup.sh` every `scripts/vm/` (about 20 places); `tests/public.sh` lines 30, 259, 275, 289 to 291; `docker-images/gh-runner/probe.sh` line 8 comment (plan D3); `CLAUDE.md` line 5.
  - `tests/repo.sh`: every `scripts/vm/` and `environment: vm` in the `vm-setup` rules and fixtures (lines about 935, 1129, 1147, 1236 to 1246, 1328, 1356 to 1363, 1728, 1743, 1744, 2135, 2333); rename the tag `vm-run-expr` to `vm-setup-expr` (rule and two fixtures). Leave the `# vm-run` section for T005.
  - Find them with `grep -rn` over the working tree, excluding `.git` and `specs/`.

  **Acceptance criteria**: a search outside `specs/` finds no `scripts/vm/`, no `vm-run` without a `gcp-` prefix (except inside the section T005 owns) and no `environment: vm`; `bash -n` passes on every changed script; `git diff <base> -- scripts/gcp/bootstrap.sh specs/001-ci-vm-iap specs/002-vm-gh-runner specs/006-docker-images specs/007-feiyi-image specs/008-vm-run` is empty; the `ci.yml` diff is exactly three changed lines.

  **Constraints**: `git mv`, not copy and delete, so history follows. No other edit in these files.

## Phase 2: Scripts, tests and docs (parallel after T001)

- [ ] T002 [P] [US4] `runner.sh` rebalance and its test.

  **Goal**: AC-010, AC-011 (static half), FR-005, FR-006.

  **Files**: `scripts/gcp-vm/runner.sh`, `tests/vm-runner.sh`.

  **Build**: on the runner `docker run` line change `--memory 256m` to `--memory 160m`, keep `--memory-swap 512m`, `--cpu-shares 128`, `--oom-score-adj 1000`. `CONFIG_REV=5` becomes `6`. Add a comment at the memory flag naming the budget: `640 + 160 + 80 = 880 MB of caps on a 1 GB VM`. The registration container keeps `--memory 256m` (line 303). In `tests/vm-runner.sh`: lines 850, 872, 887 use `160m` for the run container, line 417 keeps `256m` for registration, line 926 wants rev 6 with its message.

  **Acceptance criteria**: `runner.sh` holds the four flags and `CONFIG_REV=6`; the registration flag list is unchanged; `bash -n` passes; CI `tests/vm-runner.sh` passes.

  **Constraints**: nothing else in `runner.sh` changes. `BOOT_REV_EXPECTED` stays 5.

- [ ] T003 [P] [US2] `scripts/gcp-vm/tailscale.sh`.

  **Goal**: AC-019 to AC-025, AC-027, AC-028; FR-003, FR-007, FR-008.

  **Files**: `scripts/gcp-vm/tailscale.sh` (new, mode 644, `#!/usr/bin/bash`).

  **Build**: port `/home/paseo/workspace/infrastructure-tools/bash-scripts/init-tailscale.sh` as plan.md "scripts/gcp-vm/tailscale.sh" says: the VM-side contract (lock `/run/gcp-vm-tailscale.lock`, log `/var/log/gcp-vm-tailscale.log`, `say` on fd 3, `allowed=(TS_AUTHKEY TS_HOSTNAME TS_PING_PEER CODEX_BASE_URL)`, `GCPVM_IN_*` import and unset, ERR and signal traps), the step table, input validation, the fail-on-empty-key rule placed before any network change, `file:` auth key with the argv fallback, `--url` on every curl. All reference `echo` detail becomes `printf ... >>log`-style output through the redirect; only `say` writes to fd 3. Reference `renice` and `ionice` lines stay (best effort).

  **Acceptance criteria**:
  - `gcpvm-toplevel`, `gcpvm-lock`, `gcpvm-fd3`, `gcpvm-trace`, `gcpvm-allowlist`, `ts-limits`, `ts-noargv` (T005) pass.
  - Review against the reference, section by section: DNS64, bin dir (exec test, bind mount, tmpfs), version check with `find -mmin`, install and update with `.bak` restore, sysctl with the `accept_ra` guard, unit text with the three limits, enable, restart only when needed, `up` versus `set`, health checks 1 to 10, peers (strict and auto), identity block. Each is present or its omission is listed in the pull request.
  - No `TS_EXTRA_ARGS`, `TS_BIN_DIR` override or `FORCE` read from the environment.
  - Second run on a converged VM: every step label ends `unchanged` and `tailscaled` is not restarted (code review: the restart condition).

  **Constraints**: no private-range address literal (`public.sh` fails on it). Tag `tag:home` and hostname default `gcp-free-tier-vm` are the only fixed identifiers. No value, tailnet, node name or IP on fd 3, including in `failed` lines. `unit` content must put `MemoryHigh=48M`, `MemoryMax=80M`, `CPUQuota=20%`.

- [ ] T004 [P] [US3] `scripts/gcp-vm/feiyi.sh`.

  **Goal**: AC-012 to AC-020, AC-026, AC-027, AC-028, AC-029; FR-003, FR-004, FR-005, FR-008.

  **Files**: `scripts/gcp-vm/feiyi.sh` (new, mode 644).

  **Build**: port `/home/paseo/workspace/infrastructure-tools/bash-scripts/init-feiyi.sh` as the plan's difference table says. Fixed caps as constants with the budget comment. `CONFIG_REV=9`. `PULL_TIMEOUT_SECS=360`. `redact()` covers `CODEX_API_KEY GH_TOKEN ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN PASEO_PASSWORD FEIYI_BACKUP_TURSO_TOKEN FEIYI_BACKUP_PASSPHRASE` plus `GH_EMAIL`, and the token-shape `sed`. Secrets reach `docker run` and `docker exec` through `--env-file` on files under `/run`, mode 600, removed right after use and by an `EXIT` trap. Legacy functions, 5 s gate and rollback kept; `on_err` and `on_signal` call `restore_legacy` while the legacy container is stopped and feiyi is not yet stable. No `fallocate`, no `/swapfile`, no `swappiness`; log `swap none` when `swapon --show --noheadings` is empty.

  **Acceptance criteria**:
  - `gcpvm-*` and `feiyi-*` rules from T005 pass.
  - Review against the reference: preflight, zram, DNS64 modes and the `--dns` pair, required keys, drop-ins, pull with timeout, hash and skip, `stop_legacy`, `restore_legacy`, `remove_legacy`, port check before volume creation, `docker run` flag list (only the caps differ), wait loop, Codex seeding, gh credential helper, Codex endpoint check (never fails), legacy finish. Each present or its omission listed in the pull request.
  - `grep`-style check by eye: no `-e NAME=` argument carries a secret; the pairing line is not printed.
  - Second run with equal hash: label `container unchanged`, container start time untouched.

  **Constraints**: same as T003. `--cpus 1.75`, `--memory-reservation 512m`, `--pids-limit 320`, `--ulimit nproc=640:640`. `PASEO_DOCKER_SOCKET` and `DOCKER_SOCK` stay script defaults.

- [ ] T005 [P] [US1, US5] `tests/repo.sh`: the new rules, markers renamed.

  **Goal**: AC-001, 004 to 010, 014, 028, FR-012, FR-013.

  **Files**: `tests/repo.sh` only (the section between `# vm-run BEGIN` and `# vm-run END`, which becomes `# gcp-vm-run BEGIN` and `# gcp-vm-run END`).

  **Build**, in this order, each a small commit-sized change:
  1. Re-point the section: `vr_file`, `re_vr_script`, `scripts/gcp-vm/`, job name `gcp-vm-run`, environment `gcp-vm`, guard message, failure text for a missing workflow.
  2. `vmrun-input` exact input list and order; `vmrun-block` unchanged mechanism; `vmrun-order`.
  3. `vmrun-runblock` template table (`runner` from `vm-setup`'s lines; `tailscale` and `feiyi` from plan.md "Workflow"), `VR_KEYS` capture in `vr_parse`.
  4. `vmrun-keys` (a to e), `check_vm_drift` `DILU_KEYS` prefix compare.
  5. `check_old_names` and `vmrun-oldname` over the fixed file list; the old strings built by concatenation.
  6. `check_gcpvm_script NAME TEXT FILE` and the `gcpvm-*`, `feiyi-*`, `ts-*`, `gcpvm-runner-caps` rules; run on the real files when they exist, else fail with a message naming the missing file.
  7. Fixtures from plan.md "Fixtures to add" (all of them) and the three properties (drop-a-line, drop-a-key, drop-a-cap).
  8. Update the existing fixtures of the section for the new real file (`vr_mut` strings that name `RUN_RUNNER`, `scripts/vm/runner.sh`, `vm-run:`).

  **Acceptance criteria**: on the real tree after T007, `tests/repo.sh` ends `ok repo: ...`. Every fixture fails with exactly its tag. `bash -n tests/repo.sh` passes. Added CI time is noted in the pull request.

  **Constraints**: no `command rm`, no external tool. Fail closed on anything the line parser cannot read. Do not weaken an existing rule. The test header comment must say the exact-lines rule catches accidental drift only; review and the `main` ruleset are the real control.

- [ ] T006 [P] [US1] README and CLAUDE.md.

  **Goal**: AC-032, FR-015.

  **Files**: `README.md`, `CLAUDE.md` (line 5 is T001's).

  **Build**: rename every old name; rewrite the "Run a VM script by hand" section for three scripts: workflow `gcp-vm-run`, order `tailscale`, `feiyi`, `runner`, stop on first failure, nothing ticked fails fast, the four-place rule for a new script plus the key-list rule; the resource budget table from plan.md; the Bitwarden keys per script (names only); the owner steps from the spec in order; accepted risks R1 (last run wins, which repository owns the VM), R2 (reboot), R3 (job cap, retry feiyi alone); how to run each script by hand; the new Layout bullets. Environment line: `gcp-vm`, limited to `main`. Keep the runner section's "256 MiB" text updated to 160 MiB.

  **Acceptance criteria**: every item present; no real identifier; no em dashes; `vmrun-oldname` and `tests/public.sh` pass.

  **Constraints**: README and CLAUDE.md only. Do not describe a feature that is not built.

## Phase 3: Workflow and integration

- [ ] T007 [US1, US5] `.github/workflows/gcp-vm-run.yml`. Needs T003, T004, T005.

  **Goal**: AC-004 to AC-009, FR-009 to FR-012.

  **Files**: `.github/workflows/gcp-vm-run.yml`.

  **Build**: apply plan.md "Workflow" exactly: name, job, environment, three inputs, three env lines, step-2 guard, `DILU_KEYS` (28 keys), the three blocks. Copy the `runner` block lines from `ci.yml`'s `vm-setup`, do not retype them. The `tailscale` and `feiyi` blocks are copied from plan.md; the key lists match the `allowed=` arrays of T003 and T004.

  **Acceptance criteria**: `tests/repo.sh` passes in CI; step 2 mentions no secret, `dilu-env`, `dilu-gcp-ssh` or the API helper; `${{` appears only on the three job-level `RUN_*` lines and the token entry; no placeholder digest or SHA remains.

  **Constraints**: no comment, `set +e`, `trap`, `|| true` or `set -x` in the run block; no input description holding `scripts/`; no `GITHUB_ENV`, `GITHUB_OUTPUT` or `GITHUB_PATH`; no free-text input.

- [ ] T008 Integrate and verify (after T001 to T007).

  **Steps**: `bash -n` on every changed `*.sh`; push; open the pull request; read the `test` job; fix findings in the owning file. `git diff <base> --stat` shows only the files in plan.md "Project Structure" and `specs/009-gcp-vm-init/`. Read the two new scripts once more for any `echo` or `printf` that reaches fd 3 with a value. Write the pull request text: decisions D1 to D7, the omitted reference features, the `probe.sh` side effect, and the live checks left for the owner.

  **Acceptance criteria**: `test` green; the stat matches; `bootstrap.sh` and old `specs/` folders unchanged; the pull request text lists omitted reference sections.

  **Constraints**: never force-push; never push to `main`.

## Phase 4: Owner

- [ ] T009 [OWNER] Before merge: create and limit `gcp-vm` (selected branches, exactly `main`), move `BWS_ACCESS_TOKEN` into it, create the 22 new Bitwarden keys (empty value for unused ones; confirm the empty value is accepted, quickstart 1), copy the two feiyi volumes on the VM.

- [ ] T010 [OWNER] After merge: delete the `vm` environment; run quickstart 2 to 9; decide whether the reboot limitation stays (quickstart 9). An agent writes the results into `spec.md` Status.

## Optional (not built unless the lead asks)

- [ ] T015 [P] A stub-based `tests/gcp-vm-feiyi.sh` in the `tests/vm-runner.sh` style that runs `feiyi.sh` from a copy with stubbed `docker`, `ss`, `curl` and `systemctl` and proves the legacy rollback, the 5 s gate and the env-file removal. It would close most of risk R6. It costs a few hundred lines.

## Dependencies

- T001 first. T002 to T006 in parallel after it (T005 is the longest). T007 after T003, T004, T005. T008 after T007. T009 before merge, T010 after.
- Task count: 10 (8 for agents, 2 for the owner), plus one optional.
