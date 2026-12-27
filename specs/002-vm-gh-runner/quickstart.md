# Quickstart: owner setup, live checks, rotation and removal of the VM runner

Nothing here was run. Steps marked "owner" need the owner's accounts. Run the VM commands in an IAP SSH session of your own (`gcloud compute ssh <vm> --zone <zone> --project <project> --tunnel-through-iap`), never from this repository's CI.

## Placeholders

`<project>`, `<zone>`, `<vm>`: the values of the Bitwarden keys `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`. `<owner>/<repo>`: the private runner repository (the value of `GH_RUNNER_REPO`). `<digest>`: the 64 hex characters from the image workflow's job summary. Never write the real values in a file, a commit or a pull request.

## One-time setup

1. **PAT (owner).** GitHub, Settings, Developer settings, Fine-grained personal access tokens, Generate new token. Resource owner: your personal account. Repository access: only `<owner>/<repo>`. Repository permissions: Administration, Read and write (Metadata read is added by default). Nothing else. Expiry: the shortest you will keep up with (open question 6; default one year). Copy it once.
2. **Bitwarden (owner).** Add two secrets: `GH_RUNNER_PAT` (the token) and `GH_RUNNER_REPO` (`<owner>/<repo>`). Give the CI machine account read access to both. Do not write either value anywhere else.
3. **Pre-checks on the VM (owner), before the script is written (U1, U2, U4).**
   - `command -v docker iptables swapon mkswap dd flock timeout journalctl` prints six or seven paths and no blank. Missing `swapon` or `mkswap` only turns swap off.
   - `sudo iptables -S DOCKER-USER` prints `-N DOCKER-USER` (the chain exists). If it does not, stop: the metadata block needs another design.
   - `swapon --show` runs (it may print nothing).
   - `journalctl --disk-usage` and `df -h /run` tell whether the journal sits in RAM.
   - `docker info 2>&1 | grep -i swap` shows whether Docker enforces a swap limit.
4. **First image publish.** Merge PR1. The `publish` job prints `sha256:<digest>` and the sizes in its summary.
5. **Make the package public (owner).** GitHub, your profile, Packages, `gh-runner`, Package settings, Change visibility, Public. (No API for this on a personal account is known; U8.) Check from the VM, with an empty Docker config so no credential helps: `DOCKER_CONFIG=$(mktemp -d) docker pull ghcr.io/sudtanj/gh-runner@sha256:<digest>` succeeds (Q0).
6. **Put the digest in the script.** A pull request edits the one image constant in `scripts/vm/runner.sh`. `tests/vm-runner.sh` checks the form.
7. **Boot hook (owner), after PR2 merges.** First see whether the VM already has a startup script: `gcloud compute instances describe <vm> --zone <zone> --project <project> --format='value(metadata.items)'` and look for `startup-script`. If none:
   `gcloud compute instances add-metadata <vm> --zone <zone> --project <project> --metadata-from-file startup-script=scripts/vm/boot.sh`
   If one exists, merge the two by hand. The hook holds no secret. Without it the runner still works; after a reboot the container waits (fail closed) until the next CI run.
8. **CI helper check (Q-ci).** The first `vm-setup` run after PR2 runs `scripts/ci/gh-runner-api.sh token`. If it prints `gh-runner: curl not runnable`, the private curl path in dilu-runner changed (U6, R7): fix the path or take open question 3.

## Live checks

Each check names the acceptance criterion it proves.

| ID | Check | Pass when | AC |
|----|-------|-----------|----|
| Q0 | Anonymous pull of the pinned digest from the VM (step 5) | The pull completes with no login | AC-002, AC-016 |
| Q1 | Merge PR2. Read the `vm-setup` log and the runner repository's Settings, Actions, Runners | The job ends `vm-runner: ok`; the runner `gce-e2micro` shows Idle; the job's `online` poll passes; no token, PAT or repository name is in the log | AC-001, AC-005 |
| Q2 | Re-run the job twice | Every `vm-runner:` line says `unchanged`; `register` says `unchanged`, which also shows no token was sent | AC-003, AC-018 |
| Q3 | Reboot the VM (`sudo reboot` in your SSH session). After 3 minutes, with the boot hook installed: `docker ps` shows `gh-runner` up, `sudo iptables -S DOCKER-USER` shows the reject rule, `swapon --show` lists the file, and Settings shows the runner Idle. Without the hook: the container restarts and exits (read `docker logs gh-runner`: `metadata reachable, refusing to start`) until a CI run | As stated | AC-021, AC-009, AC-010 |
| Q4 | In the runner repository, run a workflow whose shell step writes a 1 GB file into its workspace and into `/tmp`, then run a second one that lists the workspace. On the VM compare `df -h /` before and after | The second job sees an empty workspace; free disk is within 100 MB of before | AC-019 |
| Q5 | Run a workflow with shell steps that print `id -u`, `ls -l /var/run/docker.sock`, `sudo -n true`, `(exec 3<>/dev/tcp/169.254.169.254/80) 2>&1`, and `free -m`; add a step that allocates 900 MB | `id -u` is not 0; no socket; `sudo` not found; the metadata connect is refused; the allocation job is killed, the VM stays reachable and the container restarts | AC-007, AC-020 |
| Q5b | On the VM during an idle runner: `docker stats --no-stream gh-runner` and `free -m` | Container memory at or under 150 MiB; host available memory at or over 250 MiB. Record both in research.md | SC-003 |
| Q6 | PAT rotation (below) | A run passes with the new PAT and fails with a clear PAT message when the old one is revoked | AC-022 |
| Q7 | Forced re-registration (below) | The runner returns to Idle and the old registration is gone | AC-022 |
| Q8 | Removal (below) | The runner is gone from GitHub and the container is gone from the VM | AC-022 |

## Rotation runbook (PAT)

1. Create a new fine-grained PAT as in step 1.
2. In Bitwarden, replace the value of `GH_RUNNER_PAT`.
3. Re-run the latest `vm-setup` job on `main`. It passes and prints `unchanged`.
4. Revoke the old PAT in GitHub.
5. Confirm a new run still passes. A runner already online keeps taking jobs during all of this; the PAT is used only by CI.

## Forced re-registration (stale or broken runner)

Use when the runner shows Offline for good, was deleted, or its credentials are suspect.

1. In the repository, Settings, Actions, Runners: delete `gce-e2micro` if it is still listed.
2. On the VM: `sudo docker rm -f gh-runner` and `sudo docker volume rm gh-runner-state`.
3. Re-run `vm-setup` on `main`. CI finds no online runner, fetches a token and `runner.sh` registers a new one.

## Removal (rollback of the runner)

1. Delete `gce-e2micro` in the repository's runner settings.
2. On the VM: `sudo docker rm -f gh-runner`; optionally `sudo docker volume rm gh-runner-state gh-runner-work`; `sudo swapoff /mnt/stateful_partition/swapfile && sudo rm /mnt/stateful_partition/swapfile`; `sudo iptables -D DOCKER-USER -d 169.254.169.254 -p tcp -m multiport --dports 80,443 -j REJECT`.
3. `gcloud compute instances remove-metadata <vm> --zone <zone> --project <project> --keys startup-script`.
4. Remove the Bitwarden secrets and revoke the PAT.
5. Revert PR2 so CI stops running the second session; until then it re-creates the runner.

## Updating the image or the runner version

1. Edit `RUNNER_VERSION` and the checksum on the adjacent line in `images/gh-runner/Dockerfile` (the checksum is in the release notes of `actions/runner`). Bump the base digest in the same pull request if you want a fresh base. Set a reminder at 45 days: GitHub stops serving jobs to a runner more than 63 days behind a release (open question 1).
2. Merge. The `publish` job prints the new digest.
3. A second pull request edits the image constant in `scripts/vm/runner.sh`. On merge `vm-setup` waits for an idle worker (up to 4 minutes), replaces the container and removes the old image. The runner keeps its registration through the volume.
4. If the new image fails its isolation or health step, the run fails. Revert the digest in a pull request and the next run restores the old image.

## Using the runner

In the runner repository, write `runs-on: [self-hosted, e2micro]`. Use shell steps and JavaScript actions. A `container:` job, a service container or an action that needs the Docker socket fails on purpose. Keep the repository private.
