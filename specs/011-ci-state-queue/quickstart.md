# Quickstart: validating scheduled runs, the vault login and the manual step run

Nobody prints a value in any step below; checks read status codes, counts and names only. No agent runs `bws` or `bw` or reads a secret. Contracts: [factory-ci-toml](contracts/factory-ci-toml.md), [ledger](contracts/ledger.md), [config-files](contracts/config-files.md), [loki-lines](contracts/loki-lines.md). One release, 0.7.0, carries everything.

## 1. Before the tag (CI proves it)

- `factory-ci-selftest` is green, including the frozen `test-factory-monorepo-ci.sh` and the workflow lint on the two edited workflows (run them before the pull request, not after); the `rust-ci-runner` pipeline passes with the new test groups; `make lint` passes; the image builds with `RUN bw --version` (record image size and pull time).
- `git diff --stat origin/main -- .github` lists exactly `factory-ci-tick.yml` and `factory-monorepo-ci.yml`, and nothing under `.github/scripts/`.
- After the merge, dispatch `factory-monorepo-ci` for project `rust-ci-runner` (the process groups run only there). Green before the tag, never "green before merge". After the tag the release run finished and `docker pull` of the digest works.
- Open item for qa: confirm whether `image_tests::the_real_hello_static_passes` (it reads `../docker/hello-static`) passes in the last `rust-ci-runner` pipeline run. No new test may read a file outside `rust-ci-runner/` until that is confirmed.

## 2. Pin-first release (owner, or an agent the owner approves in writing)

1. Record the 0.6.0 digest before tagging: `docker buildx imagetools inspect ghcr.io/sudtanj/rust-ci-runner:0.6.0 --format '{{.Manifest.Digest}}'`. Put it in the pull request. Tell feature 012's owner.
2. Pin it: `gh variable set RUNNER_IMAGE_DIGEST --body sha256:<0.6.0 digest>`, so the tag cannot reach the tick or the manual workflow.
3. Tag `rust-ci-runner-v0.7.0` on the green `main` commit; read the new digest from the release summary line "Optional rollback pin".
4. Pin the new digest and watch two ticks: `fail_tick=0`, the same statuses (`factory-ci`, `factory-ci/<project>`), no scheduled row, no new public line.
5. Clear the variable (`gh variable delete RUNNER_IMAGE_DIGEST`) so the tick and the manual workflow follow `latest` again.
6. Single rollback: `gh variable set RUNNER_IMAGE_DIGEST --body sha256:<recorded 0.6.0 digest>`. Never an empty value, never `latest`.

## 3. Owner actions

As the list in plan.md: gate check (C8 first), `CODEOWNERS`, entry `id` and `secret_branches` (and `accept_unprotected_main` if C8 says so), the scoped token, the release and tag trigger check, the Environment limits, Loki retention, the dispatcher name, importing `rust-ci-runner/alerts/factory-ci.yaml` into Grafana, the vault item URI and view-only role.

Ruleset bypass list: empty (the runner cannot read it, so it cannot check it). The `main` ruleset also sets `dismiss_stale_reviews_on_push` and `require_last_push_approval` on its pull-request rule; the gate refuses a ruleset without them.

## 4. Canaries on the real repo (owner or approved agent; scratch project name, never a real project; no value printed)

| ID | Check | Expect |
|---|---|---|
| C8 (first) | merge gate: `gh api repos/sudtanj/factory-monorepo/rules/branches/main` with the plan token's scope, and `gh api repos/sudtanj/factory-monorepo/rulesets` | record whether this plan offers rulesets and whether the token can read the rules endpoint. If neither works, set `accept_unprotected_main = true` knowingly (R32); no gate code is relied on before this answer |
| C1 | token scope: `POST releases` with `FACTORY_CI_TOKEN` on the watched repo, then on another repo | 201 on the watched repo; 403 or 404 on the other. Delete the claim after with `gh release delete <tag> --cleanup-tag --yes` |
| C2 | atomic claim: two parallel `POST releases` for one tag, 20 trials | exactly one 201 and one 422 `already_exists` each time |
| C3 | lookup of a tag with `/`: `GET releases/tags/factory-ci-schedule/<project>/<stamp>-0` right after the create, 50 trials; then the `%2F` form | found every time; record which form works. If neither, switch the client to `matching-refs` plus `GET releases/{id}` |
| C4 | `PATCH` the body, `GET` it back; `GET matching-refs`, delete release then tag | body changed; the list shows the name; deletes return 204 |
| C5 | server time and expiry: `gh api -i` on a 404 lookup and on a claim create | `Date` present; `github-authentication-token-expiration` present |
| C6 | `bw` in the image, both paths: (a) on the tick, a scheduled scratch row whose marked step has `vault` for a canary item whose domain no real item has; (b) a manual `ci --step` of the same | `bw-list` runs in the container in both paths (Node bundle works on Alpine, amd64 and arm64 if used); the step holds only the declared variables, no `BW_*` name, no data directory; no value in any log; record whether the API-key login from a hosted IP is throttled or challenged |
| C7 | marked-step selection: a push to the scratch project, then a scheduled row, then a manual `--step` on a project with no `[schedule]` | push skips the marked step; the schedule runs only it; the manual run works and no scheduled row exists |
| C9 | results: a scratch marked step prints a declared line, then a near-miss | only the declared line reaches Loki and the status |
| C10 | manual refusals: `--step` with `ref` other than `main`, an unmarked name, an unknown name | `step not allowed` each time, no container |

If C3 fails both forms, the plan changes (R28), not the code under test.

## 5. First real runs

Loki: `{service_name="factory-ci", repo="sudtanj/factory-monorepo"}`, step `ci`.

1. Scratch project with `every = "15m"`: one `claim created` per slot, never twice, `claim passed`, a status only on the first run and on a flip.
2. Kill a run job mid-run: expect `claim stale break` after 3600 s and one retry.
3. Remove `FACTORY_CI_TOKEN` for one tick: the job exits 1 in `api()` before any claim with `FACTORY_CI_TOKEN is not set` on stderr, and posts no status.
4. After 5 claims: 4 claim tags remain.
5. Lucky Pot, in this order so no script bug is debugged blind: (a) test `claim.sh` with the vault out of the loop (an unmarked step with fake credentials in a scratch project); (b) give `claim.sh` one `results` string per outcome (login rejected, captcha, not ready, claimed) so a dark run still says why; (c) a supervised manual run (section 6); (d) `every = "1d"`, `offset = "15m"`; expect the run between 00:15 and 00:30 UTC for 7 days (SC-010, shown by 7 `claim created slot` lines). A real test through the production path is also possible: delete the slot's claim (section 8) and the next tick runs it.

## 6. Supervised manual run (owner or approved agent; no value printed)

Actions, workflow `factory-monorepo-ci`, Run workflow from `main` (write access to the infrastructure repo is required; that is the boundary). Do not start it in the slot window of the schedule (a manual run takes no claim and could log in at the same time as the scheduled run).

1. Scratch project, marked step without `vault`: inputs `entry`, `ref = main`, `project`, `step = <marked name>`. Expect: only that step and its needs run, a `manual run` Loki line, no claim release and no `factory-ci-schedule` status.
2. Refusals: the same with `ref` set to another branch, an unmarked step name, an unknown name, and an empty `step` (an empty step is a plain run that skips marked steps). Expect `step not allowed` for the first three and no container.
3. Lucky Pot with its vault, before `[schedule]` is added: `step = claim`. Expect the vault read, the step runs once, no value in the Actions log or Loki, no claim, no status, and only declared `results` lines in Loki.

## 7. Alert check (shell, no Rust test)

From the repo root, for each string in the alert rules:

```
for s in "claim created slot" "claim failed" "claim finish failed" "schedule pre-claim error" "vault unavailable" "vault domain matched" "claim stale break" "claim sweep failed" "schedule ledger unreadable" "schedule silent exit" "schedule token expires in" "main unprotected accepted"; do
  grep -qF "$s" rust-ci-runner/alerts/factory-ci.yaml && grep -qF "$s" specs/011-ci-state-queue/contracts/loki-lines.md || echo "MISSING: $s"
done
```

Expect no output. Then import the file into Grafana (owner) and lower one threshold to confirm a rule fires.

## 8. Rollback and runbooks

- Fastest stop, no deploy: remove `secret_branches` from the watch entry in the Bitwarden value; the gate then ignores the schedule from the next tick (`schedule ignored <n>`).
- Full rollback, in this order: (1) revert the project toml keys (`[schedule]`, `schedule = true`, `results`, `vault`), because 0.6.0 refuses them and would fail the whole project, push rows included; (2) remove `accept_unprotected_main` from the watch entry, because 0.6.0 refuses the key; (3) pin the recorded 0.6.0 digest and confirm one tick passes; (4) revert the workflow edits and the Rust commits. Claims stay as prereleases and tags; delete by hand with `gh release delete <tag> --cleanup-tag --yes`.
- A failed slot is final for its period. To run it again: `gh release delete factory-ci-schedule/<project>/<slot>-0 --cleanup-tag --yes` in the watched repo; repeat until the tag is gone (a release can be created on an existing tag, so a half-failed delete must be finished); the next tick plans the slot again. The same command frees a stale `r` before the hour passes.
- Token rotation (the 90-day `FACTORY_CI_TOKEN`, reminder 14 days before; the runner also logs `schedule token expires in <n> days`): `FACTORY_CI_TOKEN` is a GitHub Actions secret, not a Bitwarden value. Create the new token, update the secret in the Environments that hold it; the next row picks it up, no deploy.
- A scheduled `error` lands on the tip of `main`: test-gate checks read named contexts (`factory-ci`, `factory-ci/<project>`), never the combined state.
- Cap budget (10 minutes, measured on the first scheduled run, accepted only under 7 minutes): image pull happens before the claim and outside the cap; inside it count step start, `install`, the login and the step itself. Record each in the README table. When the cap fires the claim is `f`.
