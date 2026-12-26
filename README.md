# infrastructure

sudtanj's infrastructure scripts and CI workflows, MIT licensed.

I built these for my own repositories and needs. You can read, fork and reuse them, but expect
defaults, names and limits chosen for one owner, and no promise of support or stable interfaces.

## How it runs

Every CI job runs inside [`docker.io/sudtanj/dilu-runner`](https://hub.docker.com/r/sudtanj/dilu-runner)
([source](https://github.com/sudtanj/dilu)), pinned by digest. The image has static bash 5.3,
the Bitwarden Secrets Manager CLI `bws`, `dilu-env` and `dilu-gcp-ssh`, and nothing else: no
coreutils, no package manager, no `curl` or `git`. Scripts here use bash builtins. The `vm-setup`
job (feature `001-ci-vm-iap`) runs `scripts/vm/setup.sh` on a GCP VM with `dilu-gcp-ssh`, which
does IAP SSH with OS Login without `gcloud` or `ssh`. It runs on `main` only, in the `vm`
environment, through `dilu-env`, with `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE` and `GCP_VM_NAME`
loaded from Bitwarden. The `test` job checks that the pinned image contains `dilu-gcp-ssh`.

CI holds one secret, `BWS_ACCESS_TOKEN`, a Bitwarden machine-account token. A step that needs
secrets runs through `dilu-env`, which loads the keys listed in `DILU_KEYS` from Bitwarden,
masks their values in the log, and keeps the token away from your command:

```yaml
jobs:
  deploy:
    runs-on: ubuntu-24.04
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:cf6f67a01c4bd3aa8b9550e588f720f0d3f67f57a83f8e4f0c16ce1228c5f2e9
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

## Layout

- `.github/workflows/ci.yml`: syntax-checks every `*.sh`, runs `tests/*.sh` inside dilu-runner and,
  on `main`, runs the `vm-setup` job.
- `tests/repo.sh`: fails if a workflow job is not pinned to the same dilu-runner digest, if a
  workflow reads any secret other than `BWS_ACCESS_TOKEN`, or if `vm-setup` drops its guards
  (environment, `main` only, `needs: test`, read-only permissions, 20 minute limit). These rules
  catch mistakes in the merged file, not a pull request that edits the tests.
- `tests/public.sh`: fails if a tracked file holds a key, token, private IP, personal email or
  stray UUID. It prints file, line and rule, never the matched text.
- `tests/vm-setup.sh` and `tests/bootstrap.sh`: check the VM script, and run the bootstrap against
  a stub `gcloud`.
- `scripts/vm/setup.sh`: the idempotent presetup the `vm-setup` job streams to the VM over IAP SSH.
- `scripts/gcp/bootstrap.sh`: the one-time, repeatable GCP setup. Run it in Google Cloud Shell: `bash scripts/gcp/bootstrap.sh PROJECT_ID ZONE VM`. It gives `ci-deploy` a custom role with `compute.instances.getGuestAttributes` on the VM (created, undeleted or updated to match), and warns if the VM publishes no ed25519 host key: reboot it once after guest attributes are on. The VM gets the `logging-write` scope, which does nothing until you grant `vm-runner` `roles/logging.logWriter`. A fresh `osAdminLogin` grant can take a minute to apply.
- `.specify/`: [Spec Kit](https://github.com/github/spec-kit) setup. The constitution in
  `.specify/memory/constitution.md` holds the rules, and the plan and tasks templates default to
  dilu-runner.

## Adding something

Each change goes through Spec Kit: `/speckit-specify`, `/speckit-plan`, `/speckit-tasks`, then
`/speckit-implement`. Put scripts under `scripts/<area>/` and their tests in
`tests/<feature>.sh`. To move to a new dilu-runner image, update every digest pin in one commit;
`tests/repo.sh` fails if they differ.
