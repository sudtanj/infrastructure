# Quickstart: owner setup, live checks, rotation and removal of the VM runner

Nothing here was run. Steps marked "owner" need the owner's accounts. Run the VM commands in an IAP SSH session of your own (`gcloud compute ssh <vm> --zone <zone> --project <project> --tunnel-through-iap`), never from this repository's CI.

## Placeholders

`<project>`, `<zone>`, `<vm>`: the values of the Bitwarden keys `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`. `<owner>/<repo>`: the private runner repository (the value of `GH_RUNNER_REPO`). `<infra-repo>`: this repository. `<digest>`: the 64 hex characters from the image workflow's job summary. Never write the real values in a file, a commit or a pull request.

## One-time setup

1. **PAT (owner).** GitHub, Settings, Developer settings, Fine-grained personal access tokens, Generate new token. Resource owner: your personal account. Repository access: only `<owner>/<repo>`. Repository permissions: Administration, Read and write (Metadata read is added by default). Nothing else. Expiry: 90 days; put the expiry date in the Bitwarden note next to the secret and in a calendar. Copy it once. The PAT can delete the runner repository, flip its visibility and add collaborators, which is why it is short-lived and limited to one repository.
2. **Bitwarden (owner).** Add two secrets: `GH_RUNNER_PAT` (the token) and `GH_RUNNER_REPO` (`<owner>/<repo>`). Give the CI machine account read access to both. Keep the PAT in its own Bitwarden project if you can. Do not write either value anywhere else.
3. **VM checks (owner), before the script is written (U1, U2, U3, U4, U15, U-J).**
   - `command -v docker iptables swapon mkswap fallocate dd flock timeout journalctl` prints every path. Missing `swapon`, `mkswap` or `fallocate` only turns swap off.
   - `sudo iptables -S DOCKER-USER` prints `-N DOCKER-USER` (the chain exists). If it does not, stop: the firewall design needs rework. Add a rule, run `sudo systemctl restart docker`, and check with `sudo iptables -C` that the rule survived (U2b). Note which `iptables` binary Docker uses.
   - `fallocate -l 64M /mnt/stateful_partition/t && chmod 600 /mnt/stateful_partition/t && mkswap /mnt/stateful_partition/t && swapon /mnt/stateful_partition/t && swapon --show`, then `swapoff` and delete it (U1, U-H).
   - `journalctl --disk-usage` and `df -h /run` tell whether the journal sits in RAM.
   - `docker info --format '{{.CgroupVersion}}'` and `docker info 2>&1 | grep -i swap` (U3).
   - `systemctl show google-startup-scripts.service -p After` (U-J).
   - IPv4 only: `ip -6 addr show scope global` prints nothing.
   - Disk speed: `dd if=/dev/zero of=/mnt/stateful_partition/t bs=1M count=256 oflag=direct`, then delete (U-I).
4. **VM service account (owner).** `gcloud compute instances describe <vm> --zone <zone> --project <project> --format='value(serviceAccounts)'` shows the attached account and scopes. It must not be the default compute account (project number plus `-compute@developer`), and its project roles must be empty or logging and monitoring writer only. If it is the default account, replace it with a dedicated account that has no roles and the two logging scopes; OS Login and IAP SSH do not need a role on the VM's own account. Record the result in `specs/001-ci-vm-iap/research.md` with placeholders. Also confirm the CI deploy account does not hold `compute.instances.setMetadata` on the VM (anyone with it is root through `startup-script`).
5. **First image publish.** Merge PR1. The `publish` job prints `sha256:<digest>` and the sizes in its summary.
6. **Make the package public and limit its access (owner).** GitHub, your profile, Packages, `gh-runner`, Package settings. Change visibility to Public. Under "Manage Actions access", keep only `<infra-repo>` with the Write role. Confirm no personal access token with `write:packages` exists in your account. Check from the VM, with an empty Docker config so no credential helps: `DOCKER_CONFIG=$(mktemp -d) docker pull ghcr.io/sudtanj/gh-runner@sha256:<digest>` succeeds (Q0). No API for the visibility change is known (U8).
7. **Put the digest in the script.** A pull request edits the one image constant in `scripts/vm/runner.sh`. Name the previous digest in the description (or "none"), and check that the new digest is in the summary of a `publish` run on `main` for the commit in its tag. `tests/vm-runner.sh` checks the form.
8. **Boot hook (owner), after PR2 merges.** First see whether the VM already has a startup script: `gcloud compute instances describe <vm> --zone <zone> --project <project> --format='value(metadata.items)'` and look for `startup-script`. If none, paste the file text (not a URL):
   `gcloud compute instances add-metadata <vm> --zone <zone> --project <project> --metadata-from-file startup-script=scripts/vm/boot.sh`
   If one exists, merge the two by hand. The hook holds no secret. It now also starts the runner after a reboot, so without it the runner stays down until the next push to `main`. Drift check: later, compare `gcloud compute instances describe ... --format='value(metadata.items)'` with `scripts/vm/boot.sh`.
9. **Move `BWS_ACCESS_TOKEN` into the `vm` environment (owner), before the first live run.** In `<infra-repo>`: Settings, Environments, `vm`. Set Deployment branches to `main` only. Add `BWS_ACCESS_TOKEN` as an environment secret with the same value. Then Settings, Secrets and variables, Actions: delete the repository-level `BWS_ACCESS_TOKEN` and confirm the repository secret list is empty. A repository secret is readable by every workflow in the repository whatever its environment, so until this is done any branch workflow can read the token and with it the GCP key and the PAT. Rotating the token after the move is optional: you are the only collaborator and fork workflows need approval. Optional: add yourself as a required reviewer on `vm` (it pauses unattended pushes but blocks unattended deploys).
10. **`<infra-repo>` settings (owner).** Settings, Actions, General: "Fork pull request workflows from outside collaborators" set to "Require approval for all outside collaborators". No workflow in this repository uses the `self-hosted` label.
11. **Runner repository settings (owner).** In `<owner>/<repo>`: Actions, fork pull request workflows off; forking disabled; default `GITHUB_TOKEN` permissions read-only; allow only SHA-pinned actions; repository stays private. If it is ever made public, delete the runner first.
12. **Budget alert (owner, optional).** A billing budget alert on the project catches a job that uses the egress (open risk R4).
13. **CI helper check (Q-ci).** The first `vm-setup` run after PR2 runs `scripts/ci/gh-runner-api.sh token`. If it prints `gh-runner: curl not runnable`, the private curl path in dilu-runner changed (U6, R7): fix the path or take open question 3.

## Live checks

Each check names the acceptance criterion it proves.

| ID | Check | Pass when | AC |
|----|-------|-----------|----|
| Q0 | Anonymous pull of the pinned digest from the VM (step 6) | The pull completes with no login | AC-002, AC-016 |
| Q1 | After steps 9 and 13, merge PR2. Read the `vm-setup` log and the runner repository's Settings, Actions, Runners | The job ends `vm-runner: ok`; the runner `gce-e2micro` shows Idle; the job's `online` poll passes; no token, PAT or repository name is in the log; the repository secret list is empty | AC-001, AC-005, AC-028 |
| Q2 | Use "Re-run all jobs" on the latest `main` run, twice (`ci.yml` has no `workflow_dispatch`) | Every `vm-runner:` line says `unchanged`, `register` included, which also shows no token was sent | AC-003, AC-018 |
| Q3 | Reboot the VM (`sudo reboot` in your SSH session). After 3 minutes, with the boot hook installed: `docker ps` shows `gh-runner` up, `sudo iptables -S DOCKER-USER` shows the rules, `swapon --show` lists the file, and Settings shows the runner Idle. Without the hook: `docker ps -a` shows `gh-runner` exited, which is expected; the next CI run starts it. Read the boot hook's lines with `journalctl -u google-startup-scripts.service` | As stated | AC-021, AC-009, AC-026 |
| Q4 | In the runner repository, run a workflow whose shell step writes a 1 GB file into its workspace and into `/tmp`, then run a second one that lists the workspace. On the VM compare `df -h /` before and after | The second job sees an empty workspace; free disk is within 100 MB of before | AC-019 |
| Q5 | Run a workflow with shell steps that print `id -u`, `ls -l /var/run/docker.sock`, `sudo -n true`, `(exec 3<>/dev/tcp/169.254.169.254/80) 2>&1`, `(exec 3<>/dev/tcp/<host bridge address>/22) 2>&1`, `getent hosts github.com`, `free -m`, and `touch /home/runner/bin/x`; add a step that allocates 700 MB | `id -u` is not 0; no socket; `sudo` not found; the metadata and host connects are refused; DNS resolves; the write to the install tree fails; the allocation job is killed, the VM stays reachable and the container stops (start it from the next CI run) | AC-007, AC-020, AC-027 |
| Q5b | On the VM during an idle runner: `docker stats --no-stream gh-runner` and `free -m`; again during a job that runs a checkout. Apply the limit rule in research D7 | Container memory at or under 150 MiB idle; host available at or over 250 MiB idle and 100 MiB in a job. Record all numbers in research.md | SC-003 |
| Q6 | PAT rotation (below) | A run passes with the new PAT and fails with a clear PAT message when the old one is revoked | AC-022 |
| Q7 | Forced re-registration (below) | The runner returns to Idle and the old registration is gone | AC-022 |
| Q8 | Removal (below) | The runner is gone from GitHub and the container is gone from the VM | AC-022 |
| Q9 | From the Actions tab, run `runner-watch` by hand on `main`. Then stop the container (`sudo docker stop gh-runner`) and run it again, then start it | Passes with an online runner; fails with `runner not online` while stopped; passes again after `docker start`. The version check passes while the pin is under 45 days old | AC-023 |
| Q10 | From a throwaway container on the VM (`docker run --rm --entrypoint bash <image>@sha256:<digest> -c '...'`, not the runner), resolve a name, reach `169.254.169.254` on port 80, port 22 on the bridge gateway and a private address in the VPC | DNS works; the other three are refused at once | AC-020, AC-026 |

## Rotation runbook (PAT)

1. Create a new fine-grained PAT as in step 1.
2. In Bitwarden, replace the value of `GH_RUNNER_PAT` and update the expiry note.
3. Re-run the latest `vm-setup` job on `main`. It passes and prints `unchanged`.
4. Revoke the old PAT in GitHub.
5. Confirm a new run still passes. A runner already online keeps taking jobs during all of this; the PAT is used only by CI and the watcher. An expired PAT makes both the deploy job and the weekly watcher fail with the PAT message.

## Forced re-registration (stale or broken runner)

Use when the runner shows Offline for good, was deleted, or its credentials are suspect.

1. In the repository, Settings, Actions, Runners: delete `gce-e2micro` if it is still listed.
2. On the VM: `sudo docker rm -f gh-runner` and `sudo docker volume rm gh-runner-state`.
3. Re-run `vm-setup` on `main`. CI finds no online runner, fetches a token and `runner.sh` registers a new one.

## Removal (rollback of the runner)

1. Delete `gce-e2micro` in the repository's runner settings.
2. On the VM: `sudo docker rm -f gh-runner`; optionally `sudo docker volume rm gh-runner-state gh-runner-work`; `sudo swapoff /mnt/stateful_partition/swapfile && sudo rm /mnt/stateful_partition/swapfile`; delete the seven firewall rules (`sudo iptables -D ...`, each as listed in plan.md "Firewall rules").
3. `gcloud compute instances remove-metadata <vm> --zone <zone> --project <project> --keys startup-script`.
4. Remove the Bitwarden secrets and revoke the PAT.
5. Revert PR2 so CI stops running the second session and the watcher stops running; until then they re-create or complain about the runner.

## Updating the image or the runner version

1. The weekly `runner-watch` fails at 45 days after the pinned release. Edit `RUNNER_VERSION` and the checksum on the adjacent line in `images/gh-runner/Dockerfile` (the checksum is in the release notes of `actions/runner`; cross-check it with a streamed download and write both in the pull request). Dependabot proposes the base-digest and action bumps weekly; merge those at the same time. GitHub stops serving jobs to a runner more than 63 days behind a release.
2. Merge. The `publish` job prints the new digest.
3. A second pull request edits the image constant in `scripts/vm/runner.sh` and names the previous digest. On merge `vm-setup` waits for an idle worker (up to 4 minutes), replaces the container and removes the old image. The runner keeps its registration through the volume.
4. If the new image fails its isolation or health step, the script restores the previous container and the run fails. Revert the digest in a pull request.

## Using the runner

In the runner repository, write `runs-on: [self-hosted, e2micro]` and set `timeout-minutes` of 20 or less on every job. Use shell steps and JavaScript actions. A `container:` job, a service container or an action that needs the Docker socket fails on purpose. Keep the repository private. The runner is not a sandbox: it runs the code of one private repository with limits, not hostile code from strangers.
