# infrastructure

sudtanj's infrastructure scripts and CI workflows, MIT licensed.

I built these for my own repositories and needs. You can read, fork and reuse them, but expect
defaults, names and limits chosen for one owner, and no promise of support or stable interfaces.

## How it runs

Every CI job runs inside [`docker.io/sudtanj/dilu-runner`](https://hub.docker.com/r/sudtanj/dilu-runner)
([source](https://github.com/sudtanj/dilu)), pinned by digest. The four jobs in
`docker-images.yml` are an exception: they build Docker images and need a Docker daemon. Job `check` of
`feiyi-versions.yml`, `tailscale-versions.yml`, `honeygain-versions.yml` and `packetstream-versions.yml`, and job `scope` of `ci.yml`, are
the others (they need
`git` and `gh`), and so are jobs `opi-apply`, `honeygain-apply` and `packetstream-apply` of `ci.yml` (they need systemd and Docker). The image has static bash 5.3,
the Bitwarden Secrets Manager CLI `bws`, `dilu-env`, `dilu-gcp-ssh`, `dilu-ssh` and the Tailscale binary
that `dilu-env` runs to join a tailnet, and nothing else: no
coreutils, no package manager, no `curl` or `git`. Scripts here use bash builtins. The `vm-setup`
job (feature `001-ci-vm-iap`) runs `scripts/gcp-vm/setup.sh` on a GCP VM with `dilu-gcp-ssh`, which
does IAP SSH with OS Login without `gcloud` or `ssh`. It runs on `main` only, in the `vm`
environment, through `dilu-env`, with `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE` and `GCP_VM_NAME`
loaded from Bitwarden. It also runs once a week on a schedule. The `test` job checks that the
pinned image contains `dilu-gcp-ssh` and `dilu-ssh`.

### The self-hosted runner (feature `002-vm-gh-runner`)

The VM also runs one GitHub Actions runner for one private repository, in a Docker container with
a 160 MiB memory limit, no capabilities, a read-only root and no Docker socket. A second SSH
session in `vm-setup` streams `scripts/gcp-vm/runner.sh`. Before that session, `scripts/ci/gh-runner-api.sh`
checks that the runner repository is private and is not this one, asks GitHub whether the runner
is online, and fetches a one-hour registration token only when it is not. After the session it
polls until the runner shows `online`. The CI step reads the PAT from Bitwarden and uses it for the
registration calls; the runner gets only the one-hour token, on stdin.

- Bitwarden keys: `GH_TOKEN` (fine-grained PAT with Administration read and write on the
  `GH_RUNNER_REPO` repository, 90 days) and `GH_RUNNER_REPO` (`<owner>/<repo>`). The feiyi container
  holds the same token, so agents there have admin rights on that repository; the owner accepted this
  on 2026-12-29.
- Target it with `runs-on: [self-hosted, e2micro]` and a `timeout-minutes` of 20 or less.
- The runner yields to the feiyi daemon on the same VM: `--cpu-shares 128` loses CPU contention and
  `--oom-score-adj 1000` makes it the first victim of a host OOM. `runner.sh` prints the container's
  memory peak, swap peak and OOM kill count on every run, to tune the 160 MiB cap. The container gets
  160 MiB of RAM and up to 352 MiB of swap in a 2 GiB host swap file. Jobs that spill into swap run
  slower on the standard persistent disk, and the runner keeps the lowest OOM and CPU priority.
  `swap peak` prints `unknown` on kernels older than 6.5, which have no `memory.swap.peak`.
- The runner is not a sandbox. It serves one private repository and limits what a job reaches
  (no metadata server, no VPC, no host SSH); it does not stop a kernel escape.
- The image comes from `docker-images/gh-runner/` and is published to Docker Hub by `docker-images.yml` from
  `main`. `runner.sh` pins it by digest. To bump it, merge the image change, read the digest from
  the `publish` summary, then change the one image line in `runner.sh` in a second pull request.
- The weekly run restarts a stopped runner and re-registers a deleted one. It then fails when a
  runner release newer than the pin has been out for more than 45 days: bump `RUNNER_VERSION` and
  its checksum in the Dockerfile. GitHub disables scheduled workflows after 60 days without
  activity in a public repository; a push to `main` re-enables it.
- One-time owner steps (PAT, Bitwarden, the `vm` environment, the public package, the boot hook)
  are in `specs/002-vm-gh-runner/quickstart.md`.

### The feiyi image (feature `007-feiyi-image`)

`docker-images/feiyi/` builds `sudtanj/feiyi` (the feiyi daemon with the Claude Code and Codex CLIs, amd64
only) from pinned versions. `versions.env` holds the five pins: the Claude Code and Codex versions and hashes
and the hash of the feiyi binary. The Dockerfile checks every download against its hash. `tags` lists the
extra tags `publish` pushes next to `sha-<12>`: `latest`, `claude-<v>-codex-<v>` and `feiyi-<12 hex>`. They
move only while the pushed commit is still the head of `main`.

`feiyi-versions.yml` runs once a day and by hand, from `main`, with `GITHUB_TOKEN` only:

1. The backstop (`scripts/ci/feiyi-backstop.sh`) asks Docker Hub for the readable and `feiyi-` tags, checks that `latest` has the same digest as the readable tag, and
   dispatches the publish when one is missing. A merge made with `GITHUB_TOKEN` starts no push run, so this is
   how a merged bump reaches Docker Hub, within a day.
2. The resolver (`feiyi-resolve.sh`) picks the newest Claude Code (signed manifest) and Codex (release API
   digest) that is at least 72 hours old, and the current feiyi binary (no cooldown: the release asset is rolling) after cross-checking its hash. It never
   downgrades. A failing source keeps its pin and turns the run red; the others still move.
3. The proposer (`feiyi-propose.sh`) pushes `bot/feiyi-versions`, opens one pull request assigned to the owner,
   dispatches `ci.yml` and `docker-images.yml` on the branch so `test`, `build` and `scope` report on its head,
   and enables squash auto-merge when `FEIYI_AUTOMERGE` is `true` and the `main` ruleset requires those three
   checks from GitHub Actions. The `scope` job fails a bump that changes anything but the two pin files.

Every external tool sits in `scripts/ci/feiyi-io.sh`; the tests stub it. Those wrappers run only on the hosted
runner, so the first manual run is their live proof.

Owner steps, in order (details in `specs/007-feiyi-image/quickstart.md`): prove the auto-merge mechanism in a
scratch repository; settings for Actions (allow pull request creation, read-only default token, approval for
outside collaborators); merge; run the checker once by hand with `FEIYI_AUTOMERGE` unset; make `test`, `build`
and `scope` required checks; enable "Allow auto-merge"; only then set the variable `FEIYI_AUTOMERGE` to `true`.
Until then the checker opens bump pull requests and runs their checks, and you merge by hand.

Runbook:

- Pause with `gh workflow disable feiyi-versions.yml`, resume with `gh workflow enable feiyi-versions.yml`.
  GitHub disables scheduled workflows after 60 idle days: monthly, look for `disabled_inactivity` in
  `gh workflow list --all`.
- The run is red every day while the pins on `main` have no published image, so once or twice after a bump
  merges. Red twice in a row with a missing tag means the publish failed: read the last `docker images` run on
  `main`, fix it, and start it by hand with image `feiyi`.
- A bump pull request that never merges leaves the backstop red daily: merge or close it.
- A red bump pull request: read `build`, `test` or `scope`. A Claude Code or Codex version that fails the smoke
  test waits for the next release; a feiyi hash mismatch heals on the next run.
- To roll an image back, revert the `versions.env` and `tags` change.

CI holds one secret, `BWS_ACCESS_TOKEN`, a Bitwarden machine-account token. A step that needs
secrets runs through `dilu-env`, which loads the keys listed in `DILU_KEYS` from Bitwarden,
masks their values in the log, and keeps the token away from your command:

```yaml
jobs:
  deploy:
    runs-on: ubuntu-24.04
    container:
      image: docker.io/sudtanj/dilu-runner@sha256:e742e08e8baf4bdfe90301ea0175866d787128ca4b8e326ba1e78e3c3e4ced5f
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

### The Tailscale image (feature `022-opi-tailscale`)

`docker-images/tailscale/` builds `sudtanj/tailscale` from Tailscale source for `linux/amd64` and
`linux/arm64`. A `platforms` file in an image folder adds arm64: `docker-images.yml` cross-compiles it on the
amd64 runner, pushes `sha-<commit>-amd64` and `sha-<commit>-arm64`, and joins the two by digest into
`sha-<commit>`, the version tag and `current`. A version tag never points at one platform, and `current`
moves only while the built commit is the head of `main`. The index carries the version as an annotation, so
`publish` rewrites the two pushed manifests as OCI with the runner's `skopeo`. Each publish writes the
manifest digest to the run artifact `tailscale-digest`. Details in `docker-images/tailscale/README.md`.

`scripts/opi/tailscale.sh` deploys that image on the Orange Pi and rolls itself back unless confirmed within five
minutes. The `opi-tailscale` workflow, below, runs it on the Pi. The `opi-apply` job runs its `apply` on a
throwaway CI runner against a local control server.

If a rollback fails, the script records `rollback-failed` and refuses further changes. When the failed change was
to the container or the host service, the Pi tries the rollback again on every boot. After you have repaired the
Pi by hand, remove the directory `/var/lib/tailscale-docker/change` on it. That clears the record and stops the
retries. The directory holds the saved node state, so remove it only once the Pi is back on your tailnet.

No version is committed. Before each build `docker-images/tailscale/upstream.sh` resolves the latest stable
release (even minor, never below the one of `current`), the newest Go patch and the two base image digests.
`tailscale-versions.yml` runs once a day and by hand, from `main`, with `GITHUB_TOKEN` only
(`scripts/ci/image-update.sh tailscale`). It runs the same resolver and starts `docker-images.yml` when the
result differs from the label on `current`, or there is no `current`. It writes nothing to git.

### The Honeygain image (feature `023-opi-honeygain`)

`docker-images/honeygain/` repackages the official Honeygain client on distroless as `sudtanj/honeygain`, for
`linux/amd64` and `linux/arm64`, tagged with the client version, `current` and `sha-<commit>`, with no `latest`.
`docker-images.yml` handles it this way:

- `build` builds and tests the other images and skips `honeygain`.
- `build-honeygain` builds and starts the closed binary, with QEMU for arm64. It holds no secret and uploads its
  own artifact.
- `publish` takes from each artifact only its own image names, pushes both and writes the `honeygain-digest` and
  `tailscale-digest` records.

An image folder sets its unpacked size cap in `max-unpacked`; without the file the cap is 22,000,000 bytes.
If one push fails, no image in that run gets its version tag.

No version is committed. `docker-images/honeygain/upstream.sh` resolves the highest upstream version and the base
image digests before each build, and `honeygain-versions.yml` runs it once a day, like the Tailscale check. A new
version is built without review. For both images `publish` leaves `current` alone when it already names a newer
version. Details in `docker-images/honeygain/README.md`.

`scripts/opi/honeygain.sh` deploys that image on the Orange Pi and rolls itself back unless confirmed within five
minutes. `scripts/opi/earn-net.sh`, sent ahead of it, holds the `earn-net` network and the nftables lock that keeps
its containers away from the Pi, the home network, the tailnet and each other. The `opi-honeygain` workflow, below,
runs the pair on the Pi. CI runs it for real in job `honeygain-apply` of `ci.yml`, against a stand-in image.
Each script has a golden copy in
`tests/golden/`, and a change needs both.

### The PacketStream image (feature `024-opi-packetstream`)

`docker-images/packetstream/` puts the client that PacketStream's signed catalog lists on distroless as
`sudtanj/packetstream`, for `linux/amd64` and `linux/arm64`, with the same tags as the Honeygain image.
`build-packetstream` runs `test.sh`, resolves, downloads, builds and starts the closed binary with no network. It
holds no secret and uploads its own artifact. `build` skips `packetstream`. `publish` runs the resolver again,
compares the client and configuration of both images with its result without running them, and writes the
`packetstream-digest` record. `current` stays where it is when it has a higher catalog `sequence`. Details in
`docker-images/packetstream/README.md`.

No version is committed. `packetstream-versions.yml` runs the resolver once a day and starts a build when its
result differs from `current`. It also ends red, after starting the build, when the last completed PacketStream
build failed.

### Run VM scripts by hand (features `008-vm-run` and `009-gcp-vm-init`)

The `gcp-vm-run` workflow runs chosen scripts from `scripts/gcp-vm/` without a push. It does not run `setup.sh`.
Three scripts exist: `tailscale.sh` joins the VM to the tailnet, `feiyi.sh` runs the feiyi daemon in Docker,
and `runner.sh` registers or repairs the self-hosted runner.

The feiyi script needs `CODEX_API_KEY`, `GH_TOKEN` and `PASEO_PASSWORD` in Bitwarden. The other 14 feiyi keys are marked `?` in `DILU_KEYS` and may be missing there: `dilu-env` skips them and the script treats them as unset.

1. Open Actions, pick `gcp-vm-run`, click Run workflow.
2. Keep the ref on `main`. Any other ref shows a skipped job and loads no secret.
3. Tick the scripts to run: `tailscale`, `feiyi`, `runner`. Ticking nothing fails the `Select scripts` step
   before any secret loads.

Ticked scripts run in the order of the checkboxes (`tailscale`, `feiyi`, `runner`) and stop at the first
failure. Dispatch each script alone the first time, then all three. Anyone with write access can dispatch.
The job shares the `vm-setup` concurrency group, and GitHub keeps one pending run per group. A dispatch can
replace a pending push run, and the reverse. Do not dispatch while a deploy is pending. After any dispatch,
check that `vm-setup` has run since the last push to `main`. The first push run after a feiyi-first deploy
restarts the runner once, because the `vm-setup` firewall rebuild puts the runner chain back at the top.

After a VM reboot, run `tailscale` and `feiyi` again. The port 6768 firewall rules are lost at reboot. Until
`feiyi` runs again, the feiyi container (Docker restarts it by itself) answers on every network interface and
only its password protects it. The GCP VPC ingress rules still block traffic from outside, so the exposure is
limited to the VPC.

To add a script, edit five places in `.github/workflows/gcp-vm-run.yml`:

- an input under `workflow_dispatch`, boolean with default false, named in lowercase letters (`foo` runs `scripts/gcp-vm/foo.sh`), and the same input under `workflow_call`;
- a job-level `RUN_FOO: ${{ inputs.foo }}` line;
- a `|| $RUN_FOO == true` term in the `Select scripts` check;
- an `if [[ $RUN_FOO == true ]]; then ... fi` block in `Run the VM scripts`.

Add the script's Bitwarden key names to `DILU_KEYS` in the same file as well. `tests/repo.sh` keeps the
five places and the key list in step. Review each new script: it runs as root on the VM.

A run loads only the keys of the scripts you tick, so a missing key of an unticked script cannot fail it.
Bitwarden keys, names only, by script:

- always, for the SSH step: `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`.
- `runner.sh`: `GH_TOKEN`, `GH_RUNNER_REPO`.
- `tailscale.sh`: `TAILSCALE_OAUTH_CLIENT_SECRET`, `TAILSCALE_TAGS`.
- `feiyi.sh`: `CODEX_BASE_URL`, `CODEX_API_KEY`, `CODEX_MODEL`, `GH_TOKEN`, `GH_USERNAME`, `GH_EMAIL`,
  `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_BASE_URL`, `ANTHROPIC_MODEL`,
  `CLAUDE_CODE_OAUTH_TOKEN`, `PASEO_PASSWORD` (required), `PASEO_APP_BASE_URL`, `PASEO_ZILONG_MCP_URL`,
  `FEIYI_BACKUP_TURSO_URL`, `FEIYI_BACKUP_TURSO_TOKEN`, `FEIYI_BACKUP_PASSPHRASE`.

Step output goes to Grafana Cloud Loki, labelled with the run id. The Actions page shows only the exit status.
Each script also keeps a log on the VM.

### Weekly Tailscale update (feature `010-tailscale-auto-update`)

The `gcp-vm-tailscale-update` workflow runs `tailscale.sh` every Sunday at 03:17 WIB (`17 20 * * 6`, Saturday
20:17 UTC). It calls `gcp-vm-run` as a reusable workflow with only `tailscale` ticked, so it loads the four GCP
keys and the two Tailscale keys and nothing else. It shares the `vm-setup` concurrency group: a scheduled run
waits behind a deploy and never runs beside one. The weekly run changes nothing on a VM that is already on the
latest version: it reads the version, prints `update skipped: already latest` and exits, with no restart, no
unit, sysctl or DNS write, and no `tailscale set` or `tailscale up`. If it cannot read the latest version it
skips and exits 0. A manual `gcp-vm-run` with `tailscale` ticked still converges in full. To run the weekly
check now, open Actions, pick `gcp-vm-tailscale-update`, click Run workflow on `main`.

The caller sets `secrets: inherit` so the called job can read `BWS_ACCESS_TOKEN`. The `vm` environment has
its own copy, and a repository-level copy also exists (`opi-health` uses it).

- A failed scheduled run emails the person who last changed the cron line. That email is the alert; there is no other.
- The `vm-setup` group holds one running and one pending job. If a second job queues while the Sunday run is
  pending, GitHub cancels the Sunday run and that week is skipped. The next week's run catches up.
- Dispatching it from a branch other than `main` skips the VM job and shows green without doing anything.
- GitHub disables scheduled workflows in a public repository after 60 days without repository activity. A commit
  only prevents that. Once disabled, open the Actions tab and enable the workflow again.

Memory budget on the 1 GB VM (about 950 MiB usable):

| Tenant | Memory cap | Swap ceiling | CPU | OOM score adjust |
|--------|-----------|--------------|-----|------------------|
| feiyi | 640m (reservation 512m) | 640m plus zram up to 512m | shares 1024, `--cpus 1.75` | -500 |
| runner | 160m | 512m total (352m of swap) | shares 128, `--cpus 1` | 1000 |
| tailscaled | `MemoryMax=80M` | none set | `CPUQuota=20%` | -900 |
| dockerd, containerd, sshd | none | none | none | -900 |
| COS base | not capped | | | 200 to 300 MiB, estimated |

The caps total 880 MiB and the base adds 200 to 300 MiB, so the VM is oversubscribed on purpose and holds
only through swap. A full 512 MiB zram holds about 170 MiB of real memory. Under pressure the likely failure
is a swap storm that stalls `sshd` and `dockerd`, not a clean OOM kill. The kernel clamps the OOM scores, so
the only ordering it applies is that the runner dies first.

Accepted risks:

- A hard reset loses the state the scripts keep in `/etc` and `/run`: Tailscale, zram, the OOM values and the
  port firewall stay gone until the next run. feiyi comes back through its Docker restart policy.
- The VM is a Tailscale exit node and accepts routes. A VPC guard limits what that reaches.
- feiyi runs on the host network and pulls `sudtanj/feiyi:latest`, so a bad image reaches the VM on the next run.

Owner steps, in order: add the new Bitwarden keys; run the proofs in `specs/009-gcp-vm-init/quickstart.md`
before the merge; merge; dispatch `tailscale`, then `feiyi`, then all three.

The owner sets these in the repository settings; the tests cannot read them:

- Environment `vm`: deployment branches limited to exactly `main`, with `BWS_ACCESS_TOKEN` as its only secret.
- One repository-level Actions secret, `BWS_ACCESS_TOKEN`, which `opi-health`, `opi-tailscale`, `opi-honeygain` and `opi-packetstream` read.
- Ruleset on `main`: pull request required, `test` check required, no bypass, no force push or deletion.
- `GH_TOKEN` has Administration read and write on the `GH_RUNNER_REPO` repository. The service account has IAP SSH rights only.

### Orange Pi health check (feature `021-opi-tailnet-test`)

The `opi-health` workflow joins your tailnet from `dilu-runner`, logs in to an Orange Pi with `dilu-ssh`
(password; the host key pin is optional) and runs `scripts/opi/health.sh` there. The script reads only. The job prints
these lines and drops everything else the device sends:

| Field | Content |
|---|---|
| `kernel` | system, release, machine |
| `uptime` | whole seconds |
| `disk` | root filesystem percent used and MiB free |
| `memory` | total and available MiB |
| `containers` | running and total |
| `tailscale` | backend state, online yes or no |

`unavailable` in `containers` or `tailscale` means unknown, not healthy, and the run can still be green.
The other four fields are required.

To run it:

1. Open Actions, pick `opi-health`, keep the ref on `main`, tick `probe` the first time, and start it. `probe` logs in and runs `true`.
2. Check that the console shows `dilu-env: output goes to Grafana Loki only` and no `opi-health:` line.
3. Run it again without `probe`. Read the fields in Grafana Loki, filtering by the run id the console prints.

A failed check, a missing field or a `dilu-ssh` failure ends the step with 1 and prints
`opi-health: dilu-ssh exited N` when the login or script failed. A `probe` run exits with the `dilu-ssh`
status itself. `N` is 124 (the script passed 60 s), 137 (`timeout` killed it), 127 (no `timeout` on the Pi), 128+N (a signal) or `dilu-ssh`'s 200 to 207: 200 usage, 201 password
refused, 202 host key differs from the pin (only when one is set), 203 could not connect or the connection did not go through `tailscale0`, 204 SSH handshake or exec, 205 no
status, 206 connection lost, 207 bug. Exits 64 to 70 come from `dilu-env` (69: the tailnet join or the Loki push failed).

**Owner setup**, before the first run, together with the owner setup in the
[dilu README](https://github.com/sudtanj/dilu#owner-setup):

1. Tailscale: save the current policy first, since restoring it is the rollback. Add `tag:ci` to `tagOwners`
   and to the existing OAuth client, which needs the `auth_keys` write scope. Add explicit grants and
   policy `tests` before you remove or narrow any rule whose source is `*`. Grant `tag:ci` the Pi's tailnet
   IP on `tcp:22` and nothing wider. Keep a grant and a test for any other runner that reaches the Pi over
   SSH. Keep Tailnet Lock off.
2. Pi: use a dedicated non-root account with a distinctive name (`dilu-env` masks values of 4 characters or
   more) and a long password used nowhere else. Set `PasswordAuthentication yes` in `sshd`. Turn Tailscale
   SSH off, or run `sshd` on another port and grant that port. Give the account no Docker access, which
   equals root; `containers` then reads `unavailable`. To pin the host key (optional), run
   `cat /etc/ssh/ssh_host_ed25519_key.pub` on the Pi and store that one line as `OPI_SSH_HOST_KEY`. Without it,
   the job relies on the tailnet's WireGuard peer identity to authenticate the Pi, and accepts only a Tailscale
   address outside `100.100.100.0/24` (owner decision 2026-12-31). Check `uname -r` against the `kernel` pattern in the
   script. If you turn off node key expiry for the Pi, delete it under Machines when it is lost, sold or
   reinstalled.
3. Bitwarden: the account behind `BWS_ACCESS_TOKEN` reads `OPI_TAILSCALE_IP`, `OPI_SSH_USER`,
   `OPI_SSH_PASSWORD`, optionally `OPI_TS_IP`, `OPI_SSH_HOST_KEY` and `OPI_SSH_PORT` (default 22),
   `TAILSCALE_OAUTH_CLIENT_SECRET` and the three `DILU_LOKI_` keys.
   The job connects to `OPI_TS_IP`, the tailnet IP the Pi is pinned to, and uses `OPI_TAILSCALE_IP` only when
   `OPI_TS_IP` is absent, since that one may be a MagicDNS name or a LAN IP.
4. GitHub: store that account's token as the repository secret `BWS_ACCESS_TOKEN`. The job runs from `main`
   only and needs no approval. Any workflow that can read
   `BWS_ACCESS_TOKEN` can read the Pi credentials; the owner accepted this on 2026-12-31. Limit the
   `docker-hub` environment to `main`.
5. Before the first run, check in Bitwarden that the account can read `DILU_LOKI_URL`,
   `DILU_LOKI_USER` and `DILU_LOKI_TOKEN`. If it cannot, the fields are printed in the public console.

To change the workflow or the script, change the file and its golden copy (`tests/golden/opi-health.yml`,
`tests/golden/health.sh`) in one pull request. `tests/repo.sh` fails when a pair differs.

**Revoking access.** A holder of the OAuth secret can create reusable, non-ephemeral keys for every tag the
client holds, and those keys can outlive the secret. Remove `tag:ci` from the OAuth client, revoke every
auth key it created for `tag:ci`, remove all `tag:ci` devices and rotate `BWS_ACCESS_TOKEN`. If
the secret leaked, rotate the client secret and update `TAILSCALE_OAUTH_CLIENT_SECRET` in Bitwarden; the VM
reads it only on its next fresh login.

**Rollback.**

- To stop the check, disable `opi-health`, then revoke the read access to the `OPI_` keys. Keep the OAuth
  secret, which the VM uses.
- To pin an image older than the first one with the tailnet join, delete
  `.github/workflows/opi-health.yml` and remove the `dilu-ssh` check from `ci.yml` in the same commit. An
  older image ignores `DILU_TAILNET`, hands the OAuth secret to the step and has no `dilu-ssh`.
- For a fault in a newer image, pin the previous digest everywhere, including the workflow and its golden
  copy.

**Risks.**

- Any pull request from this repository can use `BWS_ACCESS_TOKEN`, join as `tag:ci` and log in to the Pi.
  Any workflow that can read `BWS_ACCESS_TOKEN` can read the Pi credentials; the owner accepted this on 2026-12-31.
- The OAuth client can create devices with every tag it holds, including the VM's, so a leak reaches as far
  as those tags do.
- The job runs as root to get TUN mode.
- The tests compare text. A branch can edit the workflow, the script, their golden copies and the guard
  together, so review is the control.
- Password SSH gives CI whatever the account can do. Only the script is read-only.
- The GCP jobs share the image digest, so a fault in a new image breaks them too.
- A public run history shows when the check ran and whether it passed.
- A one-word lowercase host name used as a kernel release suffix passes the `kernel` pattern.

### Orange Pi Tailscale deploy (feature `022-opi-tailscale`)

The `opi-tailscale` workflow runs `scripts/opi/tailscale.sh` on the Pi. It moves the Pi to the image that
`docker.io/sudtanj/tailscale:current` names: the job resolves it to a version and digest once, before it
contacts the Pi, and prints both. **Do not dispatch it, in either mode, until the owner says so.**

Only the repository owner can start it, from `main`, with one input:

- `check` (default) changes nothing. It prints whether `apply` would pass, what it would change, and both versions.
- `apply` changes the image, or takes over from a host `tailscaled`, then the tags and routes, then the IP when
  `OPI_TS_IP` is set. The job confirms each step over a new SSH connection. A step nobody confirms within five
  minutes rolls back on the Pi.

The job finds the Pi through the Tailscale API: exactly one device with the hostname `OPI_TS_HOSTNAME` and at
least one tag from `OPI_TS_TAGS`, or with every one of those tags when the hostname key is unset. A hostname
alone is not enough, because any device on the tailnet can claim it. The device must be authorized and its key
unexpired. If the Pi comes back as another node after `apply`, the job asks it for its node ID and this run's
change ID before it goes on. That question takes one SSH connection, so the `sudo` password reaches that device
before the job has confirmed it. The owner accepts that risk. The job leaves change IDs out of its public log, so a
node posing as the Pi cannot read one there and pass the check.

**Before the first run:**

1. Bitwarden keys: `TAILSCALE_OAUTH_CLIENT_SECRET`, `OPI_TS_TAGS`, `OPI_SSH_USER`, `OPI_SSH_PASSWORD`, and as
   needed `OPI_TS_IP`, `OPI_TS_ROUTES`, `OPI_TS_HOSTNAME`, `OPI_TS_TAILSCALED_EXTRA_ARGS`, `OPI_TS_EXIT_NODE`,
   `OPI_TS_PORT`, `OPI_SSH_PORT` and `OPI_SSH_HOST_KEY`.
2. Give the OAuth client the `auth_keys`, `devices:core` and `devices:routes` scopes, owning `tag:ci` and the
   Pi's tags. Tag the Pi with one of `OPI_TS_TAGS` (all of them if you leave `OPI_TS_HOSTNAME` unset) before
   the first run. The job cannot find an untagged Pi.
3. Keep the tailnet ACL for `tag:ci` narrow: port 22 on the Pi and nothing else.
4. Limit password SSH on the Pi to Tailscale sources. In `sshd_config`, set `PasswordAuthentication no`, then
   add this block at the end:

   ```
   Match Address 100.64.0.0/10,fd7a:115c:a1e0::/48
       PasswordAuthentication yes
   ```

5. Have console or LAN access to the Pi ready.

**Who else can reach the Pi.** Anyone who can push a branch to this repository can add a workflow that reads
`BWS_ACCESS_TOKEN`. That gives them `sudo` on the Pi and the OAuth client, which can edit devices and routes.
The `main` and owner guards stop mistakes and bot tokens. They do not stop that person.

**Restore by console or LAN**, when a run ends with `state rollback-failed` or the Pi is off the tailnet:

1. Try the rollback again: `sudo bash /var/lib/tailscale-docker/run.sh rollback`. The Pi repeats it on each
   boot when the failed change was to the image.
2. If it fails, read `/var/lib/tailscale-docker/change/prev`. `was_host=1` means a host `tailscaled` ran
   before, `was_ctr=1` a container.
3. Stop the new container: `sudo docker stop tailscale`.
4. In `/var/lib/tailscale-docker`, copy `change/tailscaled.state.prev` over `state/tailscaled.state` when
   `had_state=1`, and `change/tailscaled.json.prev` over `tailscaled.json` when `had_json=1`.
5. For a host service: `sudo docker rm tailscale`, then `sudo systemctl unmask tailscaled` and
   `sudo systemctl enable --now tailscaled`. For a container: if `tailscale-previous` exists,
   `sudo docker rm tailscale` and `sudo docker rename tailscale-previous tailscale`, then
   `sudo docker start tailscale`.
6. After a failed tag, route or address change, set the old values in the Tailscale admin console.
7. Once the Pi is back on your tailnet, remove `/var/lib/tailscale-docker/change`.

**Roll back a bad release.** First disable the `tailscale-versions` workflow, and do not merge changes under
`docker-images/tailscale/` until upstream is fixed, because a publish moves `current` again. Then move the tag
back with your own Docker Hub login, with the old digest from an earlier run log, and run `apply`:

```bash
docker buildx imagetools create -t docker.io/sudtanj/tailscale:current docker.io/sudtanj/tailscale@<old digest>
```

The script accepts an older version only when it is the digest confirmed before the current one.

To change the workflow or the script, change the file and its golden copy (`tests/golden/opi-tailscale.yml`,
`tests/golden/tailscale.sh`) in one pull request.

### Orange Pi Honeygain deploy (feature `023-opi-honeygain`)

The `opi-honeygain` workflow sends `scripts/opi/earn-net.sh` and `scripts/opi/honeygain.sh` to the Pi. It deploys
the image that `docker.io/sudtanj/honeygain:current` names: the job resolves it to a version and digest once,
before it contacts the Pi, and prints both. Nobody reviews an upstream release before your next `apply` runs it.
**Do not dispatch it, in any mode, until the owner says so.**

Only the repository owner can start it, from `main`, with one input:

- `check` (default) changes nothing and sends no Honeygain value. It prints whether `apply` would pass, what it
  would change, both versions, memory and CPU use, and a `health` line. It does not compare the account or device
  name with what runs.
- `rollback` undoes a change that is not confirmed and retries a failed rollback. Otherwise it changes no container.
  It prints the state and a `health` line.
- `apply` installs, replaces or repairs the container, or takes over the one from `infrastructure-tools`. Every
  change, repair included, starts a new container with a new random device name suffix. The job
  confirms over a new SSH connection. A change nobody confirms within five minutes rolls back on the Pi. **After a
  confirmed takeover there is no automatic way back to the `infrastructure-tools` deployment.**

The job finds the Pi the way `opi-tailscale` does, from `OPI_TS_TAGS` and `OPI_TS_HOSTNAME`, and
shares its concurrency group with the other Pi workflows.

**Before the first run:**

1. Bitwarden keys: `HONEYGAIN_EMAIL`, `HONEYGAIN_PASSWORD` and, if you want a name other than the Pi's host name,
   `HONEYGAIN_DEVICE` (up to 56 letters, digits, `.`, `_` or `-`; each new container adds a random suffix). The
   keys for the Pi are the ones `opi-tailscale` uses. Set `OPI_SSH_HOST_KEY`: `apply` carries your Honeygain
   password. Use a password that only this account has, because any local user on the Pi can read it in the
   process list.
2. Confirm that agent tokens cannot dispatch workflows or push branches that change them.
3. In `infrastructure-tools`, stop the weekly rebuild of `sudtanj/honeygain`, and remove or exclude
   `init-honeygain` from its Orange Pi script runner, which defaults to it. If it runs after an `apply`, it
   replaces the container and puts back weaker network rules.
4. Turn off router WAN administration and NAT hairpin, and review your port forwards.
5. Have console or LAN access to the Pi ready.

**After a change to `scripts/opi/`.** Run `apply` once after merging the shared earn-app code (specs/024). `check`
reports `repair` or `replace` until you do, because the lock and the `run.sh` on the Pi are older than the scripts.

**After a run.** Run `check` 10 minutes, one day and seven days after the first `apply`, and again after each later
`apply`. Read the `health` line and open the Honeygain dashboard: the first `apply` should show one new active
device within 30 minutes. No job logs in to Honeygain, so the dashboard is your only proof that a new version
connects. No scheduled job contacts the Pi.

**Restore by console or LAN**, when a run ends with `state rollback-failed` or the Pi is off the tailnet:

1. If the Pi is on the tailnet, run the `opi-honeygain` workflow with mode `rollback`. The run is green when the
   state is `rolled-back`, `confirmed` or `idle`. Otherwise, try the rollback on the Pi:
   `sudo bash /var/lib/honeygain-deploy/change/run.sh rollback`.
2. If it fails, stop the traffic with `sudo systemctl stop opi-honeygain` and `sudo docker stop honeygain`, then
   read `/var/lib/honeygain-deploy/change/prev`. `had` says what ran before: `none`, `own` (this script),
   `restored` or `old` (`infrastructure-tools`, the last two after a takeover).
3. For `none`, follow the removal steps below.
4. Otherwise, if `honeygain-previous` exists, run `sudo docker rm honeygain` and
   `sudo docker rename honeygain-previous honeygain`.
5. Load the network lock: `sudo bash /var/lib/opi-earn/lock.sh load`. If it fails, leave the container stopped.
6. Note the `old_id`, `old_dns` and `enabled` values in `prev`. For `own` and `restored`, copy the saved files in
   `/var/lib/honeygain-deploy/change` back: `run.sh.prev` and `mode.prev` to `/var/lib/honeygain-deploy`,
   `lock.sh.prev` and `lock.nft.prev` to `/var/lib/opi-earn`, and `unit.prev` to
   `/etc/systemd/system/opi-honeygain.service`, each without `.prev`. For `old`, write `restored <old_dns>` to
   `/var/lib/honeygain-deploy/mode`. In every case, write the `old_id` value to
   `/var/lib/honeygain-deploy/container.id`.
7. For `restored` and `old`, run `sudo /usr/local/sbin/honeygain-dns-lock` if that file exists.
8. Remove `/var/lib/honeygain-deploy/change`. The supervisor refuses to start while it says `rollback-failed`.
9. Load the lock again, run `sudo systemctl daemon-reload`, then `sudo systemctl enable --now opi-honeygain`.
   For `own` and `restored` with `enabled=0`, skip the enable: the old setup was not running either. The
   supervisor starts the container; do not start it by hand, since its restart policy stays `no`.

**Remove it**, by hand on the Pi:

1. `sudo systemctl disable --now opi-honeygain opi-honeygain-rollback.timer opi-honeygain-boot`, then
   `sudo systemctl stop opi-honeygain-change opi-honeygain-rollback`.
2. `sudo docker rm -f honeygain honeygain-previous honeygain-next`.
3. Only if no other app uses the shared network: `sudo systemctl disable --now opi-earn-lock`,
   `sudo nft delete table inet opi_earn`, `sudo docker network rm earn-net honeygain-net`, then delete
   `/var/lib/opi-earn` and `/etc/systemd/system/opi-earn-lock.service`.
4. Delete `/etc/systemd/system/opi-honeygain*` and `/var/lib/honeygain-deploy`, then run
   `sudo systemctl daemon-reload`.

In the repository, revert the feature's pull requests in reverse order.

**Roll back a bad release.** Disable the `honeygain-versions` workflow, move the tag back with your own Docker Hub
login, with the old digest from an earlier run log, and run `apply`:

```bash
docker buildx imagetools create -t docker.io/sudtanj/honeygain:current docker.io/sudtanj/honeygain@<old digest>
```

**Who else can reach the Pi** under `opi-tailscale` above applies here too: anyone who can push a
branch can read `BWS_ACCESS_TOKEN`, which now also reaches your Honeygain password.

To change the workflow or a script, change the file and its golden copy (`tests/golden/opi-honeygain.yml`,
`tests/golden/honeygain.sh`, `tests/golden/earn-net.sh`) in one pull request.

### Orange Pi PacketStream deploy (feature `024-opi-packetstream`)

The `opi-packetstream` workflow sends `scripts/opi/earn-net.sh`, `scripts/opi/honeygain.sh` and
`scripts/opi/packetstream.sh` to the Pi. `honeygain.sh` holds the change, confirm and rollback code for both apps.
The job resolves `docker.io/sudtanj/packetstream:current` to a version and digest once, before it contacts the Pi.
PacketStream relays strangers' traffic from your home address, and nobody reviews a release before your next
`apply` runs it. **Do not dispatch it, in any mode, until the owner says so.**

Only the repository owner can start it, from `main`, with two inputs:

- `mode`: `check` (default) changes nothing and sends no PacketStream value. It prints whether `apply` would pass,
  what it would change, both versions, memory, peak memory and CPU use, and a `health` line. It does not compare
  the CID or the device name with what runs. `apply` installs, replaces or repairs the container, or takes over
  the `infrastructure-tools` one. Every change, repair included, starts a new container with a new random device
  name suffix. A change nobody confirms within five minutes rolls back on the Pi. **After a confirmed takeover
  there is no automatic way back.**
- `digest`: empty for `current`, or `sha256:` and 64 hex characters to deploy an earlier image. Take it from the
  summary of the run that published it, or from the version tag on Docker Hub. The `sha-<12>` tags move with each
  daily rebuild.

**Before the first run:**

1. Bitwarden keys: `PACKETSTREAM_CID` and, if you want a name other than the Pi's host name,
   `PACKETSTREAM_DEVICE` (up to 56 letters, digits, `.`, `_` or `-`). The keys for the Pi are the ones
   `opi-tailscale` uses. Root on the Pi can read the CID with `docker inspect`.
2. Stop using `init-packetstream.sh` of `infrastructure-tools`, and its PacketStream publish. It replaces the
   container and drops the network lock.
3. `apply` refuses a `packetstream/psclient` container. Remove it by its name, for example
   `sudo docker rm -f psclient`.
4. Have console or LAN access to the Pi ready.

**After a run.** Actions shows only the exit status. Read the `opi-packetstream:` lines in Grafana Loki by run ID,
and treat missing lines or exit 69 as an unknown result. Open the PacketStream dashboard within 30 minutes of the
first `apply`: it is the only proof that the client connects. Run `check` after each `apply`, and on days 1 and 7
after the first one: memory and peak memory should stay under 96 MiB with no OOM kill. Look at the date of the
last `packetstream-versions` run then too. The first PacketStream change also updates the shared lock script, so a
Honeygain `check` reports `repair` until you run its `apply` again.

**Restore by console or LAN**, when a run ends with `state rollback-failed` or the Pi is off the tailnet:

1. Try the rollback again: `sudo bash /var/lib/packetstream-deploy/change/run.sh rollback`.
2. If it fails, stop the traffic with `sudo systemctl stop opi-packetstream` and `sudo docker stop packetstream`,
   then follow steps 2 to 9 of the Honeygain restore below with `packetstream` in place of `honeygain`.
3. To run the `infrastructure-tools` container by hand:
   `sudo docker update --restart unless-stopped packetstream && sudo docker start packetstream`. It then runs with
   no network lock.

**Remove it**, by hand on the Pi:

```bash
sudo systemctl stop opi-packetstream-rollback.timer opi-packetstream-change
sudo systemctl disable --now opi-packetstream opi-packetstream-boot
sudo docker rm -f packetstream packetstream-previous packetstream-next
sudo rm -f /etc/systemd/system/opi-packetstream{,-change,-rollback,-boot}.service \
  /etc/systemd/system/opi-packetstream-rollback.timer /run/opi-packetstream.change
sudo rm -rf /var/lib/packetstream-deploy
sudo systemctl daemon-reload
```

Then remove the `sudtanj/packetstream` images with `docker rmi`, and the volume of PacketStream's installer if one
is left. Remove the shared network and lock only when no `honeygain` container exists, as in step 3 of the
Honeygain removal.

To change the workflow or a script, change the file and its golden copy (`tests/golden/opi-packetstream.yml`,
`tests/golden/packetstream.sh`, and for the shared code `tests/golden/honeygain.sh` and
`tests/golden/earn-net.sh`) in one pull request.

## Layout

- `.github/workflows/ci.yml`: syntax-checks every `*.sh`, runs `tests/*.sh` inside dilu-runner and,
  on `main`, runs the `vm-setup` job.
- `.github/workflows/gcp-vm-run.yml`: manual dispatch (or a call from another workflow) of chosen `scripts/gcp-vm/` scripts, `main` only.
- `.github/workflows/gcp-vm-tailscale-update.yml`: weekly schedule and manual dispatch; calls `gcp-vm-run` with `tailscale` only.
- `.github/workflows/opi-health.yml`: manual Orange Pi health check over the tailnet, `main` only. Its copy in
  `tests/golden/opi-health.yml` must match it.
- `.github/workflows/opi-tailscale.yml`: owner-only Tailscale deploy to the Orange Pi, `main` only. Its copy in
  `tests/golden/opi-tailscale.yml` must match it.
- `.github/workflows/opi-honeygain.yml`: owner-only Honeygain deploy to the Orange Pi, `main` only. Its copy in
  `tests/golden/opi-honeygain.yml` must match it.
- `.github/workflows/opi-packetstream.yml`: owner-only PacketStream deploy to the Orange Pi, `main` only. Its copy in
  `tests/golden/opi-packetstream.yml` must match it.
- `tests/repo.sh`: fails if a workflow job is not pinned to the same dilu-runner digest, if a
  workflow reads a secret the constitution does not name, if any other workflow, script or action names
  the switch or token reserved for `opi-health.yml`, `opi-tailscale.yml`, `opi-honeygain.yml` and
  `opi-packetstream.yml`, if a script under `scripts/opi/`
  differs from its golden copy, or if `vm-setup` drops its guards (environment, `main` only, `needs: test`,
  read-only permissions, 20 minute limit). These rules catch mistakes in the merged file, not a pull
  request that edits the tests.
- `tests/public.sh`: fails if a tracked file holds a key, token, private IP, personal email or
  stray UUID. It prints file, line and rule, never the matched text.
- `tests/gcp-vm-init.sh`: runs `tailscale.sh` and `feiyi.sh` against stubs.
- `tests/vm-setup.sh` and `tests/bootstrap.sh`: check the VM script, and run the bootstrap against
  a stub `gcloud`.
- `scripts/opi/health.sh`: a read-only health check for an Orange Pi, run on the device with its own tools.
  It prints one line each for kernel, uptime, root disk, memory, containers and Tailscale state.
  `tests/opi-health.sh` runs it, and the job block of `opi-health`, against stubs. A change to it needs the same change in `tests/golden/health.sh`.
- `scripts/opi/honeygain.sh` and `scripts/opi/earn-net.sh`: the Honeygain apply script and the shared network and
  lock for bandwidth-sharing apps, with their golden copies in `tests/golden/`.
- `scripts/opi/packetstream.sh`: the PacketStream variables and hooks, sent after those two, with its golden copy in
  `tests/golden/packetstream.sh`.
- `scripts/opi/tailscale.sh`: the Tailscale apply script for the Pi, with its golden copy in
  `tests/golden/tailscale.sh`.
- `scripts/gcp-vm/setup.sh`: the idempotent presetup the `vm-setup` job streams to the VM over IAP SSH.
- `scripts/gcp-vm/tailscale.sh` and `scripts/gcp-vm/feiyi.sh`: run by `gcp-vm-run` only. The first joins the VM to the tailnet, the second runs the feiyi daemon in Docker.
- `scripts/gcp-vm/runner.sh`: the second stream. Swap, firewall rules, image pull, registration and the
  runner container, each step checking state first. `scripts/gcp-vm/boot.sh`: the owner pastes it into the
  VM's `startup-script` metadata; it restores firewall rules and swap at boot, then starts the container.
- `scripts/ci/gh-runner-api.sh`: the CI helper (`token` and `online` modes, the version check).
- `docker-images/<name>/`: one folder per image. `gh-runner/` is the runner image (Dockerfile, entrypoint, probe, hooks, `clean.sh`, `smoke.sh`). `feiyi/` is the feiyi image, `tailscale/` the Tailscale image, `honeygain/` the Honeygain image, `packetstream/` the PacketStream image.
- `.github/workflows/runner-image.yml`: builds and smoke-tests the image on pull requests, publishes
  from `main`. `.github/dependabot.yml` bumps the action SHA pins.
- `tests/vm-runner.sh`, `tests/runner-api.sh`, `tests/image.sh`: check the scripts above against stubs.
- `scripts/gcp/bootstrap.sh`: the one-time, repeatable GCP setup. Run it in Google Cloud Shell: `bash scripts/gcp/bootstrap.sh PROJECT_ID ZONE VM`. It gives `ci-deploy` a custom role with `compute.instances.getGuestAttributes` on the VM (created, undeleted or updated to match), and warns if the VM publishes no ed25519 host key: reboot it once after guest attributes are on. The VM gets the `logging-write` scope, which does nothing until you grant `vm-runner` `roles/logging.logWriter`. A fresh `osAdminLogin` grant can take a minute to apply.
- `.specify/`: [Spec Kit](https://github.com/github/spec-kit) setup. The constitution in
  `.specify/memory/constitution.md` holds the rules, and the plan and tasks templates default to
  dilu-runner.

## Adding something

Each change goes through Spec Kit: `/speckit-specify`, `/speckit-plan`, `/speckit-tasks`, then
`/speckit-implement`. Put scripts under `scripts/<area>/` and their tests in
`tests/<feature>.sh`. To move to a new dilu-runner image, update every digest pin in one commit;
`tests/repo.sh` fails if they differ.
