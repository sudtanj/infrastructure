# infrastructure

sudtanj's infrastructure scripts and CI workflows, MIT licensed.

I built these for my own repositories and needs. You can read, fork and reuse them, but expect
defaults, names and limits chosen for one owner, and no promise of support or stable interfaces.

## How it runs

Every CI job runs inside [`docker.io/sudtanj/dilu-runner`](https://hub.docker.com/r/sudtanj/dilu-runner)
([source](https://github.com/sudtanj/dilu)), pinned by digest. The image has static bash 5.3,
the Bitwarden Secrets Manager CLI `bws` and `dilu-env`, and nothing else: no coreutils, no package
manager, no `curl` or `git`. Scripts here use bash builtins.

CI holds one secret, `BWS_ACCESS_TOKEN`, a Bitwarden machine-account token. A step that needs
secrets runs through `dilu-env`, which loads the keys listed in `DILU_KEYS` from Bitwarden,
masks their values in the log, and keeps the token away from your command:

```yaml
jobs:
  deploy:
    runs-on: ubuntu-24.04
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:21ea49a6ee9d8917e1e43795fc3ce1dcd1939c098f8a0968b8099eefa2b0b61f
    steps:
      - run: scripts/deploy/run.sh
        shell: dilu-env bash --noprofile --norc -euo pipefail {0}
        env:
          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}
          DILU_KEYS: DEPLOY_KEY
```

Logs are public. Never commit a secret value; name secrets by their Bitwarden key.

## Layout

- `.github/workflows/ci.yml`: syntax-checks every `*.sh` and runs `tests/*.sh` inside dilu-runner.
- `tests/repo.sh`: fails if a workflow job is not pinned to the same dilu-runner digest, or if a
  workflow reads any secret other than `BWS_ACCESS_TOKEN`.
- `.specify/`: [Spec Kit](https://github.com/github/spec-kit) setup. The constitution in
  `.specify/memory/constitution.md` holds the rules, and the plan and tasks templates default to
  dilu-runner.

## Adding something

Each change goes through Spec Kit: `/speckit-specify`, `/speckit-plan`, `/speckit-tasks`, then
`/speckit-implement`. Put scripts under `scripts/<area>/` and their tests in
`tests/<feature>.sh`. To move to a new dilu-runner image, update every digest pin in one commit;
`tests/repo.sh` fails if they differ.
