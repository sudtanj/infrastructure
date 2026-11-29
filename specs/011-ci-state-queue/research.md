# Research: scheduled tick runs and the vault login

Read on 2026-11-29 from the tree at `origin/main` 77a269a. The 2026-11-28 research (queue primitive, cipher, `bw` packaging) is in `deferred/research-full.md`; entries R-A to R-D there are deferred, R-C is superseded by R-2 below.

## R-1 The atomic claim

**Decision**: a GitHub release per claimed slot, tag `factory-ci-schedule/<project>/<slot>-<n>`, created with `POST /repos/{o}/{r}/releases`. A second create of one tag answers 422 `already_exists`.

**Evidence**: GitHub's REST "Create a release" documents `tag_name` and the validation error `already_exists` for it; a ref create documents 422 "Reference already exists". A release has a mutable `body`, so the outcome and the creator's epoch live in one object; a bare ref has neither. Names are computable (`due` is known to `plan`), so no listing is needed: one `GET releases/tags/<tag>` per project per tick.

**Rejected**: bare tag (no state, no clock), annotated tag (three calls), commit statuses (1000 cap), a shared file (races), the store repo of the first design (owner dropped it).

**Open**: tags with `/` in `releases/tags/{tag}` and the tag lookup lag after a create are proven by canary C3; fallback is `matching-refs` plus `GET releases/{id}`.

## R-2 `bw` on the tick VM

**Decision**: standalone `bw-oss-linux-<version>.zip` installed by a workflow step in the `run` job, SHA-256 pinned in the step.

**Evidence**: `factory-ci-tick.yml` `run` job: `docker cp "$id:/rust-ci-runner"` then runs the binary on the VM; `bws` is installed by its own step. The 2026-11-28 research (read with `gh api` and `sha256sum` then) recorded for `cli-v2026.10.1`: the zip is 45,802,496 bytes, sha256 `53384064abe7555039281bc2e6fe51846368ba60db9b7ba89de183409d7f6738`, holds one 143 MB dynamically linked x86-64 ELF needing glibc up to 2.28, which `ubuntu-24.04` has. Not re-verified today; T020 does it.

**Rejected**: image-only `bw` (never reaches the VM), Node bundle (VM Node version), `docker run` image (extra pinned variable, container holding credentials).

## R-3 Selecting steps per run kind

**Decision**: `schedule = true` on a step; `for_push()` drops marked steps, `for_schedule()` keeps them with their transitive needs. **Evidence**: `Pipeline::only` already walks `depends_on`; `load_pipeline` is the single entry used by `ci`, `local` and `job`. **Rejected**: a list in `[schedule]`, a second file.

## R-4 Domain match

**Decision**: https URI, no userinfo, host equals the domain or ends with `.<domain>`, lowest item id first. **Evidence**: owner decision of 2026-11-29. The suffix test with a leading dot avoids `evilhoneygain.com`; the userinfo rule avoids `https://honeygain.com@evil.test`. **Rejected**: exact host only (owner asked for subdomains), public-suffix logic (a dependency for no case here).

## R-5 No signal handler

**Decision**: none. **Evidence**: `grep -rn "SIGTERM\|signal" rust-ci-runner/src` finds nothing; a handler needs `libc` as a direct dependency (locked transitively at 0.2.191). The stale rule already re-runs a dead claim after 3600 s. **Cost**: a one-hour delay after a cancel and a possible second run of that slot.

## R-6 Cadence and cron

The tick has `workflow_dispatch` only; `factory-ci-lint-workflow.sh` has a `schedule` mutation that must fail, so a cron line is refused by the repo's own lint. The outside dispatcher runs about every 5 minutes. The 013 amendment's doubled cadence does not exist.

## R-7 Where the tests run

No-server modules run in the first command. `ledger_http_tests` and `job_schedule_tests` start servers and get their own process groups in `rust-ci-runner/.factory-ci.toml` with matching `--skip` flags, as `export_tests` and `hub_tests` do.
