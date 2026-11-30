# Critique of the 011 plan (scheduled runs, vault login, manual step run)

Reviewed at a1d9089 before any code. Read: spec.md (scope table, FR-038, FR-075, FR-082 to FR-089), plan.md, tasks.md, research.md, quickstart.md, contracts/*, devops-assessment.md, threat-model.md; the code `rust-ci-runner/src/{ci,job,watch,plan,engine}.rs`, `Dockerfile`, `.factory-ci.toml`; `.github/workflows/{factory-monorepo-ci,factory-ci-tick,factory-ci-selftest}.yml`; the frozen `.github/scripts/{factory-ci-job,factory-ci-lint-workflow,test-factory-monorepo-ci}.sh`. Nothing was run: no cargo, docker, `bw`, `bws`, no secret read. The `bw` flag behaviour, GitHub ruleset permissions and the contents of `bitwarden-cli-*-npm-build.zip` are unverified here.

Ranks: blocker (cannot ship as written), major (will fail or waste work in practice), minor.

## Blockers

### B1. T032 cannot pass the frozen `test-factory-monorepo-ci.sh`

`factory-ci-selftest.yml` runs `.github/scripts/test-factory-monorepo-ci.sh` (frozen, cannot be edited). Two lines of the planned workflow edit break it:

- The script requires `REF: ${{ inputs.<name> }}` or `github.event.inputs.<name>` (regex `^\s+REF: \$\{\{ (inputs|github\.event\.inputs)\.[a-z]+ \}\}`). The amendment `REF: ${{ inputs.step != '' && 'main' || inputs.ref }}` does not match.
- The script fails any `$` on the `docker run` line that sits outside double quotes (the awk "unquoted $" check). `${STEP:+--step "$STEP"}` starts with an unquoted `$`.

Fix: pass `--step "$STEP"` on the line, always quoted, and let the runner treat an empty value as "no step" (`parse_args` currently takes `--step ""` as `Some("")`; define empty as none). Drop the `REF` forcing: the runner already refuses any ref other than `main` for a step run (`step not allowed`), so the workflow expression is a second copy of the same rule. Update contracts/config-files.md and T032 to match, and run the script before the PR, not after.

### B2. Two new Rust tests read files the runner pipeline does not mount

- T020: "a Rust test that reads the workflow file" (`.github/workflows/factory-ci-tick.yml`).
- T040/FR-085: `alerts_tests.rs` reads `contracts/loki-lines.md` (under `specs/`) and `rust-ci-runner/alerts/factory-ci.yaml`.

The manual `ci` and the tick mount only the project folder (`rust-ci-runner/`) as `/workspace`, so `../.github` and `../specs` do not exist in the `rust-ci-runner` pipeline that quickstart section 1 and T017 make the gate for the tag. The selftest has a full checkout, so it would pass there and hide the failure. The existing `image_tests::the_real_hello_static_passes` reads `../docker/hello-static` the same way; confirm in the last pipeline run whether it passes before copying the pattern.

Fix: delete both tests. The lint script already checks the tick workflow; a YAML-versus-markdown string comparison guards nothing the alert rule needs. If an alert string must match a Loki line, put the string in one Rust constant used by both the emitter and the test, inside `rust-ci-runner/`.

## Major

### M1. The manual vault run is the largest cost and the weakest part (over-building)

What it adds: US5, FR-082 to FR-084, T030 to T035, `step not allowed`, the `step` workflow input (the B1 problem), a Node `bw` bundle plus `nodejs` in the runner image, a second `bw` pin, a workflow-forced ref, a change to the one `bws` call in `ci`, and a refusal path in 0.7.0 that 0.8.0 replaces. In 0.7.0 it runs only marked steps without `vault`, and the only consumer (Lucky Pot `claim`) has a vault, so 0.7.0 ships a feature nothing uses.

The image grows for every row: each tick `run` item does `docker pull` of the runner image and `docker cp` of one binary (tick.yml lines 169 to 172), so alpine `nodejs` (unpinned `apk`) and the bundle are pulled by every push row to serve one on-demand run.

Simpler way to test Honeygain with the vault: the production path. Delete the slot claim (`gh release delete factory-ci-schedule/<project>/<slot>-0 --cleanup-tag --yes`, already the runbook line) and the next tick (5 to 10 minutes) runs the marked step through the VM `bw`, the 10-minute cap and the real gate. That tests what will run daily. The manual image path does not: different `bw`, different container limits (`--read-only`, `--tmpfs /tmp:64m`, `--cap-drop ALL`).

Fix: cut US5 and its tasks; keep `schedule = true` and the claim path. If the owner insists on a manual run, it must use the same VM `bw` (a dispatch of the tick), not a second install. Record the decision in spec.md Clarifications.

### M2. `bw` in two places, and the tick copy installs for every matrix item

Two pins (VM zip 45.8 MB holding a 143 MB ELF; image npm-build bundle) to refresh together, two failure modes, and only the VM copy has a canary (C6). The image copy's only check is `RUN bw --version` on amd64, which does not load the dependencies a `list items` needs; arm64 gets no check. The first real exercise of the image copy would be the live Honeygain account (T035), with dark output.

The VM `install bw` step runs in every `run` matrix item (gated on `HAVE_BWS`, not on the row), so each push row of every repo downloads and unpacks about 190 MB. Lint forbids `matrix.*` outside `ITEM_BLOB`, so the step cannot skip rows that need no vault.

Fix, pick one:
1. One copy, on the VM, as planned, with the per-row cost measured in the canary and written in the README. With M1 applied this needs no other change.
2. One copy, in the image only: `vault.rs` runs `docker run --rm --entrypoint bw <image>` with the credentials passed by name (the image is already pulled on the VM by the fetch step). Needs the image reference passed to the `job` step (one line in the tick YAML) and removes the `install bw` step, the second pin and `continue-on-error`. Cost: the Node bundle must work on Alpine; unverified.

### M3. The merge gate is the biggest piece of Rust for a check that may only ever answer "use the override"

D10 and T036/T037: `protection.rs`, three endpoint reads in `github.rs` and `fake.rs`, ruleset follow-up GETs per named ruleset, a per-tick cache, a new watch key `accept_unprotected_main`, plan wiring, `ci` wiring, a FAULTS line, two canaries (C8, C8b), an extra rollback step (remove the key before going back to 0.6.0), alert and heartbeat counts. The plan itself says that on a free personal repo only the override can pass (R32), and that C8 decides which answer the token can read. C8 is one `gh api` command, so decide before writing code.

Unverified and likely wrong: `FACTORY_CI_TOKEN` is a read token for statuses and contents. Fine-grained access to `GET branches/main/protection` normally needs Administration read, so that fallback probably answers 403 and counts as "not protected". `GET rules/branches/main` does not return `bypass_actors`, so the bypass check needs the ruleset GET as well.

Fix: run the C8 command now (`gh api repos/sudtanj/factory-monorepo/rulesets`; no secret involved).
- 403 or no rulesets: delete the gate. The owner already opts in by writing `secret_branches = ["main"]` and an `id` in the Bitwarden value (an owner-only edit). Put CODEOWNERS, "no agent merge rights" and the residual risk in the README and R1.
- Rulesets exist: keep one call (`rules/branches/main`: pull request with 1 approval and code owner review, no force push, no deletion), drop the branch-protection fallback and the bypass follow-up, and keep the override.

### M4. Contradiction: does the job re-check the gate?

plan.md D10: "Rejected: a job-side re-check". plan.md D5 step 3 and T015: the job calls "the merge gate". A job-side call is possible (prepare holds `FACTORY_CI_TOKEN`) but plan and job can then disagree during the minutes between them. Pick one. Recommended: plan only (matches D10, fewer calls); delete the D5 step 3 mention and the T015 "Also: the merge gate call".

### M5. The two-release split buys nothing

D8 says the `install bw` step "is inert before" 0.8.0, and the vault code runs only on scheduled rows, so a vault bug cannot touch push rows in a single release. The split costs: the 0.7.0 refusal path (`vault unavailable` for a valid list, tested in T006, T030, T036) written in T015 and replaced in T023; two pin-first sequences (T018, T019, T024, each with two watched ticks and a clear); two canary rounds; two version bumps; and the Lucky Pot toml waits for 0.8.0 anyway.

Fix: one release, 0.7.0, with schedule, vault, results and (if M3 keeps it) the gate. Order inside the PR: tick `install bw` step first (inert), then the Rust. With M1 applied there is no Dockerfile change and no workflow input.

### M6. Release acceptance checks contradict each other

- quickstart.md section 1: for 0.7.0, `git diff --stat origin/main -- .github` is empty; for 0.8.0 it lists only `factory-ci-tick.yml`. devops-assessment.md says the same.
- tasks.md T017 and T032: 0.7.0 lists only `factory-monorepo-ci.yml`; T020: 0.8.0 lists only the tick.
- contracts/config-files.md opens with "Only `factory-ci-tick.yml` changes" and lists `rust-ci-runner/Dockerfile` and `factory-monorepo-ci.yml` under "Files that do not change", then edits the workflow below and T034 edits the Dockerfile.
- spec.md scope table lists the alert-rule file as Deferred in one row and "alert rules ... In (0.7.0)" in the last row.

An engineer running the quickstart check on 0.7.0 hits a failure the plan caused. Fix: one statement per fact once M1 and M5 are decided; delete the stale lines.

### M7. Nothing proves the claim is atomic under a concurrent create

Canary C2 creates the same tag twice in sequence (201 then 422). The guarantee the design rests on is that two simultaneous creates give one 201. The fake `two racing creates` test checks the runner's handling of answers, not GitHub. Also, 422 `already_exists` applies to an existing release for the tag; GitHub lets a release be created on an existing tag that has none. The runbook line `gh release delete ... --cleanup-tag` can leave such an orphan tag for a current slot if the tag delete fails.

Fix: make C2 two parallel POSTs (one 201, one 422); add to the runbook that a failed `--cleanup-tag` must be repeated until the tag is gone.

### M8. A Honeygain test run is blind and cannot run on a branch

- Output of a step holding secrets is dark (`engine.rs` `ship` false) and the manual run ships only `results` strings. A failing `claim.sh` shows `exit code N`. The first real run cannot be debugged without printing a value, which the owner rule forbids.
- The ref is forced to `main`, and `main` must pass the gate (reviewed code), so each script fix is a PR, a review and a merge.
- In 0.7.0 a marked vault step ends `vault unavailable`, so a real test is impossible until the whole 0.8.0 chain (T020 to T024, T034) is done.
- A manual run writes no claim and shares no concurrency group with the tick, so a manual run and the scheduled run can log in to Honeygain at the same time.

Fix: test the script first with the vault out of the loop (an unmarked `check` step with fake credentials in a scratch project); give `claim.sh` one `results` string per outcome (login rejected, captcha, not ready, claimed) so a dark run still says why; use the delete-claim route of M1 for the real test.

### M9. Routing and alert gaps

- D6 routes an error by "latest own status of the push context is `pending`". A row whose `pending` post failed, or a scheduled row for a sha whose push context already shows `success`, is classified by guesswork. Fix: the scheduled path posts to its own context directly (it knows it is scheduled from `--prev == --sha`); the fallback script keeps the push default.
- A scheduled row is marked by `prev_sha == sha` only. Add to T005 the case of a push retry where 012 sets `prev` to the last success and that equals the current sha, to the "no push row has equal shas" test.
- FR-085 alert rules live in `rust-ci-runner/alerts/factory-ci.yaml`, but no task loads the file into Grafana, so it alerts nothing. Add an owner action or drop FR-085 (the spec's own scope table calls the file deferred).

## Minor

- First match by UUID is silent when two items match (a count in Loki only). Owner choice; the canary item in the real collection (C6) must use a domain no real item has.
- Alpine `nodejs` is unpinned; if the image copy stays, pin the apk version.
- spec.md is about 174 KB with deferred text mixed in, and FR numbers skip (FR-048, FR-060, FR-062, FR-077). Move deferred material to `deferred/` only.
- Bitwarden API-key login from a GitHub-hosted IP may be throttled or challenged; the plan retries once and `login` is a closed reason. C6 must record the result before the first real run.

## What I checked and found sound

- Token handling: (superseded 2026-11-30: no schedule token any more) the vault keys travel the frozen script's names path and `secrets_ok`; the script unsets the `bws` token before `exec`; the runner removes the vault variables before any thread.
- `--prev` reaches the prepare call and the final `exec` through the shared `args` array in `factory-ci-job.sh`.
- `load_pipeline(dir, step)` and `Pipeline::only` already exist, so `for_schedule()` reuses the dependency walk.
- Lint: `continue-on-error` on a `run` job step is allowed (the lint bans it on `plan`, `verdict` and named steps); `sha256sum -c` and `unzip -Z1` are satisfied once by the existing `install bws`.
- The 3600 s stale rule fits the 45-minute job limit; pulling images before the claim keeps a registry outage from consuming the slot.
