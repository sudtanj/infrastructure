# Agent notes

Read `.specify/memory/constitution.md` first. Every CI job and script targets the pinned
`docker.io/sudtanj/dilu-runner` image: bash 5.3 builtins, `bws`, `dilu-env` and `dilu-gcp-ssh` only (plus `dilu-ssh` once the pinned image has it), no coreutils.
The two image jobs in `docker-images.yml`, job `check` of `feiyi-versions.yml` (container-less, needs `gh`, `git`, `gpg`) and job `scope` of `ci.yml` are the exceptions, and the scripts in `scripts/gcp-vm/` and `scripts/opi/` run on the target's own tools.
Secrets come from Bitwarden through `dilu-env` and `DILU_KEYS`; CI holds only `BWS_ACCESS_TOKEN` and `TAILNET_BWS_ACCESS_TOKEN` (a secret of the `tailnet` environment, `main` only).
This repository is public: no secret, key, private IP, personal email or real identifier in any
tracked file, commit message or PR text (`tests/public.sh` checks files).
Do new work through Spec Kit (`/speckit-specify` and onward).
