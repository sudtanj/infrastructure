# Agent notes

Read `.specify/memory/constitution.md` first. Every CI job and script targets the pinned
`docker.io/sudtanj/dilu-runner` image: bash 5.3 builtins, `bws` and `dilu-env` only, no coreutils.
Secrets come from Bitwarden through `dilu-env` and `DILU_KEYS`; CI holds only `BWS_ACCESS_TOKEN`.
Do new work through Spec Kit (`/speckit-specify` and onward).
