# Agent notes

Read `.specify/memory/constitution.md` first. Every CI job and script targets the pinned
`docker.io/sudtanj/dilu-runner` image: bash 5.3 builtins, `bws` and `dilu-env` only, no coreutils.
A job may use another digest-pinned image only for a tool dilu-runner cannot hold, justified in the
plan's Complexity Tracking and allowlisted by job name in `tests/repo.sh`.
Secrets come from Bitwarden through `dilu-env` and `DILU_KEYS`; CI holds only `BWS_ACCESS_TOKEN`.
This repository is public: no secret, key, private IP, personal email or real identifier in any
tracked file, commit message or PR text (`tests/public.sh` checks files).
Do new work through Spec Kit (`/speckit-specify` and onward).
