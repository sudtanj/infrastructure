# Agent notes

Read `.specify/memory/constitution.md` first. Every CI job and script targets the pinned
`docker.io/sudtanj/dilu-runner` image: bash 5.3 builtins, `bws`, `dilu-env` and `dilu-gcp-ssh` only, no coreutils.
The two image jobs in `docker-images.yml` are the one exception, and the VM scripts (`scripts/vm/`) run on the VM's own tools.
Secrets come from Bitwarden through `dilu-env` and `DILU_KEYS`; CI holds only `BWS_ACCESS_TOKEN`.
This repository is public: no secret, key, private IP, personal email or real identifier in any
tracked file, commit message or PR text (`tests/public.sh` checks files).
Do new work through Spec Kit (`/speckit-specify` and onward).
