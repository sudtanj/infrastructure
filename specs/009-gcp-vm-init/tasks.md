# Tasks: GCP VM init for tailscale and feiyi, scripts renamed to gcp-vm

**Input**: [plan.md](./plan.md), [spec.md](./spec.md), [quickstart.md](./quickstart.md), and the three reviews. The workflow text, the VM-side contract and the rule tables in plan.md "Interfaces" are the frozen contract. If a task must change it, edit plan.md in the same commit.

**Tests**: constitution V. qa writes the T005 and T006 tests first; they fail until the other tasks land.

## Format: `[ID] [P?] [Story] [OWNER?] Description`

- **[P]**: can run in parallel with the other [P] tasks of its phase.
- **[Story]**: US1 to US5 from spec.md.
- **[OWNER]**: only the owner can do it. An agent never marks these done.

## Rules for every task

- Principle VI: no real project ID, VM name, zone, email, tailnet, node name, repository name or secret in any file, fixture, commit or PR text. Placeholders only. Copy the dilu-runner digest and the checkout SHA from `ci.yml`.
- The dev machine has 1 GB: no Docker, no builds, no test runs. Check syntax with `bash -n`; push and read the `test` job in CI (the whole job takes about 2 minutes).
- `tests/repo.sh` and `tests/gcp-vm-init.sh` run in dilu-runner: bash 5.3 builtins only. No `grep`, `sed`, `awk`, `mktemp`, `rm`, `curl`, `git`, and no `command rm` (use the guarded cleanup pattern of `tests/vm-runner.sh`).
- The VM scripts run on the VM with its own tools. Only comments, `main()` and the final call at top level. Port the reference by minimal change: wrap and indent, do not convert statements to `local x=$(cmd)`.
- Never print a secret value, address, hostname, tailnet, node name, tag or container id to fd 3. `say` arguments are literals or `$step`, `$LINENO`, `$action`.
- Prose: no em dashes, no filler. Commits end with the repository's Co-Authored-By line. Never force-push, never push to `main`.
- Do not edit `scripts/gcp/bootstrap.sh`, `docker-images/`, the constitution, or `specs/` outside `specs/009-gcp-vm-init/`.

## Phase 0: Baseline

- [ ] T000 [OWNER] One green push `vm-setup` run before merge (critique M2).

  **Goal**: the runner, host swap and `vm-setup` path are known to work before this feature builds on them.

  **Steps**: the last 7 pushes to `main` ended red; the latest exits with status 2 about 2 s after `dilu-env` starts, which fits a missing or malformed `GH_RUNNER_PAT` or `GH_RUNNER_REPO` (`scripts/ci/gh-runner-api.sh`). Read the run in Loki by `run_id`, fix the value in Bitwarden, re-run `vm-setup` on `main`, record the green run id and the output of `free -m` and `swapon --show` on the VM in the pull request.

  **Acceptance criteria**: one green `vm-setup` run on `main`; the runner shows `online`; swap state recorded.

## Phase 1: The rename (sequential, blocks everything)

- [ ] T001 [US1] Rename and follow every reference.

  **Goal**: AC-001, AC-002, FR-001, FR-002. No behaviour change.

  **Build**:
  - `git mv scripts/vm scripts/gcp-vm`; `git mv .github/workflows/vm-run.yml .github/workflows/gcp-vm-run.yml`. Keep modes (644).
  - `.github/workflows/ci.yml`: `environment: gcp-vm` (line 78) and the two script paths (lines 102, 103). Nothing else.
  - `scripts/gcp-vm/{setup,runner,boot}.sh`: comment paths only. No output prefix changes; `BOOT_REV` stays 5.
  - `tests/vm-runner.sh` lines 2, 16, 17; `tests/vm-setup.sh` every `scripts/vm/`; `tests/public.sh` lines 30, 259, 275, 289 to 291; `CLAUDE.md` line 5.
  - `tests/repo.sh`: every `scripts/vm/` and `environment: vm` in the `vm-setup` rules and fixtures (lines about 935, 1129, 1147, 1236 to 1246, 1328, 1356 to 1363, 1728, 1743, 1744, 2135, 2333). Leave the `# vm-run BEGIN/END` section for T005.
  - Do not touch `docker-images/gh-runner/probe.sh` (its comment keeps the old path).

  **Acceptance criteria**: a search outside `specs/` finds no `scripts/vm/`, no `vm-run` as a name (`vm-runner` is fine), no `environment: vm`, except the `probe.sh` comment and the section T005 owns; `bash -n` passes; `git diff <base> -- scripts/gcp/bootstrap.sh docker-images specs/00[1-8]*` is empty; the `ci.yml` diff is three lines.

  **Constraints**: `git mv`, not copy and delete.

## Phase 2: Scripts, tests and docs (parallel after T001)

- [ ] T002 [P] [US4] `runner.sh` rebalance and its test.

  **Goal**: AC-010, FR-005, FR-006.

  **Files**: `scripts/gcp-vm/runner.sh`, `tests/vm-runner.sh`.

  **Build**: run container `--memory 160m` (keep `--memory-swap 512m --cpu-shares 128 --oom-score-adj 1000`); `CONFIG_REV=6`; a comment naming the budget `640 + 160 + 80 = 880 MB of caps on a 1 GB VM`. The registration container keeps `--memory 256m`. In `tests/vm-runner.sh`: lines 850, 872, 887 use `160m`, line 417 keeps `256m`, line 926 wants rev 6; add fixtures 13 and 14 of plan.md.

  **Acceptance criteria**: the four flags and `CONFIG_REV=6` present; `bash -n`; `tests/vm-runner.sh` green in CI.

  **Constraints**: nothing else in `runner.sh` changes; `BOOT_REV_EXPECTED` stays 5.

- [ ] T003 [P] [US2] `scripts/gcp-vm/tailscale.sh`.

  **Goal**: AC-021 to AC-025, 027, 028; FR-003, FR-007, FR-008.

  **Files**: `scripts/gcp-vm/tailscale.sh` (new, 644).

  **Build**: port `/home/paseo/workspace/infrastructure-tools/bash-scripts/init-tailscale.sh` as plan.md "scripts/gcp-vm/tailscale.sh" says: the VM-side contract, the step table, `precheck` before any change, `.sha256` verification before `tar`, `file:` key with fail-closed probe, `OOMScoreAdjust=-900` in the unit and a live `/proc` write, `curl --proto '=http,https' --max-redirs 0`, `redact()` with `tskey-` and login URLs. Constants: hostname, tag, exit node on, accept routes on, DNS64 auto, 720 minutes. Remove the reference's `TS_EXTRA_ARGS`, `TS_BIN_DIR`, `TS_AUTHKEY_FILE`, `TAILSCALE_*` aliases, `FORCE`, `TS_FORCE_REAUTH`, `TS_DNS64` modes and enum `case` blocks.

  **Acceptance criteria**: `tests/gcp-vm-init.sh` Tailscale, Output, Secrets and Shape groups pass; review against the reference section by section (each present or its omission listed in the pull request); `NeedsLogin` with a key re-enrols; second run on a converged VM prints no `changed` and does not restart `tailscaled`.

  **Constraints**: no private-range literal; no `--authkey` or `--auth-key=$` on any command line; `up` output to the log only.

- [ ] T004 [P] [US3] `scripts/gcp-vm/feiyi.sh`.

  **Goal**: AC-012 to AC-018, 026 to 029; FR-003 to FR-005, FR-008.

  **Files**: `scripts/gcp-vm/feiyi.sh` (new, 644).

  **Build**: port `/home/paseo/workspace/infrastructure-tools/bash-scripts/init-feiyi.sh` per plan.md "scripts/gcp-vm/feiyi.sh": password rule, `input` validation, fixed caps with the budget comment, `CONFIG_REV=9`, `PULL_TIMEOUT_SECS=360`, `recover`, `:prev` tag, `protect` via `/proc`, `firewall` chain, `--env-file`, the stdin seed, legacy functions with restore on ERR, TERM, HUP, INT, `trap '' PIPE`, `9>&-` on the background pull. Remove `PASEO_DOCKER_SOCKET`, `DOCKER_SOCK`, `SOCK_*`, `INIT_DEBUG`, `HOST_RESERVE_MB`, `MEM_MB`, `CPU_LIMIT`, `PIDS_LIMIT`, `CONTAINER_SWAP_MB`, the host swap file, swappiness, the drop-in loop, and the `DNS64_MODE` modes (auto detection stays).

  **Acceptance criteria**: `tests/gcp-vm-init.sh` Output, Secrets, Password, Firewall, Migration, Idempotence, Port, Pull, SIGPIPE, Env file and Shape groups pass; review against the reference function by function (preflight, zram, DNS64 and `--dns`, required keys, pull, hash, legacy trio, port check, `docker run` flags, wait loop, seeding, gh credential helper, Codex check, legacy finish), each present or its omission listed in the pull request.

  **Constraints**: as T003. Caps exactly: `--memory 640m --memory-reservation 512m --cpu-shares 1024 --cpus 1.75 --oom-score-adj -500 --pids-limit 320 --ulimit nproc=640:640`.

- [ ] T005 [P] [US1, US5] `tests/repo.sh`: workflow rules.

  **Goal**: AC-004 to AC-010, 014; FR-012, FR-013.

  **Files**: `tests/repo.sh`, section `# vm-run BEGIN` to `# vm-run END` (markers unchanged).

  **Build**: re-point the section as plan.md "tests/repo.sh changes" says; `vmrun-input` order, `vmrun-order`, the `vmrun-runblock` template table, `vmrun-keys` (prefix, duplicates, listed keys, scripts read only their names, hard-coded lists, no key in `--command`), `vmrun-steps` three-term guard, `check_vm_drift` prefix compare; the 12 fixtures and two properties. Rule `vm-env` (line 935) wants `gcp-vm`. No `vmrun-oldname`.

  **Acceptance criteria**: after T008 `tests/repo.sh` ends `ok repo: ...`; each fixture fails with exactly its tag; `bash -n` passes; added CI time noted in the pull request.

  **Constraints**: no external tool; fail closed on unreadable YAML; do not weaken an existing rule; the header comment says the exact-lines rule catches accidental drift only.

- [ ] T006 [P] [US3] `tests/gcp-vm-init.sh` (new, required).

  **Goal**: AC-013 to AC-018, 021 to 029, FR-011.

  **Files**: `tests/gcp-vm-init.sh` (new, 755 like the other tests; `ci.yml` runs `tests/*.sh`).

  **Build**: follow `tests/vm-runner.sh` (copies of the scripts with scratch paths, exported stubs through `BASH_ENV`, a stub log, fake sentinel values). Groups and assertions as in plan.md "tests/gcp-vm-init.sh". Include the text rules (top level shape, `say` argument rule, banned constructs, cap strings once, size under 96 KiB).

  **Acceptance criteria**: every group in the plan's table has at least one passing and one failing (mutated copy) case; the file ends `ok gcp-vm-init: ...`; `bash -n` passes.

  **Constraints**: builtins only; no real value; stubs never contact a network.

- [ ] T007 [P] [US1] README and CLAUDE.md.

  **Goal**: AC-032, FR-015.

  **Build**: rename every old name; update the three runner-memory spots (README lines about 24, 36, 37) to 160 MiB; rewrite "Run a VM script by hand" for three scripts (order, stop on first failure, nothing ticked fails fast, separate first dispatches, the four-place rule plus the key-list rule); the budget table from plan.md with the clamping and swap notes; Bitwarden keys per script (names only, 18 new, `PASEO_PASSWORD` required); the owner steps in the L12 order; where step output is read (Loki by `run_id`); accepted risks R1 to R3, reboot (plain wording), exit node, host-network feiyi, `:latest`; how to run each script by hand; Layout bullets; a note that the first push run after a feiyi-first deploy restarts the runner once (firewall chain order).

  **Acceptance criteria**: every item present; no real identifier; no em dashes; `tests/public.sh` passes.

## Phase 3: Workflow and integration

- [ ] T008 [US1, US5] `.github/workflows/gcp-vm-run.yml`. After T003, T004, T005 and T007.

  **Goal**: AC-004 to AC-009; FR-009 to FR-012.

  **Build**: apply plan.md "Workflow" exactly. Copy the `runner` lines from `ci.yml`; paste the two new blocks from the plan; key lists equal the names each script reads.

  **Acceptance criteria**: `tests/repo.sh` passes; no placeholder digest or SHA; `${{` only on the three `RUN_*` lines and the token entry; the full-tree search is clean: outside `specs/`, no `scripts/vm/`, no `vm-run` as a name and no `environment: vm`, except the comment in `docker-images/gh-runner/probe.sh`. Exempt: `specs/008-vm-run` references (a feature folder name, not renamed), `vm-runner` in any form, and the `# vm-run BEGIN/END` markers.

  **Constraints**: no comment, `set +e`, `trap`, `|| true`, `set -x`, `GITHUB_*` file or `scripts/` text in an input description in the run block.

- [ ] T009 Integrate and verify (after T001 to T008).

  **Steps**: `bash -n` on every changed script; push; read the `test` job (about 2 minutes; note before and after); `git diff <base> --stat` matches plan.md "Project Structure"; read both new scripts once more for any value reaching fd 3. Pull request text: lead decisions, planner calls, omitted reference sections, accepted risks, live checks left for the owner.

  **Constraints**: never force-push; never push to `main`.

## Phase 4: Owner

- [ ] T010 [OWNER] Before merge: quickstart 1. Create and limit `gcp-vm`, copy `BWS_ACCESS_TOKEN` into it (do not move), run the B-2 proofs and paste the output into the pull request, create the 18 Bitwarden keys with non-empty values (`-` for unused optional keys), check the VM tool list, check the VM service account, copy the two feiyi volumes.

- [ ] T011 [OWNER] After merge: quickstart 2 to 10; delete `vm` 14 days after the first green run and a green weekly `vm-setup`. An agent writes the results into `spec.md` Status.

## Dependencies

- T000 before merge only. T001 first. T002 to T007 in parallel after it. T008 after T003, T004, T005, T007. T009 after T008. T010 before merge, T011 after.
- Task count: 12 (9 for agents, 3 for the owner).
