# rust-ci-runner

A small CI runner in Rust. A repository describes its pipeline in `.factory-ci.toml`: steps, each in its own
container image, forming a dependency graph. Central mode runs on GitHub Actions in one repo ("B") that watches your
other repos and posts a `factory-ci` commit status on each. The same binary runs a pipeline on your machine.

- Toolchain pinned in `rust-toolchain.toml`. One static binary for Linux, x86_64 and aarch64.
- Local use needs Docker or Podman and nothing else.
- Commands: `make setup | dev | test | lint | build`. `make build TARGET=aarch64-unknown-linux-musl` makes the arm64
  binary; it needs `musl-tools` and a C compiler for that target (the release workflow uses `gcc-aarch64-linux-gnu`).

## How a tick works

An outside scheduler dispatches `.github/workflows/factory-ci-tick.yml` in B every 5 minutes. B is public, so its
Actions minutes are free. A private B is unsupported: an idle tick would bill about 17,000 minutes a month (A25).
An unset `B_PRIVATE` means B is public, so a private watched repo fails closed: the plan refuses it.

1. `plan` reads the watch list from the Bitwarden key `FACTORY_CI_REPOS`, lists each repo's branch tips and posts nothing for commits that
   already have a status. It writes the work as a matrix with an encrypted blob per item.
2. `run` (repos without `allow_docker`) and `run-docker` (repos with it) start one job per item. Each job clones the
   commit, runs the pipeline and posts the final status. Job names are `item N`.
3. `verdict` fails the tick if the plan had a problem, then pings the heartbeat URL, even on idle ticks.

A project folder whose files did not change since the last status gets `success` "unchanged since <sha>" without a
run. An item that ends in `error` (a runner fault such as an image pull failure) gets one retry after 30 minutes,
marked " (retry)". A second `error` stays until a new commit. A failing step is `failure` and is never retried.

The ping is the dead-man signal. Point a ping service at the heartbeat URL with a period of 5 minutes and an alert
when it goes quiet. A tick that has work also writes one line to Loki, so that line marks ticks with work only; an
idle tick leaves no trace there.

An idle tick makes no Bitwarden call. A tick plans at most 20 items. The API budget (150 calls for an idle tick)
holds for about 13 repos with 5 branches each; more repos still work with more calls.

## Set up B

1. Make a separate public copy of this repo. Do not use the monorepo.
2. Enable Actions, set run retention to 7 to 14 days, and protect `main` (pull request required, no force push).
3. Create the Environments `factory-ci-plan`, `factory-ci` and `factory-ci-docker`, limited to the `main` branch.
   Each job reads its bootstrap secrets from its own Environment, so a workflow run from another branch gets none.
4. Tokens, all fine-grained, 90-day expiry:
   - `FACTORY_CI_TOKEN`: Contents read and write (write only for the claim ledger of `[schedule]`), Commit statuses read and write, Metadata read, everything else off, scoped to the one watched repo, expiry 90 days at most. Keep a `main` ruleset with no bypass actors and a tag ruleset protecting `refs/tags/*` except `factory-ci-schedule/**`; on GitHub Free a private repo may not offer rulesets, so `accept_unprotected_main` applies and the risk is accepted. Every row holds this token, so a leak reaches a write token. `FACTORY_CI_TOKEN_DOCKER`: the
     same, for `allow_docker` repos only.
   - A scheduler token for B only, with Actions write.
5. Environment secrets, bootstrap only: the two repo tokens, `BWS_ACCESS_TOKEN`, `BWS_ACCESS_TOKEN_DOCKER` and
   `FACTORY_CI_BLOB_KEY` (`openssl rand -base64 33`, at least 32 characters), and optionally `FACTORY_CI_HEARTBEAT_URL`.
   `FACTORY_CI_BLOB_KEY_DOCKER` is optional: needed only when `allow_docker` rows exist, at least 32 characters when
   set, and a different value from the plain key.
   `factory-ci-plan` holds all of these.
   `factory-ci` holds `FACTORY_CI_TOKEN`, `BWS_ACCESS_TOKEN` and `FACTORY_CI_BLOB_KEY`; `factory-ci-docker` holds the
   docker equivalents with `FACTORY_CI_BLOB_KEY_DOCKER` (never the plain key). Pipeline secrets never go into GitHub.
6. Release the runner (next section), then set the repository variables
   `FACTORY_CI_CLONE_IMAGE` and `FACTORY_CI_DIND_IMAGE`. `RUNNER_IMAGE_DIGEST` stays empty unless you pin a rollback.
7. Set up Bitwarden and the log store (below), then list repos in the Bitwarden key `FACTORY_CI_REPOS`.
8. Dispatch one tick by hand and check the result.

The full setup and its checks are in `specs/002-ci-runner/quickstart.md`. Rotate every token before day 80: replace the secret,
dispatch one tick, delete the old token.

## Release the runner

Push a tag `rust-ci-runner-vX.Y.Z` on a commit on `main`. The tag must match `version` in `Cargo.toml`. The
`rust-ci-runner-release` workflow builds static x86_64 and aarch64 binaries, each on a native runner (no cross compiler),
then builds and pushes the multi-arch image (runner, docker CLI, `git`, `bws`) with provenance under `:X.Y.Z`. A smoke step
runs the pushed digest with the flags of the manual workflow: it checks `git`, `docker` and `bws`, runs the arm64 image,
runs `ci` against a repo outside the watch list (it must print `[runner] repository or ref not in the watch list` and exit 1)
and copies the binary out. Only then does the workflow move `:latest`, create the GitHub release (a rerun skips an
existing one) and print one line in the run summary: the digest, `sha256:<64 hex>`. Set the repository variable
`RUNNER_IMAGE_DIGEST` to it only to pin a rollback. The tick and the manual workflow follow `:latest`, which moves only after the smoke step passes and never to a lower version than the one it holds.

Bootstrap order for a release that changes the image: land the runner and image changes, check that the `rust-ci-runner`
pipeline passes, push the tag, then verify the digest with `docker pull` and `docker run --entrypoint docker <image>@<digest>
--version`. Never delete a published package version. To roll back, set `RUNNER_IMAGE_DIGEST` to the previous digest;
clear it to follow `:latest` again.

Run the manual workflow `factory-ci-mirror-images` once for the clone and docker-in-docker images, and make the
GHCR packages public. The `plan` job of a tick pulls `:latest` and resolves it to its digest (or uses the pinned digest when `RUNNER_IMAGE_DIGEST` is set); the item jobs pull that digest, so one tick uses one runner build. A
malformed digest fails the tick before it touches any repo.

## The watch list

The Bitwarden key `FACTORY_CI_REPOS` holds the watch list; the repo holds no copy. One `[[watch]]` table per repo; unknown keys are errors.

```toml
[[watch]]
repo = "you/invoices"              # owner/name
id = 123456789                     # numeric repo id; needed for owner/name keys in Bitwarden
branches = ["main", "release/*"]   # default: every branch
secret_branches = ["main"]         # default: the repo's default branch
secrets = ["NPM_TOKEN"]            # shared keys, default none
allow_docker = false               # default false
```

Check a list with `rust-ci-runner plan --repos FILE --check` (`-` reads standard input). It reports every problem and
needs no token or network. Removing an entry stops all contact with that repo; its old statuses stay. The manual
workflow `factory-monorepo-ci` takes `entry`, the 1-based position of the repo in the key.

## Secrets

Bitwarden Secrets Manager is the only secret store. There is no GitHub-secret fallback. With `BWS_ACCESS_TOKEN`
unset, a pipeline that lists a secret ends in `error` ("no secret store configured"); a pipeline with none still runs.

A step gets only the names it lists in `secrets`. A job looks them up in the default project, or in the docker
project for `allow_docker` repos:

- `owner/name/NAME`: a repo's own secret. The entry must record `id`. If Bitwarden refuses `/` in key names, change
  the default of `FCI_KEY_SEP` in `.github/scripts/factory-ci-secrets.sh` to `:` and name the keys `owner/name:NAME`.
  The separator is `/` or `:`, never `__`.
- `NAME`: a shared key. A repo can read it only when its entry lists the name in `secrets`.
- `FACTORY_CI_LOG_URL`, `FACTORY_CI_LOG_USER`, `FACTORY_CI_LOG_TOKEN`: the log store (below). The docker project
  needs a copy of the three.

The free plan allows 3 projects and 3 machine accounts. This setup uses 2 of each: a default project and a docker
project, each with its own account. Give each account "Can read" on its project only. A key under another repo's
prefix is never read, but the account can read the whole project, so anyone who can push a pipeline to a listed repo
can read that repo's keys and the shared names its entry lists.

Set `FACTORY_CI_BWS_PROJECT` and `FACTORY_CI_BWS_PROJECT_DOCKER` to the project IDs (plus
`FACTORY_CI_BWS_SERVER_URL` outside the US). Secrets reach only branches that match `secret_branches`. On another
branch a step that lists a secret ends in `error` ("secrets not allowed on this branch"); steps with none run.

A value with a line shorter than 4 characters is refused: masking so short a line would hide ordinary text. Change the
secret.

Rollback: remove `BWS_ACCESS_TOKEN` (and the docker token) from the Environments. Pipelines that list no secret keep
running; the others end in `error` until you restore it. Log shipping stops too, because its credentials live in the
store, and a private repo on a public B is refused.

## Log shipping

B is public, so step output must not appear in its Actions log. Set `FACTORY_CI_LOG_URL`, `FACTORY_CI_LOG_USER` and
`FACTORY_CI_LOG_TOKEN` (Grafana Cloud Loki: the base URL, the instance user ID and a `logs:write` token) in
Bitwarden. Jobs ship every output line to Loki, labelled `service_name="factory-ci"` plus repo, project, step and stream, with secrets replaced.
The Actions log shows only `item N`.

Set the variable `FACTORY_CI_LOG_LINK` to an Explore URL containing `{run_id}`; it becomes the status link. Without it
the link is the Actions run. If Loki rejects the credentials or stays down, the result is unchanged and the status
ends " (logs not delivered)".

A private watched repo needs log shipping and fails closed: without it the plan refuses the repo. `job --private` and
`--quiet-logs` also refuse to start without a log store.

## Commands

```sh
rust-ci-runner run [--dir PATH] [--quiet-logs] [STEP]
rust-ci-runner plan --repos FILE --check
rust-ci-runner plan --repos FILE --rows-out CAND
rust-ci-runner plan --rows-in CAND --rows-out ROWS --summary FILE [--cap N]
rust-ci-runner job --repo OWNER/NAME --sha SHA --project PATH --branch NAME --run-id ID [--prev SHA] [--allow-docker] [--quiet-logs] [--private] [--retry]
rust-ci-runner ci --repos FILE --repo OWNER/NAME --ref REF [--project PATH] --work DIR [--allow-docker]
rust-ci-runner export-secrets --entry N [--folder PATH] [--dry-run] --work DIR
rust-ci-runner status --repo OWNER/NAME --sha SHA --project PATH --run-id ID --state error|failure|success --description TEXT [--retry]
```

The tick calls `plan`, `job` and `status`. The manual workflow calls `ci`, and `factory-ci-export` calls `export-secrets`. You use `run` and `plan --check`.

## The `ci` command

`ci` is the whole manual CI job in one process. `factory-monorepo-ci.yml` starts it in a container and does nothing else. In order, it:

1. checks the flags (no repeated flag, no value that starts with `--`, `--work` equal to its canonical path) and the repo and branch against the watch list; an entry needs a numeric `id`;
2. reads `BWS_ACCESS_TOKEN` once, removes it from its environment and runs `bws secret list` for `FACTORY_CI_TOKEN`, `FACTORY_CI_LOG_URL`, `FACTORY_CI_LOG_USER` and `FACTORY_CI_LOG_TOKEN`; each key must match exactly one secret;
3. probes Loki with one line, retried once;
4. runs `docker version`, then compares the repo's id from the GitHub API with the watch entry;
5. fetches `refs/heads/<ref>` into a new directory under `--work` with `git`, refuses a docker step or a declared secret, and runs the pipeline;
6. removes that directory and exits 0 only if the pipeline passed and Loki took every line.

**Minimal output rule.** Every line passes one function in `log.rs`. Stdout carries only `[<step>] started`, `success in <N>s`, `failed in <N>s`, `skipped`, `[runner] pipeline passed|failed`, `[runner] log store answered HTTP <code>` and `[runner] log lines were dropped`. Stderr carries one line from a fixed list (`bad arguments`, `clone failed`, `pipeline file refused` and so on). A step named `runner` or `ci` is refused. Step output, failure reasons and error details go to Loki only, as step `ci` for the runner's own text. Every child process starts with a cleared environment and explicit stdio.

The engine is `docker` and `bws` is `/usr/local/bin/bws`; nothing in the environment changes either.

## The `export-secrets` command

`export-secrets` copies GitHub Actions secrets into the Bitwarden project the pipelines read. `factory-ci-export.yml` runs it by hand. You paste each value once as a GitHub secret named `EXPORT_01` to `EXPORT_50` in the Environment `factory-ci-export`, map a slot to a Bitwarden name in the private repo, and dispatch the workflow.

In the private repo's `.factory-ci.toml`, add a table. The file needs no steps.

```toml
[export]
EXPORT_01 = "NAME_ONE"
EXPORT_02 = "NAME_TWO"
```

| Rule | Detail |
| --- | --- |
| Keys | `EXPORT_01` to `EXPORT_50` only; any other key refuses the whole list |
| Names | Pass the step secret rule, upper case, 128 characters at most, no name twice |
| Watch entry | Every mapped name must be in the entry's `secrets`. Add the name there first, in Bitwarden |
| Count | 50 slots parse, but an entry lists at most 20 secrets, so a real run exports 20 names at most |

Workflow inputs: `source` is the watch list entry number (1 to 100), `folder` is the folder with the file (default `.`), `dry_run` shows the counts and writes nothing. The runner fetches the repo's default branch with the read token.

What each slot becomes:

- Empty or unset: skipped.
- A line under 8 characters, a tab or other control character, surrounding whitespace on a single line, a trailing newline, a NUL, or a value over 25,000 characters or 32,768 bytes: that slot fails and the others go on.
- Otherwise the runner creates the name, or edits it when the stored value differs. Two stored keys with one name fail the slot. Nothing is ever deleted. Every run overwrites a changed value. Back up the project first, because an edit has no undo.

The target is `FACTORY_CI_BWS_PROJECT`, or `FACTORY_CI_BWS_PROJECT_DOCKER` when the entry has `allow_docker`. The write token `BWS_ACCESS_TOKEN_EXPORT` needs "Can read, write" on that project. The read token fetches the watch list and the clone token. Each `bws` call gets one token and a 30 second cap. A failed write is not retried; run the export again to finish.

The 1 MiB cap on standard input covers all 50 slots, mapped or not, so a few large unmapped secrets can fail the run with `export secrets unreadable`.

`bws` takes the value as an argument, so it shows in the process list of the throwaway GitHub VM for the length of the call. The output is slot numbers and counts only (`[export] slot 03: too short`, `[export] created 2, updated 0, unchanged 1, skipped 0, failed 0`). If a watched repo ever gets outside writers, add a per-entry slot allowance.

Do not add `[export]` to a repo's file before 0.6.0 is `latest`: older runners refuse the unknown key. Only one export runs at a time and one more waits. To roll back, run `gh workflow disable factory-ci-export`, revoke the export token, restore overwritten values from your backup, and only then clear or re-pin `RUNNER_IMAGE_DIGEST`.

## The image

`Dockerfile` builds `ghcr.io/<owner>/rust-ci-runner` for linux/amd64 and linux/arm64 on Alpine 3.23 (pinned by index digest). It holds the runner at `/rust-ci-runner`, the docker CLI, `git`, CA certificates and `bws` 2.1.0 at `/usr/local/bin/bws`. Each `bws` zip is pinned by SHA-256 with `ADD --checksum`. The image runs as `65532:65532`; the manual workflow overrides that with the VM user so the container can use the docker socket group. `Cargo.lock` is committed and every build uses `--locked`.

## Pipeline file `.factory-ci.toml`

At the repository root. Unknown keys are errors. The whole file is checked before anything
starts, and every problem is reported: a cycle, a duplicate name, a dependency on an unknown
step, a missing image or commands, a bad name. At most 100 steps, 256 KB.

```toml
[steps.lint]
image = "rust:1.90"
commands = ["rustup component add clippy rustfmt", "cargo fmt --check", "cargo clippy -- -D warnings"]

[steps.test]
image = "rust:1.90"
commands = ["cargo test"]
timeout = 600                 # seconds; default: the run timeout
env = { RUST_BACKTRACE = "1" }

[steps.image]
image = "docker:27.5.1-cli"
docker = true                 # needs allow_docker = true in the watch entry
depends_on = ["lint", "test"]
secrets = ["REGISTRY_TOKEN"]  # names, looked up in Bitwarden
commands = [
  "docker build -t app .",
  "echo \"$REGISTRY_TOKEN\" | docker login -u ci --password-stdin registry.example.com",
  "docker push registry.example.com/app",
]
```

| Key | Meaning |
|---|---|
| `image` | Container image of the step. |
| `commands` | Run in order with `sh -c` in one shell with `set -e`: the first failing command ends the step. |
| `depends_on` | Steps that must succeed first. Others run in parallel, up to four at a time. A step whose dependency failed or was skipped is skipped. |
| `env` | Plain variables. Never put a secret here: the value is an argument of the engine command and shows in `ps` and in the committed file. Use `secrets`. |
| `secrets` | Names of secrets the step needs. Only these reach the container. A name with no value ends the item in `error` before any container starts. |
| `timeout` | Seconds, 1 to 86400. |
| `docker` | `true` gives the step a Docker daemon. See below. |

All steps of a run share one checkout, mounted at `/workspace`, which is the working directory.
A file one step writes is there for the steps that depend on it. Every output line is
prefixed with the step name. Each step also gets `CI=true`, `FACTORY_CI=true`,
`FACTORY_CI_RUN_ID`, `FACTORY_CI_SHA`, `FACTORY_CI_PREV_SHA` (when known), `FACTORY_CI_BRANCH`
and `FACTORY_CI_EVENT` (`push`, or `local` for `run`), so a pipeline
can pick what to run, for example only the projects that changed.

### Docker steps

A step with `docker = true` can run `docker build` and `docker run`. The runner starts a
`docker:dind` container for the run, on a private network named after the run, and the step
joins that network with `DOCKER_HOST=tcp://<sidecar>:2375`. The step image needs the docker
CLI (for example `docker:cli`). Two runs never share a daemon, so they cannot see each
other's images or containers. The daemon, its network and its volume are removed when the run
ends, and found by label and removed after a restart. The host's Docker socket is never mounted
anywhere, and steps without `docker = true` get no `DOCKER_HOST`.

The daemon lives in another container, so `docker run -v /workspace:/x` does not see the
checkout; use `docker build` (the context is sent to the daemon) or `docker cp`.

**Security.** The sidecar is privileged, and a privileged container can escape to the host.
Treat a `docker = true` step as root on the host. Turn on `allow_docker` only for repositories
whose pipelines you trust.  Steps without
`docker = true` run on a separate per-run network, with `--pids-limit 512` and
`no-new-privileges`, and cannot reach the daemon.

## Docker image projects

A folder `docker/<name>/` with a `Dockerfile`, a `README.md` and a `.factory-ci.toml` is an image project (`<name>` is 2 to 64 characters, lower-case kebab case). Only the central `job` runs it, and only on `main`; the manual `ci` command refuses it. The contract is `specs/012-docker-images/contracts/image-project.md` and `docker/README.md` says how to add one.

On `main` the `job` does this, in order:

1. `image::check` reads the folder. A failure ends the item in `failure` with `check failed: <ids>` before any container starts. `step-template` requires the one `build` step of the contract, with the pinned `docker:27.5.1-cli` image, no `env` and exactly its five commands.
2. The `build` step runs on the docker sidecar and saves `image-amd64.tar` and `image-arm64.tar`. A failing step or a timeout ends the item in `error`, which gets one retry.
3. The runner removes the sidecar, then runs `image::check` again, because until then the sidecar could change the folder. It moves the two archives into a fresh read-only directory and checks that each config is the right `linux` platform, runs as a numeric non-root user and has no shell entrypoint.
4. It reads the tip of `main`, logs in to Docker Hub, creates the public repository `sudtanj/<name>` when it is missing, and stops when the repository is private.
5. A first `crane:debug` container, started with the token on standard input, pushes both archives by digest and the manifest list `sha-<12 hex>`. The runner checks that the list has exactly `linux/amd64` and `linux/arm64`. After a second tip read, a second container tags `latest`, only when the commit is still the tip of `main`; an older commit ends with `published sha-<12> not latest`.

The pipeline never lists a secret. The token reaches only the Hub login request and the two publish containers, on standard input. It comes from the Bitwarden keys `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN`, which the watch entry lists in `secrets` together with `allow_docker = true` and no `secret_branches`. The login name must equal the namespace `sudtanj`.

The sidecar is privileged. Whoever controls a `main` build step can reach the host through it and is effectively a token holder. `main` is owner-merged, and the check is review help, not a barrier. Rootless BuildKit is the future fix and is out of scope. After a publish, pull the image without a login and confirm both tags list the two platforms (the post-publish check in the root `README.md`).

## Scheduled runs and the vault (0.7.0)

A project can run on a clock and log in to a vault. Nothing changes for a project that does not ask.

**`[schedule]`.** `every = "1d"` (15m to 31d, units m, h, d) and an optional `offset = "15m"`. A slot starts at `offset` plus a multiple of `every`, UTC, by the server clock. The table needs at least one step with `schedule = true`. A marked step never runs on a push, under plain `ci` or under `local`; it runs on a scheduled row and on `ci --step NAME`. It may `depends_on` an unmarked step, which then runs with it. A marked step in a file with no `[schedule]` is allowed: the tick never schedules it, `ci --step` can run it.

**Who is scheduled.** Only `main` of a private repo whose watch entry has an `id`, `allow_docker` off and `secret_branches = ["main"]`. An entry with a schedule file and no `id` gets one problem line, `entry N: scheduling needs an id`. A push row for the same commit wins; the scheduled row waits for the next tick. A `pending` status, or an `error` on the schedule context newer than `min(every, 1 hour)`, also holds it back.

**The claim.** One run per slot, kept in the watched repo as a prerelease with the tag `factory-ci-schedule/<project>/<slot>-<n>` (`.` is written `-`). The body is `r`, `p` or `f`, the server time and the run id. The job creates it after the checks and the vault read; a second create answers 422 and ends silently. A claim stuck in `r` for an hour is stale and the slot gets one more try (`-1`), then one `error` and no third run. The 4 newest claims of a project stay; the job deletes older ones. They show on the Releases page of the watched repo. To rerun a slot by hand: `gh release delete factory-ci-schedule/<project>/<slot>-0 --cleanup-tag --yes`.

**Keys.** The vault keys join the four runner keys, resolved as `<repo>/<NAME>` and taken once by the job. The claim ledger uses `FACTORY_CI_TOKEN` (Contents read and write; there is no separate schedule token, and a `FACTORY_CI_SCHEDULE_TOKEN` variable is ignored). Never `FACTORY_CI_TOKEN_DOCKER`: scheduling needs `allow_docker` off. Besides the ledger it goes only in the clone header scoped to `https://github.com/` and the `Authorization` header of `api.github.com` calls. Rotate the token before its 90 days end; the job logs `schedule token expires in <n> days` at 14 or fewer. The five vault keys are `FACTORY_CI_VAULT_CLIENTID`, `_CLIENTSECRET`, `_PASSWORD`, `_ORGID` and `_COLLECTIONID`. None may appear in a `secrets` list or a vault `env`.

**Vault.** A marked step lists `vault = [{ domain = "example.com", field = "username", env = "SITE_USER" }]`. `field` is `username`, `password` or a custom field name; at most 20 entries per step and 50 per file. The runner reads the collection through `bw-list` (in the runner image; the CLI tarball is pinned by checksum and its dependencies by `rust-ci-runner/bw/package-lock.json`) and, per domain, takes the login item whose https URI is the domain or a subdomain, lowest item id first. Keep one item per domain: when several match, the job writes `vault domain matched <n> items` and an alert fires. The step gets only the names it declares. A failure ends the row with `vault unavailable` and a closed reason; the slot stays due and the plan backs off for `min(every, 1 hour)`.

**Output.** A step with secrets or vault names ships nothing. A scheduled run is dark entirely, except lines equal to a string of `results = ["claimed", "not ready"]` (up to 8 strings of 1 to 80 printable ASCII characters). They go to Loki as `result <string>`, and the last one is the description of a passing status. A declared string that overlaps a secret or vault value refuses the row before the claim.

**Status.** One status per run on `factory-ci-schedule` (root) or `factory-ci-schedule/<project>`. An `error` always posts. A `success` or `failure` posts only when it differs from the last one and that one is at least an hour old. Test gates read named contexts, never the combined state.

**Tick behaviour and budget.** The job looks the slot up read only, pulls the step images, reads the vault, then creates the claim, so a taken slot costs no vault login. The pipeline gets 10 minutes from its start (under 7 is the target); the pull is outside that.

**Latency and coalescing.** A scheduled run starts 5 to 10 minutes after its slot and up to 45 minutes at worst (a busy tick, a retry after a backoff). Missed slots coalesce: after an outage of three slots the project runs once, for the newest due slot, never three times. The tick stays on GitHub-hosted runners; the schedule never moves to a self-hosted one. `FACTORY_CI_TOKEN` expires after 90 days: set a calendar reminder 14 days before the expiry, and replace it as described under the token steps. The job writes `schedule token expires in <n> days` when it nears the end.

**Merge gate.** `plan` and `ci --step` call `GET /repos/{o}/{r}/rules/branches/main` once. `main` needs a pull-request rule with one approval, code-owner review, `dismiss_stale_reviews_on_push` and `require_last_push_approval`, no force push and no deletion; otherwise no scheduled row and no manual run (`main not protected`). Private-repo rulesets need GitHub Pro on a personal account. Without it set `accept_unprotected_main = true` in the entry, which runs with a warning (`main unprotected accepted`). Add a `CODEOWNERS` file, keep the bypass list empty and give no agent merge rights. 0.6.0 refuses the key: remove it before a rollback.

**Manual run of one step.** `factory-monorepo-ci` has an optional input `step`. `ci --step claim` runs that marked step and its needs on ref `main` of a private repo under the same entry rules and gate, and writes no claim and no status. The runner refuses any other ref (`step not allowed`) before a vault call. Anyone who can dispatch the workflow (write access to this repo, from `main`, in the Environment `factory-ci`) can start it. Do not start one inside a slot window; no lock exists. `local --step` on a vault step ends `vault unavailable`.

**Release and rollback.** Pin first: record the 0.6.0 digest, set `RUNNER_IMAGE_DIGEST` to it, tag `rust-ci-runner-v0.7.0`, pin the new digest, watch two ticks, clear the variable. Roll back to the recorded digest, never an empty value. Before that remove `[schedule]`, `schedule = true`, `results` and `vault` from project files and `accept_unprotected_main` from the entry, because 0.6.0 refuses them. Alerts are in `rust-ci-runner/alerts/factory-ci.yaml`.

**Deferred, and risks.** The queue, state files and artifacts of the earlier design are not built (`specs/011-ci-state-queue/deferred/`). Known limits: a cancelled job leaves its claim in `r` until it goes stale (one retry after an hour); a manual and a scheduled run can overlap; the first matching item by id can be a subdomain item; every `run` item now pulls an image with `bw` (about 70 to 90 MB more); a free GitHub plan cannot pass the merge gate.

## Run a pipeline locally

```sh
rust-ci-runner run                  # the pipeline in the current directory
rust-ci-runner run --dir ../app     # another directory
rust-ci-runner run test             # one step and the steps it depends on
```

It uses the same graph and executor as a tick and exits non-zero if the pipeline failed. It needs no token and makes
no network call of its own. Secrets come from environment variables of the same name; a missing one fails the run
before any container starts and names the secret. If `FACTORY_CI_SECRETS` is set (comma-separated names), only those
names are looked up. `FACTORY_CI_ENGINE=podman` selects Podman. `docker = true` steps work without any opt-in.
Output goes to stdout, or to the log store when the `FACTORY_CI_LOG_*` variables are set (`--quiet-logs` then prints
nothing). Steps run as root in most images, so files they create in the checkout may be owned by root.

## Risks you accept

- Repo names are public. B is public, so the watch list and the tick summary show repo names. Job names, matrix
  values and logs show no branch, SHA, project path, secret name or run ID.
- `allow_docker` gives a repo's committers root on the runner and B's docker secrets. Turn it on only for repos whose
  committers you trust. Anyone who can push to a watched branch runs code on B's runners and can read the secrets
  their pipeline lists on `secret_branches`.
- Docker Hub pull limits apply to anonymous pulls from shared runners. A limit hit ends the item in `error`, which
  gets one retry; a second one stays red until a new commit.
- A secret is hidden in a log line only when its whole value appears in it. A step that transforms it (base64, URL
  encoding) or prints it across two lines reaches Loki unmasked. Loki holds the encoded output as printed, so
restrict who can read the store.
- Status links to Grafana stop working after its 14-day retention.
- The `ci` command reads its Bitwarden access token once and removes it from its own environment, but that does not
  clear the process environment file under proc: anything running as the same uid in the container can still read
  it. The runner container therefore runs as the VM user (`--user "$(id -u):$(id -g)"`), and the step containers, which are separate containers, never see it.
- The `ci` command does not allowlist the Loki host: the URL comes from Bitwarden, and the log token and the step
  output go there. Whoever can write to the Bitwarden project can send them anywhere, so write access to that
  project is a trust root.

## Limits

- A push is picked up at the next tick, up to 5 minutes later, or later if the tick is busy.
- Secret names must not start with `GH_`, `GITHUB_`, `ACTIONS_`, `RUNNER_`, `DOCKER_`, `FACTORY_CI` and a few other
  prefixes. Step names `clone` and `dind` are reserved.
- No per-step statuses, artifacts, caches, service containers or matrices.

## Tests

`make test` runs unit tests, and integration tests that need a running Docker with network access. `make lint` is
`cargo fmt --check` and `cargo clippy -- -D warnings`. The workflow `factory-ci-selftest.yml` builds the binary,
runs `tests/fixtures/selftest/`, checks the watch list, and lints the tick and release workflows.
