# Quickstart: Secrets exporter (owner steps and first run)

Names below are fake. Never paste a real name or value into a spec, issue or commit.

## Owner steps, once

1. Bitwarden: create a machine account with write access to the target project only (the free plan allows 3; this is the third). Create its access token. Give it no other project.
2. GitHub, repo `sudtanj/infrastructure`: create the Environment `factory-ci-export`. Deployment branches: `main` only. No required reviewer is needed.
3. In that Environment add these secrets:
   - `BWS_ACCESS_TOKEN`: the same read token the `factory-ci` Environment holds.
   - `BWS_ACCESS_TOKEN_EXPORT`: the write token from step 1.
   - one secret per value to export, named as in the private repo's list (for example `NAME_ONE`).
4. Add the variables `FACTORY_CI_BWS_PROJECT` (the read project, as in `factory-ci`), `FACTORY_CI_BWS_PROJECT_EXPORT` (the target project id) and, outside the US, `FACTORY_CI_BWS_SERVER_URL`. Repo-level variables work too.
5. Check that the repo and the organization hold no secret you do not want exported: the Actions-secrets JSON includes those too. Keep the Environment small; the step fails to start above about 128 KiB.
6. Confirm the Bitwarden value limit (the SDK says 25,000 characters).
7. Make sure the private repo is in the watch list (`FACTORY_CI_REPOS`) with an `id`. Note its entry number.
8. After release 0.6.0 is `latest` (Rollout in plan.md), add to the private repo's `.factory-ci.toml`:

   ```toml
   [export]
   secrets = ["NAME_ONE", "NAME_TWO"]
   ```

## First run

1. Actions, `factory-ci-export`, Run workflow on `main`: `source` is the entry number, `folder` is `.`, `dry_run` on.
2. Expect `[export] entry N`, then `[export] dry run: would create 2, would update 0, unchanged 0, failed 0`, and a green run.
3. Check the `bws` argument shapes with one fake name: list it, set a fake value, run with `dry_run` off. Expect `created 1, updated 0, unchanged 0, failed 0`. Open the Bitwarden web app, confirm key and value, then delete the key there.
4. Real names: run with `dry_run` off. Expect `created N, ...`. Run again: `created 0, updated 0, unchanged N, failed 0`.
5. Rotate: change one Environment secret and run again: `updated 1`.

## Failures you can read

| Line | Meaning |
| --- | --- |
| `[runner] bad arguments` | `source` or `folder` is malformed |
| `[runner] repository not in the watch list` | not on the list, another owner, or no `id` |
| `[runner] no export table`, `export list is empty`, `export list refused` | file problem; nothing was written |
| `[export] name P: no value` | position P has no Environment secret |
| `[export] name P: write failed` | Bitwarden refused or timed out; the other names went on |
| `[runner] secret store rejected the access token` | a token is wrong or out of scope |

## Stop

`gh workflow disable factory-ci-export`, then revoke `BWS_ACCESS_TOKEN_EXPORT` in Bitwarden. The feature never deletes; remove a wrong secret in the Bitwarden web app.
