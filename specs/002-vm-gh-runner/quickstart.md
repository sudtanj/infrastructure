# Quickstart: owner setup, live checks, rotation and removal of the VM runner

Nothing here was run. Steps marked "owner" need the owner's accounts. Run the VM commands in an IAP SSH session of your own (`gcloud compute ssh <vm> --zone <zone> --project <project> --tunnel-through-iap`), never from this repository's CI.

## Placeholders

`<project>`, `<zone>`, `<vm>`: the values of the Bitwarden keys `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`. `<owner>/<repo>`: the private runner repository (the value of `GH_RUNNER_REPO`). `<infra-repo>`: this repository. `<digest>`: the 64 hex characters from the image workflow's job summary. Never write the real values in a file, a commit or a pull request.

## One-time setup

1. **PAT (owner).** GitHub, Settings, Developer settings, Fine-grained personal access tokens, Generate new token. Resource owner: your personal account. Repository access: only `<owner>/<repo>`. Repository permissions: Administration, Read and write (Metadata read is added by default). Nothing else. Expiry: 90 days; put the expiry date in the Bitwarden note next to the secret and in a calendar. Copy it once. The PAT can delete the runner repository, flip its visibility and add collaborators, which is why it is short-lived and limited to one repository.
2. **Bitwarden (owner).** Add two secrets: `GH_TOKEN` (the token; the feiyi container reads the same key) and `GH_RUNNER_REPO` (`<owner>/<repo>`). Give the CI machine account read access to both. Do not write either value anywhere else.
3. **VM checks (owner), before the script is written (U1, U2, U3, U4, U15, U-J, U-L).**
   - `command -v docker iptables swapon mkswap fallocate dd flock timeout journalctl` prints every path. Missing `swapon`, `mkswap` or `fallocate` only turns swap off.
   - `sudo iptables -S DOCKER-USER` prints `-N DOCKER-USER` (the chain exists). If it does not, stop: the firewall design needs rework. Add a rule, run `sudo systemctl restart docker`, and check with `sudo iptables -C` that the rule survived (U2b). Note which `iptables` binary Docker uses.
   - U15, the fourteen rules and DNS: add the fourteen rules from plan.md "Firewall rules" (with the three private blocks in dotted form), then run `sudo docker run --rm --dns 169.254.169.254 --dns-search . debian:bookworm-slim getent hosts github.com` (it prints an address), and `sudo docker run --rm debian:bookworm-slim bash -c '(exec 3<>/dev/tcp/169.254.169.254/80) 2>&1'` (it fails at once with "Connection refused"). Delete the test rules afterwards unless you keep them for the real run.
   - U-L, the restart policy: `sudo docker run -d --name t --restart unless-stopped debian:bookworm-slim bash -c 'sleep 15; exit 1'`, wait 60 s and read `sudo docker inspect t --format '{{.RestartCount}}'` (it keeps counting up with no limit), then `sudo docker stop t` and check it stays stopped. `sudo docker rm -f t`.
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
   If one exists, merge the two by hand. The hook holds no secret. Docker may start the runner when `dockerd` starts, before the firewall rules exist; its probe fails closed until they do. The hook installs the rules and then starts it explicitly; without the hook the runner still comes back through its restart policy once the probe passes, but without swap or a rules check. The script starts with `BOOT_REV=<n>`; to check that the pasted copy is current, print the metadata (`gcloud compute instances describe <vm> --zone <zone> --project <project> --format='value(metadata.items)'`), find its `BOOT_REV=` line, and compare the number with `scripts/vm/boot.sh` in the repository. Repeat after every change to `boot.sh` (the file is pasted by hand, so a stale copy is the usual failure).
9. **Move `BWS_ACCESS_TOKEN` into the `vm` environment (owner), before the first live run.** In `<infra-repo>`: Settings, Environments, `vm`. Set Deployment branches to `main` only. Add `BWS_ACCESS_TOKEN` as an environment secret with the same value. Then Settings, Secrets and variables, Actions: delete the repository-level `BWS_ACCESS_TOKEN` and confirm the repository secret list is empty. A repository secret is readable by every workflow in the repository whatever its environment, so until this is done any branch workflow can read the token and with it the GCP key and the PAT. Rotating the token after the move is optional: you are the only collaborator and fork workflows need approval. Optional: add yourself as a required reviewer on `vm` (it pauses unattended pushes but blocks unattended deploys).
10. **`<infra-repo>` settings (owner).** Settings, Actions, General: "Fork pull request workflows from outside collaborators" set to "Require approval for all outside collaborators". No workflow in this repository uses the `self-hosted` label.
11. **Runner repository settings (owner).** In `<owner>/<repo>`: Actions, fork pull request workflows off; forking disabled; default `GITHUB_TOKEN` permissions read-only; allow only SHA-pinned actions; repository stays private. If it is ever made public, delete the runner first.
12. **Budget alert (owner, optional).** A billing budget alert on the project catches a job that uses the egress (open risk R4).
13. **CI helper check (U6, before PR2).** Run this where you have Docker (your laptop is fine), as the same uid the CI job uses: `docker run --rm --user 1001 --entrypoint /usr/local/libexec/dilu/curl docker.io/sudtanj/dilu-runner@sha256:<dilu-runner digest from ci.yml> -sS --proto =https -o /dev/null -w '%{http_code}\n' https://api.github.com/zen`. It prints `200`. If the binary is not runnable by that uid or the path changed (R7), fix the helper's default path or take open question 3. The first `vm-setup` run after PR2 then proves the authenticated calls.
14. **Schedule on, and how to re-enable it (owner).** `ci.yml` gets a weekly `schedule:` trigger. GitHub disables scheduled workflows in a public repository after 60 days without repository activity (U-M). A push to `main` counts as activity and restarts the clock. If the schedule stops (Actions tab, `ci`, a banner "This scheduled workflow is disabled because there hasn't been activity in this repository for at least 60 days"), open the workflow and choose "Enable workflow", then push any change to `main`. Check the schedule each time you rotate the PAT (every 90 days) and when a runner version reminder is due.

## Live checks

Each check names the acceptance criterion it proves.

| ID | Check | Pass when | AC |
|----|-------|-----------|----|
| Q0 | Anonymous pull of the pinned digest from the VM (step 6) | The pull completes with no login | AC-002, AC-016 |
| Q1 | After steps 9 and 13, merge PR2. Read the `vm-setup` log and the runner repository's Settings, Actions, Runners | The job ends `vm-runner: ok`; the runner `gce-e2micro` shows Idle; the job's `online` poll passes; no token, PAT or repository name is in the log; the repository secret list is empty | AC-001, AC-005, AC-028 |
| Q2 | Use "Re-run all jobs" on the latest `main` run, twice (`ci.yml` has no `workflow_dispatch`); then start two re-runs at the same moment to prove the kernel lock | Every `vm-runner:` line says `unchanged`, `register` included, which also shows no token was sent; of two overlapping runs, one prints `vm-runner: busy` and exits 75 | AC-003, AC-018 |
| Q3 | Reboot the VM (`sudo reboot` in your SSH session). After 3 minutes, with the boot hook installed: `docker ps` shows `gh-runner` up, `sudo iptables -S DOCKER-USER` shows the rules, `sudo iptables -t mangle -S FORWARD` shows the `tailscale0` drop, `swapon --show` lists the file, and Settings shows the runner Idle. Without the hook: `docker ps -a` shows `gh-runner` exited, which is expected; the next CI run starts it. Read the boot hook's lines with `journalctl -u google-startup-scripts.service`: the first line `vm-boot: rev N` must equal `BOOT_REV` in `scripts/vm/boot.sh` in the repository, and `runner.sh` prints a warning in its log when they differ | As stated | AC-021, AC-009, AC-026 |
| Q4 | In the runner repository, run a workflow whose shell step writes a 1 GB file into its workspace and into `/tmp`, then run a second one that lists the workspace. On the VM compare `df -h /` before and after | The second job sees an empty workspace; free disk is within 100 MB of before | AC-019 |
| Q5 | Run a workflow with shell steps that print `id -u`, `ls -l /var/run/docker.sock`, `sudo -n true`, `(exec 3<>/dev/tcp/169.254.169.254/80) 2>&1`, `(exec 3<>/dev/tcp/<host bridge address>/22) 2>&1`, `getent hosts github.com`, `free -m`, and `touch /home/runner/bin/x`; add a step that allocates 700 MB | `id -u` is not 0; no socket; `sudo` not found; the metadata and host connects are refused; DNS resolves; the write to the install tree fails; the allocation job is killed, the VM stays reachable and the container stops (start it from the next CI run) | AC-007, AC-020, AC-027 |
| Q5b | On the VM during an idle runner: `docker stats --no-stream gh-runner`, `free -m` and `swapon --show` (the swap file is 2G, listed as `swapfile`, or as `swapfile.new` after a resize until the next boot); again during a job that runs a checkout. Apply the limit rule in research D7 | Container memory at or under 150 MiB idle; host available at or over 250 MiB idle and 100 MiB in a job. Record all numbers in research.md | SC-003 |
| Q6 | PAT rotation (below) | A run passes with the new PAT and fails with a clear PAT message when the old one is revoked | AC-022 |
| Q7 | Forced re-registration (below) | The runner returns to Idle and the old registration is gone | AC-022 |
| Q8 | Removal (below) | The runner is gone from GitHub and the container is gone from the VM | AC-022 |
| Q9 | Run the scheduled path by hand: stop the container (`sudo docker stop gh-runner`), then use "Re-run all jobs" on the latest `main` run of `ci`. Separately, check that the weekly schedule is active: Actions tab, `ci`, the "scheduled" runs list shows a run within the last week and no "This scheduled workflow is disabled" banner. For the version check, read the log of a scheduled run | The re-run starts the container and ends with an online runner (heals); the schedule shows weekly runs; a scheduled run fails with `runner version pin is behind` only when a newer runner release has been out for more than 45 days | AC-023 |
| Q10 | From a throwaway container on the VM (`docker run --rm --dns 169.254.169.254 --dns-search . --entrypoint bash <image>@sha256:<digest> -c '...'`, not the runner), resolve a name, reach `169.254.169.254` on port 80, port 22 on the bridge gateway, a private address in the VPC and a tailnet peer | DNS works, and `sudo docker inspect --format '{{.HostConfig.Dns}}' gh-runner` shows `[169.254.169.254]`; the metadata, gateway and VPC connects are refused at once; the tailnet connect does not succeed, also after `sudo systemctl restart tailscaled` | AC-020, AC-026 |
| Q11 | With the runner idle, kill the listener from the VM: `sudo kill -9 <pid of Runner.Listener from docker top gh-runner>`. Wait a minute, then `docker ps` and `docker inspect gh-runner --format '{{.RestartCount}}'`, and `sudo iptables -S DOCKER-USER` before and after | The container is up again, the restart count is 1, the rules are identical before and after, the runner shows Idle and the next job starts. Then kill it six times in a row (waiting past 10 s each time): after the fifth restart the container stays stopped, and the next `vm-setup` run (or `docker start gh-runner`) starts it | AC-030 |

## Rotation runbook (PAT)

1. Create a new fine-grained PAT as in step 1.
2. In Bitwarden, replace the value of `GH_TOKEN` and update the expiry note.
3. Re-run the latest `vm-setup` job on `main`. It passes and prints `unchanged`. Then run `gcp-vm-run` with `feiyi` ticked so the feiyi container gets the new token too.
4. Revoke the old PAT in GitHub.
5. Confirm a new run still passes. A runner already online keeps taking jobs during all of this; CI and the feiyi container use the PAT. An expired PAT makes both the deploy job and the weekly scheduled run fail with the PAT message.
6. Check that the weekly schedule is still enabled (setup step 14); rotation day is a good reminder.

## Forced re-registration (stale or broken runner)

Use when the runner shows Offline for good, was deleted, or its credentials are suspect.

1. In the repository, Settings, Actions, Runners: delete `gce-e2micro` if it is still listed.
2. On the VM: `sudo docker rm -f gh-runner` and `sudo docker volume rm gh-runner-state`.
3. Re-run `vm-setup` on `main`. CI finds no online runner, fetches a token and `runner.sh` registers a new one.

## Removal (rollback of the runner)

1. Delete `gce-e2micro` in the repository's runner settings.
2. On the VM: `sudo docker rm -f gh-runner`; optionally `sudo docker volume rm gh-runner-state gh-runner-work`; `sudo swapoff /mnt/stateful_partition/swapfile && sudo rm /mnt/stateful_partition/swapfile`; delete the fifteen firewall rules (`sudo iptables -D ...`, with `-t mangle` for rule 15, each as listed in plan.md "Firewall rules").
3. `gcloud compute instances remove-metadata <vm> --zone <zone> --project <project> --keys startup-script`.
4. Remove the Bitwarden secrets and revoke the PAT.
5. Revert PR2 so CI stops running the second session and the weekly schedule stops; until then they re-create or complain about the runner.

## Updating the image or the runner version

1. The scheduled `vm-setup` run (weekly) fails when a runner release newer than the pin has been out for more than 45 days, after it has healed the runner. Edit `RUNNER_VERSION` and the checksum in `images/gh-runner/Dockerfile` (the checksum is in the `ADD` line under `ARG RUNNER_VERSION`) (the checksum is in the release notes of `actions/runner`; cross-check it with a streamed download and write both in the pull request), and bump the base-image digest by hand in the same pull request (Dependabot only proposes action SHA bumps). GitHub stops serving jobs to a runner more than 63 days behind a release.
2. Merge. The `publish` job prints the new digest.
3. A second pull request edits the image constant in `scripts/vm/runner.sh` and names the previous digest. On merge `vm-setup` waits for an idle worker (up to 4 minutes), replaces the container and removes the old image. The runner keeps its registration through the volume.
4. If the new image fails its isolation or health step, the script restores the previous container and the run fails. Revert the digest in a pull request.

## Using the runner

In the runner repository, write `runs-on: [self-hosted, e2micro]` and set `timeout-minutes` of 20 or less on every job. Use shell steps and JavaScript actions. A `container:` job, a service container or an action that needs the Docker socket fails on purpose. Keep the repository private. The runner is not a sandbox: it runs the code of one private repository with limits, not hostile code from strangers.

## When `vm-setup` is red

- `vm-runner: busy running a job` (exit 75): a job was running for more than four minutes when the script needed to stop the runner. Nothing was changed. Re-run the job when the runner is idle.
- `vm-runner: busy` (exit 75): another run holds the lock. Wait for it.
- `vm-runner: isolation failed: ...` or `container not running`: the new container was rolled back to the old one (`restored previous container`) or, when there was none, stopped. Read the named check, fix it, re-run.
- `gh-runner: runner version pin is behind, bump it` (exit 27): the runner was healed first; see "Updating the image or the runner version".
