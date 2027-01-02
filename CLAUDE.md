# Agent notes

Read `.specify/memory/constitution.md` first. Every CI job and script targets the pinned
`docker.io/sudtanj/dilu-runner` image: bash 5.3 builtins, `bws`, `dilu-env` and `dilu-gcp-ssh` only (plus `dilu-ssh` once the pinned image has it), no coreutils.
The four image jobs in `docker-images.yml` (`build`, `build-honeygain` and `build-packetstream`, which alone build and run the closed Honeygain and PacketStream binaries under QEMU, and `publish`), job `check` of `feiyi-versions.yml` (container-less, needs `gh`, `git`, `gpg`), job `check` of `tailscale-versions.yml` (needs `docker`, `gh`, `jq`), job `check` of `honeygain-versions.yml` (needs `docker`, `gh`, `jq`, `skopeo`) and jobs `scope`, `opi-apply`, `honeygain-apply` and `packetstream-apply` of `ci.yml` are the exceptions, and the scripts in `scripts/gcp-vm/` and `scripts/opi/` run on the target's own tools.
Secrets come from Bitwarden through `dilu-env` and `DILU_KEYS`; CI holds only `BWS_ACCESS_TOKEN`.
Four workflows join the tailnet, `opi-health.yml`, `opi-tailscale.yml`, `opi-honeygain.yml` and `opi-packetstream.yml`, each with golden copies in `tests/golden/`. Never dispatch `opi-tailscale.yml`, `opi-honeygain.yml` or `opi-packetstream.yml` until the owner says so.
This repository is public: no secret, key, private IP, personal email or real identifier in any
tracked file, commit message or PR text (`tests/public.sh` checks files).
Do new work through Spec Kit (`/speckit-specify` and onward).
