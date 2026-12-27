# infrastructure

sudtanj's infrastructure scripts and CI workflows, MIT licensed.

I built these for my own repositories and needs. You can read, fork and reuse them, but expect
defaults, names and limits chosen for one owner, and no promise of support or stable interfaces.

## How it runs

Every CI job runs inside [`docker.io/sudtanj/dilu-runner`](https://hub.docker.com/r/sudtanj/dilu-runner)
([source](https://github.com/sudtanj/dilu)), pinned by digest. The two jobs in
`docker-images.yml` are the exception: they build Docker images and need a Docker daemon. The image has static bash 5.3,
the Bitwarden Secrets Manager CLI `bws`, `dilu-env` and `dilu-gcp-ssh`, and nothing else: no
coreutils, no package manager, no `curl` or `git`. Scripts here use bash builtins. The `vm-setup`
job (feature `001-ci-vm-iap`) runs `scripts/vm/setup.sh` on a GCP VM with `dilu-gcp-ssh`, which
does IAP SSH with OS Login without `gcloud` or `ssh`. It runs on `main` only, in the `vm`
environment, through `dilu-env`, with `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE` and `GCP_VM_NAME`
loaded from Bitwarden. It also runs once a week on a schedule. The `test` job checks that the
pinned image contains `dilu-gcp-ssh`.

### The self-hosted runner (feature `002-vm-gh-runner`)

The VM also runs one GitHub Actions runner for one private repository, in a Docker container with
a 256 MiB memory limit, no capabilities, a read-only root and no Docker socket. A second SSH
session in `vm-setup` streams `scripts/vm/runner.sh`. Before that session, `scripts/ci/gh-runner-api.sh`
checks that the runner repository is private and is not this one, asks GitHub whether the runner
is online, and fetches a one-hour registration token only when it is not. After the session it
polls until the runner shows `online`. The PAT stays in Bitwarden and in the CI step; the VM only
ever sees the one-hour token, on stdin.

- Bitwarden keys: `GH_RUNNER_PAT` (fine-grained PAT, Administration read and write on the runner
  repository, 90 days) and `GH_RUNNER_REPO` (`<owner>/<repo>`).
- Target it with `runs-on: [self-hosted, e2micro]` and a `timeout-minutes` of 20 or less.
- The runner yields to the feiyi daemon on the same VM: `--cpu-shares 128` loses CPU contention and
  `--oom-score-adj 1000` makes it the first victim of a host OOM. `runner.sh` prints the container's
  memory peak, swap peak and OOM kill count on every run, to tune the 256 MiB cap. The container gets
  256 MiB of RAM and up to 256 MiB of swap in a 2 GiB host swap file. Jobs that spill into swap run
  slower on the standard persistent disk, and the runner keeps the lowest OOM and CPU priority.
  `swap peak` prints `unknown` on kernels older than 6.5, which have no `memory.swap.peak`.
- The runner is not a sandbox. It serves one private repository and limits what a job reaches
  (no metadata server, no VPC, no host SSH); it does not stop a kernel escape.
- The image comes from `docker-images/gh-runner/` and is published to Docker Hub by `docker-images.yml` from
  `main`. `runner.sh` pins it by digest. To bump it, merge the image change, read the digest from
  the `publish` summary, then change the one image line in `runner.sh` in a second pull request.
- The weekly run restarts a stopped runner and re-registers a deleted one. It then fails when a
  runner release newer than the pin has been out for more than 45 days: bump `RUNNER_VERSION` and
  its checksum in the Dockerfile. GitHub disables scheduled workflows after 60 days without
  activity in a public repository; a push to `main` re-enables it.
- One-time owner steps (PAT, Bitwarden, the `vm` environment, the public package, the boot hook)
  are in `specs/002-vm-gh-runner/quickstart.md`.

CI holds one secret, `BWS_ACCESS_TOKEN`, a Bitwarden machine-account token. A step that needs
secrets runs through `dilu-env`, which loads the keys listed in `DILU_KEYS` from Bitwarden,
masks their values in the log, and keeps the token away from your command:

```yaml
jobs:
  deploy:
    runs-on: ubuntu-24.04
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:a4cb0ccbda5de17336bda986caa9cf18615404608c9de047e3b151a9a9cab16c
    steps:
      - run: scripts/deploy/run.sh
        shell: dilu-env bash --noprofile --norc -euo pipefail {0}
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
          DILU_KEYS: DEPLOY_KEY
```

Logs are public. Never commit a secret value; name secrets by their Bitwarden key. The repository
is public, so keep real project IDs, VM names, account emails and private IPs out too; docs use
placeholders. A new push to a pull request cancels its stale run. Every commit on `main` gets its own run,
and a run in progress on `main` is never cancelled.

### Run a VM script by hand (feature `008-vm-run`)

The `vm-run` workflow runs chosen scripts from `scripts/vm/` without a push. It does not run `setup.sh`.

1. Open Actions, pick `vm-run`, click Run workflow.
2. Keep the ref on `main`. Any other ref shows a skipped job and loads no secret.
3. Tick the scripts to run. Today that is `runner`. Ticking nothing fails the `Select scripts` step
   before any secret loads.

Ticked scripts run in the order of the checkboxes and stop at the first failure. Anyone with write
access can dispatch. The job shares the `vm-setup` concurrency group, and GitHub keeps one pending
run per group. A dispatch can replace a pending push run, and the reverse. Do not dispatch while
a deploy is pending. After any dispatch, check that `vm-setup` has run since the last push to `main`.

To add a script, edit four places in `.github/workflows/vm-run.yml`:

- an input, boolean with default false, named in lowercase letters (`foo` runs `scripts/vm/foo.sh`);
- a job-level `RUN_FOO: ${{ inputs.foo }}` line;
- a `|| $RUN_FOO == true` term in the `Select scripts` check;
- an `if [[ $RUN_FOO == true ]]; then ... fi` block in `Run the VM scripts`.

`tests/repo.sh` keeps the four in step. Review each new script: it runs as root on the VM.

The owner sets these in the repository settings; the tests cannot read them:

- Environment `vm`: deployment branches limited to exactly `main`, with `BWS_ACCESS_TOKEN` as its only secret.
- No repository-level Actions secret.
- Ruleset on `main`: pull request required, `test` check required, no bypass, no force push or deletion.
- `GH_RUNNER_PAT` scoped to the runner repository with Administration only. The service account has IAP SSH rights only.

## Layout

- `.github/workflows/ci.yml`: syntax-checks every `*.sh`, runs `tests/*.sh` inside dilu-runner and,
  on `main`, runs the `vm-setup` job.
- `.github/workflows/vm-run.yml`: manual dispatch of chosen `scripts/vm/` scripts, `main` only.
- `tests/repo.sh`: fails if a workflow job is not pinned to the same dilu-runner digest, if a
  workflow reads any secret other than `BWS_ACCESS_TOKEN`, or if `vm-setup` drops its guards
  (environment, `main` only, `needs: test`, read-only permissions, 20 minute limit). These rules
  catch mistakes in the merged file, not a pull request that edits the tests.
- `tests/public.sh`: fails if a tracked file holds a key, token, private IP, personal email or
  stray UUID. It prints file, line and rule, never the matched text.
- `tests/vm-setup.sh` and `tests/bootstrap.sh`: check the VM script, and run the bootstrap against
  a stub `gcloud`.
- `scripts/vm/setup.sh`: the idempotent presetup the `vm-setup` job streams to the VM over IAP SSH.
- `scripts/vm/runner.sh`: the second stream. Swap, firewall rules, image pull, registration and the
  runner container, each step checking state first. `scripts/vm/boot.sh`: the owner pastes it into the
  VM's `startup-script` metadata; it restores firewall rules and swap at boot, then starts the container.
- `scripts/ci/gh-runner-api.sh`: the CI helper (`token` and `online` modes, the version check).
- `docker-images/<name>/`: one folder per image. `gh-runner/` is the runner image (Dockerfile, entrypoint, probe, hooks, `clean.sh`, `smoke.sh`).
- `.github/workflows/runner-image.yml`: builds and smoke-tests the image on pull requests, publishes
  from `main`. `.github/dependabot.yml` bumps the action SHA pins.
- `tests/vm-runner.sh`, `tests/runner-api.sh`, `tests/image.sh`: check the scripts above against stubs.
- `scripts/gcp/bootstrap.sh`: the one-time, repeatable GCP setup. Run it in Google Cloud Shell: `bash scripts/gcp/bootstrap.sh PROJECT_ID ZONE VM`. It gives `ci-deploy` a custom role with `compute.instances.getGuestAttributes` on the VM (created, undeleted or updated to match), and warns if the VM publishes no ed25519 host key: reboot it once after guest attributes are on. The VM gets the `logging-write` scope, which does nothing until you grant `vm-runner` `roles/logging.logWriter`. A fresh `osAdminLogin` grant can take a minute to apply.
- `.specify/`: [Spec Kit](https://github.com/github/spec-kit) setup. The constitution in
  `.specify/memory/constitution.md` holds the rules, and the plan and tasks templates default to
  dilu-runner.

## Adding something

Each change goes through Spec Kit: `/speckit-specify`, `/speckit-plan`, `/speckit-tasks`, then
`/speckit-implement`. Put scripts under `scripts/<area>/` and their tests in
`tests/<feature>.sh`. To move to a new dilu-runner image, update every digest pin in one commit;
`tests/repo.sh` fails if they differ.
