# Implementation Plan: Honeygain on the Orange Pi, built here and deployed by hand

**Branch**: `opi-honeygain-plan` | **Date**: 2027-01-01 | **Spec**: [spec.md](spec.md) | **Tasks**: [tasks.md](tasks.md)

Status: revised after the security and devops assessments (see Infrastructure assessment and Threat model). Research, data model and contracts live in this file, as in spec 022.

## Hard rules

1. Nobody dispatches `opi-honeygain.yml` until the owner says so, in `check` mode too. No agent contacts the Pi.
2. Pull request and push CI never contacts the Pi and never uses the Honeygain account.
3. No tracked file, log, summary, artifact or error message holds the email, password, device name or suffix, device ID, an owner address or a tailnet name.
4. Nobody runs the first `apply` until the owner actions under Rollout are done.

## Decisions that differ from the spec text

| # | Spec says | Plan does | Why |
|---|---|---|---|
| D1 (accepted) | `.14.16` as the second resolver | `94.140.14.15` and `94.140.15.16`; FR-012 and AC-022 are corrected | The [AdGuard public DNS page](https://adguard-dns.io/en/public-dns.html) names this pair for Family Protection. Security confirmed it. |
| D2 | One change set amends the constitution (FR-020) | One amendment (2.5.0), in S1; later steps add their own `tests/repo.sh` rules | S1 already needs a new container-less job. |
| D3 | The `tests/public.sh` allow-list grows "in that file only" | `scripts/opi/honeygain.sh` and its byte copy `tests/golden/honeygain.sh`, nothing else. Test files build private addresses at run time from fragments | The golden copy must hold the same bytes. |
| D4 | `apply` fails when the image "reports another version" | The script reads the label `org.opencontainers.image.version` | Nobody has found a version flag in the client. |
| D5 | A takeover rollback restores the old lock (AC-019) | It restores the old lock and keeps the new nftables table | The old lock lets the container reach the Pi, the home network, the tailnet and DoH. The old second resolver stops working; `.14.15` still does. |
| D6 | Block HTTPS to listed DoH resolvers (AC-023) | Drop all traffic to them, on every port and protocol | A superset; it also covers DoQ and alternate ports. |
| D7 | A Pi behind a cloud exit node: Honeygain may reject the address | The container gets no network: the lock forbids forwarding to `tailscale0` | Strangers' traffic stays off the tailnet. |

## Summary

Build `sudtanj/honeygain` here from the official client's three files on `distroless/static`, publish it for arm64 and amd64, and let a daily job propose upstream and base bumps. Deploy it with `scripts/opi/honeygain.sh`, an idempotent, self-reverting script modelled on `scripts/opi/tailscale.sh`, from a dispatch-only workflow. The network lock is an nftables table of its own, and a systemd supervisor starts the container and watches it.

## Technical Context

- **Execution Environment**: `docker.io/sudtanj/dilu-runner` by digest. Exceptions: the image jobs (now three), the new bump job and the new CI apply job run on bare hosted runners. The Pi script uses the Pi's own tools.
- **Language**: bash 5.3 builtins in CI; bash on the Pi; one Dockerfile.
- **Secrets**: `HONEYGAIN_EMAIL`, `HONEYGAIN_PASSWORD`, `HONEYGAIN_DEVICE?`, and spec 022's `TAILSCALE_OAUTH_CLIENT_SECRET`, `OPI_TS_TAGS`, `OPI_TS_HOSTNAME?`, `OPI_SSH_USER`, `OPI_SSH_PASSWORD`, `OPI_SSH_PORT?`, `OPI_SSH_HOST_KEY?`.
- **Dependencies**: Docker, systemd, `nft`, `flock`, `od`, `du`, `find`, `cp` on the Pi. One new action, `docker/setup-qemu-action`, pinned by SHA.
- **Storage**: `/var/lib/honeygain-deploy` (mode 700) and the `honeygain-data` volume, 50 MB cap.
- **Testing**: `tests/*.sh` in dilu-runner; `docker-images/honeygain/smoke.sh` in the image job; `tests/integration/honeygain-apply.sh` on a hosted runner.
- **Target**: Orange Pi Zero 3, `aarch64`, SD card.
- **Constraints**: container 0.25 CPU, 64 MiB, 64 processes; 5 minute confirm window; planning machine runs no docker, make, go or heavy tests.
- **Scale**: one device, one container.

## Constitution Check

| Gate | Result |
|---|---|
| I. Runs in dilu-runner by digest | Violation until amended: a third joined workflow, a third image job and two more bare-runner jobs. Amendment 2.5.0 in S1. |
| II. Only the CI secrets Principle II names | Pass. Only `BWS_ACCESS_TOKEN`. Principle II gains one sentence: readers of the token also reach the Honeygain password. S5 moves the Pi jobs' token into an environment. |
| III. Nothing private in public logs | Pass. Fixed output grammar, no container logs. |
| IV. Simplicity | Pass with the rows in Complexity Tracking. |
| V. Every criterion has a test | Pass. The test plan maps AC-001 to AC-038; 037 and 038 are live. |
| VI. Public repository | Violation until justified: private range literals in the script. Public resolver addresses are allowed. |
| VII. Lean runs | Slower: S1 adds a QEMU step and an image job; S3 adds one parallel job and stub tests. Path filters stay. No new cache, and the QEMU action's cache is off. |

Re-checked after design: no further violation.

## Research

### What the current image carries

Measured on 2027-01-01 from `sudtanj/honeygain:v0.1.13` on Docker Hub: `wget` of the registry layers, `tar -t` listings, `readelf -d` on extracted files. Nothing ran.

| | arm64 | amd64 |
|---|---|---|
| Compressed (registry layer sum) | 18,159,593 B | 18,449,534 B |
| Unpacked (sum of layer tars) | 57.0 MB | 48.6 MB |
| `honeygain` | 6.4 MB | 6.9 MB |
| `libhg.so` | 7.7 MB | 9.1 MB |
| `libmsquic.so.2` | 3.1 MB | 3.4 MB |
| Largest unused: glibc with `gconv`, `libcrypto`, `libssl`, `libstdc++`, `libgomp`, `libzstd` | about 35 MB | about 25 MB |

The dynamic dependencies are closed and small: `honeygain` needs `libhg` and `libc`; `libhg` needs `libmsquic`, `libpthread`, `libgcc_s`, `libc` and the loader; `msquic` needs `libdl`, `libpthread`, `libc`. No binary names another `.so` in its strings, so I found no `dlopen` target. This is static evidence; only a logged-in run (AC-037) proves it.

Estimate for the new image: 9 to 10 MB compressed and 23 to 26 MB unpacked. That beats SC-001 (14.7 MB). It also exceeds the shared 22,000,000 byte unpacked cap, so the cap becomes per image.

### Decisions

| Decision | Chosen | Rejected |
|---|---|---|
| Base | `distroless/static-debian13:nonroot` plus the loader, `libc`, `libpthread`, `libdl` and `libgcc_s` from `distroless/cc-debian13`, both by digest | `cc-debian13` as the final base (ships the unused 35 MB); `base-nossl` (keeps `gconv`); libraries from the upstream image (last pushed 2025-12-04, no security updates); `scratch` (no CA bundle or passwd maintenance) |
| arm64 execution (AC-003) | QEMU, `RUN --network=none` in the Dockerfile | an arm64 runner (restructures publishing); a static `NEEDED` check (does not prove the client starts) |
| Where the closed binary runs in CI | its own job `build-honeygain` with its own artifact; QEMU only there | the shared `build` job, whose artifact `publish` pushes with the Docker Hub token |
| Per-image size cap | `docker-images/<name>/max-unpacked`, printed by `image-inputs.sh`, default 22,000,000 | raising the shared cap (weakens Tailscale) |
| Network lock | own table `inet opi_honeygain`: a prerouting chain for destinations and a forward chain for the egress interface, loaded with one `nft -f` | `DOCKER-USER` iptables rules (forwarded traffic only, lost on flush, partial application possible); an `--internal` network with a proxy (a new component) |
| Start order | container `--restart no`; `opi-honeygain.service` loads the lock, verifies, starts and watches; a oneshot also loads the lock before Docker | Docker restart policy plus a unit `After=docker` (the old race); a lock unit with `RequiredBy=docker` (a lock error would stop Docker, and Tailscale with it) |
| Change machinery | copy the patterns of `tailscale.sh` into `honeygain.sh` | a shared sourced library (the script travels on stdin; a library changes the Tailscale golden file and workflow) |
| Password on disk | the SSH session creates the new container, stopped, after the timer is armed; no env file | an `env` file as in 022 (a copy to delete on every path) |
| Bump job | `honeygain-bump.sh` sources a parameterised `tailscale-bump.sh` | a second copy of propose and pin logic; a step inside `tailscale-versions.yml` (one failure would hide the other) |

## Architecture

```text
image:   upstream + cc (libs) + static -> job build-honeygain -> publish -> sudtanj/honeygain@manifest -> honeygain-digest record
updates: honeygain-versions.yml -> bot/honeygain-version (pins) and bot/honeygain-image (Pi pin)
deploy:  opi-honeygain.yml -> device API -> dilu-ssh -> bash -s honeygain.sh
Pi:      lock unit (before Docker); change unit -> supervisor -> nft table -> container on honeygain-net
         rollback timer (300 s) and boot unit revert anything unconfirmed
```

## Project Structure

| Step | Files |
|---|---|
| S1 image and governance | new `docker-images/honeygain/{Dockerfile,versions.env,tags,platforms,max-unpacked,smoke.sh,README.md}`, `tests/honeygain-image.sh`; change `.github/workflows/docker-images.yml`, `scripts/ci/{image-inputs,feiyi-pins,detect-images}.sh`, `tests/{image-inputs,image-workflow,detect-images,repo}.sh`, fixtures, constitution, `CLAUDE.md`, `README.md` |
| S2 updates | new `scripts/ci/honeygain-bump.sh`, `.github/workflows/honeygain-versions.yml`, `tests/honeygain-bump.sh`; change `scripts/ci/{tailscale-bump,feiyi-io}.sh`, `.github/workflows/ci.yml` (`scope`), `tests/{tailscale-bump,repo}.sh`, `README.md` |
| S3 script | new `scripts/opi/honeygain.sh`, `tests/golden/honeygain.sh`, `tests/opi-honeygain.sh`, `tests/integration/honeygain-apply.sh`; change `scripts/opi/tailscale.sh`, `tests/golden/tailscale.sh`, `tests/{opi-tailscale,public,repo}.sh`, `.github/workflows/ci.yml` (`honeygain-apply`), `README.md` |
| S4 workflow | new `.github/workflows/opi-honeygain.yml`, `scripts/opi/honeygain.image`, `tests/golden/opi-honeygain.yml`; change `tests/{repo,opi-honeygain}.sh`, `.specify/templates/plan-template.md`, `CLAUDE.md`, `README.md` |
| S5 token environment | change `.github/workflows/{opi-health,opi-tailscale,opi-honeygain}.yml`, their golden copies, `tests/repo.sh`, `README.md` |

**Structure decision**: the existing layout. No new top-level folder.

## Contracts

### Image

- `versions.env`: `HONEYGAIN_VERSION`, `HONEYGAIN_SHA256` (upstream index digest), `CC_SHA256`, `STATIC_SHA256`; hex without `sha256:`. The Dockerfile holds no literal version or digest.
- distroless is usrmerged, so loaders go to their real paths: `/usr/lib64/ld-linux-x86-64.so.2` and `/usr/lib/ld-linux-aarch64.so.1`, never through the `/lib` or `/lib64` links.
- Final image: user `65532`, `HOME` and `WORKDIR` `/home/nonroot`, `LD_LIBRARY_PATH=/usr/lib`, entrypoint `/usr/local/bin/honeygain`, label `org.opencontainers.image.version`.
- Smoke in the build: `RUN --network=none ["/usr/local/bin/honeygain","-tou-get"]`. If `-tou-get` needs the network, use `-h`. No credential.
- Sizes: `docker save | gzip | wc -c` at most 18,500,000 per platform; `docker export | wc -c` at most `max-unpacked`. After the first CI measurement the same pull request lowers both to that number plus 5%, measured the same way. This is not the registry's compressed size; report the registry layer sum beside it.
- `platforms`: `linux/arm64`. `tags`: the version. Never `latest`.
- Publish record: artifact and summary line `honeygain-digest`, content `<version> sha256:<manifest> <commit sha>`, 30 days.

### Image jobs in `docker-images.yml`

- `build` skips `honeygain`. It never builds or runs the closed binary.
- `build-honeygain`: no secret, no environment, `contents: read`, SHA-pinned actions. It runs `detect-images.sh` and does nothing unless `honeygain` is listed. QEMU comes before buildx: `setup-qemu-action` with `platforms: arm64`, `cache-image: false` and a digest-pinned `image:`. It uploads its own artifact `images-honeygain`.
- `publish` needs both jobs. From `images` it rejects an entry named `honeygain`; from `images-honeygain` it accepts only that name. So a hostile client can poison its own image and no other.
- Push `paths:` and the build-all list of `detect-images.sh` gain `scripts/ci/feiyi-pins.sh`.

### Pin file `scripts/opi/honeygain.image`

One line: `docker.io/sudtanj/honeygain:<x.y.z>@sha256:<64 hex>`, each version part 1 to 3 digits. The script, workflow, bump job and `tests/repo.sh` accept this shape only.

### Script

`bash -s -- check|apply|status`, `bash -s -- confirm <id>`; units call `change`, `rollback`, `lock`, `supervise`. Inputs `OPI_IN_HONEYGAIN_EMAIL`, `OPI_IN_HONEYGAIN_PASSWORD`, `OPI_IN_HONEYGAIN_DEVICE` (`apply` only; `check` gets none) and `OPI_IN_IMAGE`.

`main` starts with `exec 3>&1 >/dev/null 2>&1`, so only `say` prints, and runs `export -n` on every `OPI_IN_*` value before it starts any child. `status` prints the change ID for the workflow, which strips it from the log.

Every printed line matches one of these:

```text
^opi-honeygain: preflight pass$
^opi-honeygain: preflight fail (arch|tools|systemd|docker|cgroup|firewall|disk|image|version|network|rollback-failed)$
^opi-honeygain: preflight fail input (HONEYGAIN_EMAIL|HONEYGAIN_PASSWORD|HONEYGAIN_DEVICE|IMAGE)$
^opi-honeygain: change (none|install|takeover|replace|repair)$
^opi-honeygain: note credentials-not-compared$
^opi-honeygain: version (deployed|target) ([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|unknown)$
^opi-honeygain: usage (none|memory-mib [0-9]{1,5} cpu-percent [0-9]{1,3}\.[0-9]{2})$
^opi-honeygain: health (running|stopped|unknown) restarts ([0-9]{1,6}|unknown) oom (yes|no|unknown) lock (present|missing|unknown)$
^opi-honeygain: state (idle|changing|awaiting-confirm|confirmed|rolled-back|rollback-failed)( change [0-9a-f]{16})?$
^opi-honeygain: warn (settle-failed|lock-repaired|cleanup-incomplete|tailscale-pending|volume-over-size|config-mismatch)$
```

`check` and `status` both print the `health` line. Restarts and OOM come from a record the supervisor keeps in `health` (it resets at each change) together with systemd `NRestarts`; Docker's `RestartCount` stays 0 under `--restart no`. A value that cannot be read prints `unknown`.

Exit codes follow spec 022: 0 success, 10 preflight refusal, 11 rolled back, 12 rollback failed, 13 busy.

### State in `/var/lib/honeygain-deploy`

| Path | Content |
|---|---|
| `run.sh`, `lock.nft`, `container.id`, `health` | what the units run, load and verify |
| `change/{id,state,kind,run.sh,prev,warn}` | the change record; its own `run.sh`, so a rollback never runs new supervisor code |
| `change/{run.sh.prev,lock.nft.prev,unit.prev,volume.prev,volume.prev.ok}` | what ran before |
| `confirmed` | image references of the last confirmed change and the one before |

`prev` records the old container and its restart policy, the network, the lock kind, whether the supervisor unit was enabled, and the volume. States: `changing -> awaiting-confirm -> confirmed`, or `-> rolled-back | rollback-failed`. A retried rollback may move `rollback-failed` to `rolled-back`. Writes are tmp, `sync`, rename, `sync`.

Containers: `honeygain`, `honeygain-next` (created, not yet in place), `honeygain-previous` (kept until confirm). The label `opi-honeygain.spec` holds the image and the version of the fixed limits, and nothing derived from a credential. To compare credentials and name, the script reads the container's `.Args` line by line and matches email, password and `^<base>-[0-9a-f]{6}$` directly. The old `honeygain.config` label marks a takeover.

### Volume safety

The container controls the volume's contents, and root copies them.

- Check the size (`du`, apparent bytes, links not followed) in preflight and again after the old container stops. Over 50 MB: abort and restore.
- Back up with `cp -a` of `_data/.` into an empty `volume.prev`, then write `volume.prev.ok`. A rollback restores only a copy that has the marker.
- Restore never copies over live contents: delete them with `find _data -mindepth 1 -delete` (links are removed, never followed), then `cp -a` into the empty directory.
- Delete `volume.prev` at `confirmed` and at `rolled-back`. Keep it on `rollback-failed`.
- While running, the supervisor checks the size every 5 minutes. Over 50 MB: stop the container, record `volume-over-size`, exit 75 (`RestartPreventExitStatus=75`), and stay stopped. The README gives the console step to remove the volume.

### Network lock (AC-022 to AC-027)

Both chains return at once unless `iifname` is `br-honeygain`.

Prerouting, priority `raw`:

1. drop IPv4 options `lsrr` and `ssrr`;
2. drop all IPv6;
3. drop `fib daddr type { local, broadcast, multicast }`;
4. drop destinations in `0/8`, the three RFC 1918 blocks, `100.64.0.0/10`, `127/8`, `169.254/16`, `192.0.0.0/24`, `198.18.0.0/15`, `224/4`, `240/4`;
5. accept TCP and UDP 53 and 853 to `94.140.14.15` and `94.140.15.16`;
6. drop everything to the set `doh4`, any protocol and port;
7. drop every other TCP and UDP 53 and 853;
8. drop TCP 25;
9. policy accept.

Forward, priority `filter`:

1. drop `oifname "tailscale0"`;
2. drop `oifname != @uplinks`, the interfaces that hold a default route in the main table. With none, drop all;
3. `ct state new ct count over 512 drop`;
4. policy accept.

A drop in any nftables base chain is final and an accept is not, so the table can only tighten what Docker and Tailscale allow. The file declares the table, deletes it and defines it again, so `nft -f` replaces it in one transaction. The supervisor reloads it when the uplink set changes. Only a first-install rollback, after it has removed every Honeygain container, deletes the table.

`doh4` (committed in the script): `1.1.1.1 1.0.0.1 1.1.1.2 1.0.0.2 1.1.1.3 1.0.0.3 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112 9.9.9.10 149.112.112.10 9.9.9.11 149.112.112.11 208.67.222.222 208.67.220.220 208.67.222.123 208.67.220.123 94.140.14.14 94.140.15.15 94.140.14.140 94.140.14.141 185.228.168.9 185.228.169.9 185.228.168.168 185.228.169.168 45.90.28.0/24 45.90.30.0/24 194.242.2.0/24 76.76.2.0/24 76.76.10.0/24 185.222.222.222 45.11.45.11 223.5.5.5 223.6.6.6 1.12.12.12 120.53.53.53 77.88.8.8 77.88.8.1`.

### Units

| Unit | Role |
|---|---|
| `opi-honeygain-lock.service` | oneshot, `RemainAfterExit`, `Wants` and `After=network-online.target`, `Before=docker.service`, `WantedBy=multi-user.target`, `PartOf` and `ReloadPropagatedFrom=nftables.service`, `ExecStart=run.sh lock`. No `Requires` or `RequiredBy`, so a load error never stops Docker. Enabled when a change is armed; stays after a takeover rollback |
| `opi-honeygain.service` | supervisor. `After=docker.service opi-honeygain-lock.service opi-honeygain-boot.service`, `Requires=docker.service`, `PartOf=docker.service nftables.service`, `ReloadPropagatedFrom=nftables.service`, `WantedBy=multi-user.target docker.service`, enabled with `systemctl enable`. `ExecStartPre=run.sh lock`, `ExecStart=run.sh supervise`, `ExecReload=run.sh lock`, `ExecStopPost=` `docker stop honeygain`, `Restart=always`, `RestartSec=60`, `RestartPreventExitStatus=75`, `StartLimitIntervalSec=0` |
| `opi-honeygain-change.service` | the change, `RuntimeMaxSec=200` |
| `opi-honeygain-rollback.{timer,service}` | `OnActiveSec=300`, monotonic |
| `opi-honeygain-boot.service` | enabled while a change is pending; rolls back at boot |

The boot unit is ordered before the supervisor, so a rollback that starts the supervisor uses `systemctl start --no-block`; a blocking start from inside the boot unit would deadlock.

`supervise` refuses to start a container on `rollback-failed`, and on `changing` unless the change unit started it (a marker in `/run` holding the change ID). `lock` never refuses: loading the table only tightens.

Before each start, and every 60 s after, it verifies: the container ID equals `container.id`; `NetworkMode` is `honeygain-net` and that is its only network; `HostConfig.Dns` equals the two addresses; the bridge is `br-honeygain`; IPv6 is off; the network has no other member. Any mismatch stops the container (`config-mismatch`). It blocks on `docker wait` for exit, and every 5 s polls only `nft list table` against the listing taken at load. A missing or changed table stops the container and exits non-zero. A manual `nft flush ruleset` leaves up to 5 s without the lock (R6).

### Change flow

`apply`, in the SSH session: read inputs, take `/run/opi-tailscale.lock` (shared with 022), refuse when either script has a pending change, preflight, classify. For `none`, stop. Otherwise pull by digest and check the label, then:

1. record `prev`, write units and `change/run.sh`, enable the boot and lock units, start the rollback timer, write `changing`;
2. load the lock, create the network if missing, and for `install`, `takeover`, `replace`: `docker create` as `honeygain-next` with `--restart no` and the device name `<base>-<6 hex>`;
3. start the change unit and print `state changing change <id>`.

Change unit: stop the supervisor and the old container, set the old one's restart policy to `no`, rename it to `honeygain-previous`, check the volume size and back it up, rename `next` to `honeygain`, install `run.sh`, `lock.nft`, `container.id` and the unit, `enable` it, start it. Settle 20 s: running, same `StartedAt`, not `OOMKilled`, no restart recorded, supervisor `NRestarts` 0. Then `awaiting-confirm`; else restore now.

`repair` (same container settings, lock or unit missing or different) takes the same path without `next` and keeps the container and device name.

Confirm: lock, match the ID and `awaiting-confirm`, write `confirmed`, disarm, then remove `honeygain-previous`, `volume.prev`, images other than the last two confirmed, and after a takeover the old `honeygain-dns-lock` unit, script and `HONEYGAIN-DNS` chain. After this there is no automatic way back to the `infrastructure-tools` deployment.

Rollback: stop the change unit, take the lock, re-read the state, stop the supervisor, remove `honeygain-next`, restore the volume, name and restart policy. Then:

- previous was this script's: restore `lock.nft.prev`, `run.sh.prev` and the unit, restore its enabled state, load, start;
- previous was `infrastructure-tools`': `disable --now` and delete `opi-honeygain.service`; keep the table and the lock unit; run the old lock script as well; check that the table is present; start the old container. If the table is missing, leave it stopped with restart `no` and write `rollback-failed`;
- there was none: `disable --now` and delete the supervisor, remove the containers, then the lock unit, table and the network this change created.

On `rollback-failed`, every Honeygain container is stopped with restart `no`. Every step is safe to run twice.

### Preflight (AC-009, AC-010)

`aarch64`; `docker`, `nft`, `systemctl`, `flock`, `od`, `du`, `find`, `cp` present; systemd runs; Docker answers and reports a memory limit; `nft -c -f -` accepts the ruleset (checks `fib`, sets, IP options and `ct count` without applying); 200 MB free on Docker's data root and `/var/lib`; volume at most 50 MB; an existing `honeygain-net` has the old script's /29 subnet, bridge `br-honeygain`, no IPv6 and no foreign container; no `rollback-failed`; image: `check` uses `docker manifest inspect`, `apply` pulls and reads the label.

### Container flags

`--restart no --hostname <dev> --network honeygain-net --dns 94.140.14.15 --dns 94.140.15.16 --sysctl net.ipv6.conf.all.disable_ipv6=1 -v honeygain-data:/home/nonroot --read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=8m --cpus 0.25 --cpu-shares 256 --memory 64m --memory-swap 64m --oom-score-adj 500 --pids-limit 64 --cap-drop ALL --security-opt no-new-privileges --log-driver json-file --log-opt max-size=1m --log-opt max-file=1`, then `-tou-accept -email E -pass P -device <dev>`. No published port. None of it is configurable.

### Workflow `opi-honeygain.yml`

A copy of `opi-tailscale.yml` with: one phase, no `settings` or `ip`; script `scripts/opi/honeygain.sh`; pin `scripts/opi/honeygain.image`; `DILU_KEYS` as listed under Secrets; concurrency group `opi-health`; `timeout-minutes: 20`. It keeps the four-condition job `if:`, the first guard step, the checkout pin, `find_pi`, the output grammar filter, the masked change ID, the follow loop (status, then confirm over a new connection) and the cancelled-join cleanup.

The step moves `HONEYGAIN_*` into unexported variables and unsets the originals before it starts any program. It validates email and password (non-empty, no newline) and the device name before any connection, and sends Honeygain values only for `apply`. The OAuth secret stays on the runner.

### Bump job

`honeygain-versions.yml`: cron `29 5 * * *` and `workflow_dispatch`, from `main`, `github.token` with `contents`, `pull-requests`, `actions` write, no secret, concurrency `honeygain-versions`.

1. Version: list tags of `honeygain/honeygain`, take the highest `^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$` at or above the pin whose manifest has amd64 and arm64. Resolve its index digest and the two distroless digests. When any differs, write `versions.env` and `tags` on `bot/honeygain-version`, and dispatch `ci.yml` and `docker-images.yml image=honeygain`.
   The pull request body lists the old and new index digests, the upstream push date, a warning when the same version was re-pushed, and the `NEEDED` libraries and sizes of the three files that changed (`docker create`, `docker cp`, `readelf -d`; nothing runs). It says merging accepts Honeygain's terms for that version.
2. Pin: `bump_pin` with image `honeygain`: only a digest from a `honeygain-digest` record of a successful `main` run, equal to the registry's `sha-<12>` tag, goes to `bot/honeygain-image`. Never from the version tag. It does nothing while the pin file does not exist.

Unreachable or unreadable upstream: exit non-zero and push nothing. An older or platform-short newest version: notice, no push.

## Ordered steps and engineer briefs

S1 first. S2 and S3 may be developed beside it and merge after it, S2 before S3 (both edit `ci.yml` and `tests/repo.sh`). S4 needs S1 published and S2 and S3 merged. S5 needs S4 and an owner action. Each step is one pull request. Common constraints: public repository, placeholders only; no `set -x`; secrets never in a file, log or CI argv; private addresses in tests built from fragments; never contact the Pi, dispatch a workflow or run `gh workflow run`; on the planning VM run only `bash -n`, `tests/public.sh`, `git`, `grep` and push to read CI; load the anti-slop and edge-case skills first.

### S1. Image, publishing and governance (US1)

**Goal**: `sudtanj/honeygain` built, tested and published from this repository; the constitution covers the feature.

**Files**: row S1. Source: `infrastructure-tools` `builder-tools/honeygain/Dockerfile` (read only).

**Work**:

1. Constitution 2.5.0: image-job exception gains `build-honeygain` and QEMU (`setup-qemu-action` and its binfmt image); third joined workflow `opi-honeygain.yml` with its golden pairs; container-less `check` of `honeygain-versions.yml` and `honeygain-apply` of `ci.yml`; `environment: opi` for the three Pi jobs; the Principle II sentence about the Honeygain password. The pull request says it merges before S2.
2. `Dockerfile`: `ARG`s before the first `FROM`; stages `upstream`, `libs`, `base`, `rt-amd64`, `rt-arm64`, then `FROM rt-${TARGETARCH}`. Per-arch stages copy the loader to its real path; the last stage copies `libc`, `libpthread`, `libdl`, `libgcc_s` with `/usr/lib/*-linux-gnu/` wildcards, then the client and its two libraries, then the `RUN` smoke line. Check that `nsswitch.conf`, the CA bundle and tzdata come with `static`.
3. `smoke.sh <image>`: for the image and `<image>-arm64`, no shell, package manager, setuid or setgid file, non-root user, both size gates, label equals `HONEYGAIN_VERSION`; run amd64 with `--network none --cap-drop ALL --read-only ... -tou-get`. Keep the size comparison in a function a test can source.
4. `check_size_text` in `feiyi-pins.sh` (1 to 9 digits, no leading zero, final newline); `image-inputs.sh` prints `maxsize N`.
5. `docker-images.yml` per "Image jobs"; `publish` writes `honeygain-digest` beside `tailscale-digest`.
6. `tests/repo.sh`: allow the job name; four QEMU rules (action pinned by SHA, `image:` by digest, `platforms: arm64`, `cache-image: false`); QEMU only in `build-honeygain`; `build` never builds or runs honeygain; artifact name check in `publish`; record row; `paths:` row; version 2.5.0. One mutation each.

**Accept**: AC-001 to AC-006, FR-020. Tailscale, gh-runner and feiyi build and publish as before. The pull request reports measured sizes and registry layer sums per platform.

**Tests**: `tests/honeygain-image.sh` (no literal pins; `tags` equals the version; `--network=none`; 18,500,000 passes, 18,500,001 fails), `tests/image-inputs.sh`, `tests/image-workflow.sh` (honeygain job, crossed artifact rejected, one platform failing), `tests/detect-images.sh`.

### S2. Daily updates (US5)

**Goal**: version and pin pull requests.

**Files**: row S2.

**Work**: in `tailscale-bump.sh`, parameterise the artifact file name in `io_image_record`, the repository passed to `io_registry_digest`, the stale-dispatch regex `docker images tailscale$`, `image=tailscale` in `bump_propose` and `bump_pin`, the commit titles and the `bump_err` and `bump_note` prefixes; no change in Tailscale behaviour. `honeygain-bump.sh` sources it, then sets `version_branch`, `image_branch`, `version_paths`, `image_paths` and defines its own version step. Make the cron and concurrency group of `tv_wf_rules` parameters. Add the `scope` branches `bot/honeygain-version` (non-empty subset of `versions.env`, `tags`) and `bot/honeygain-image` (exactly the pin). Correct the `ci.yml` comment that calls `scope` a required check: it is required only once the owner says so in the ruleset.

**Accept**: AC-033, AC-034, AC-035. No merge call anywhere.

**Tests**: `tests/honeygain-bump.sh` with every `io_*` stubbed: same, newer, older, re-pushed digest (warning in body), new base digest, changed `NEEDED` and sizes in body, four-digit version part, tag with shell characters, missing arm64, unreachable, unreadable, record and registry disagree, no pin file, merge stub never called. `tests/tailscale-bump.sh` stays green.

### S3. Pi script and real lock test (US2, US3)

**Goal**: `scripts/opi/honeygain.sh`, proven with stubs and with real Docker, systemd and nftables.

**Files**: row S3. Start from `infrastructure-tools` `bash-scripts/init-honeygain.sh` for flags and takeover, and from `scripts/opi/tailscale.sh` for structure.

**Work**: the Contracts above. Add the honeygain pending check to `tailscale.sh` `apply` and `api_phase` (busy exit 13) with its golden copy. `tests/public.sh`: a second allow-list for the two files in D3 holding the three RFC 1918 blocks and the old /29, with self-test rows that a host address still fails there and the literals fail elsewhere. `ci.yml` job `honeygain-apply` (`ubuntu-24.04`, `contents: read`, no secret, `timeout-minutes: 20`), its `tests/repo.sh` rules, and a rule that only the opi workflow and this job name the script.

**Accept**: AC-007 to AC-027, AC-031, AC-032, AC-036.

**Constraints**: no container log, host name, address or API body is printed; no password in a file or label; nothing removes the table while a Honeygain container exists; the script must not contain text that `tests/tailscale-image.sh` reads as a Tailscale CLI call.

### S4. Workflow, pin and docs (US4)

**Goal**: the owner can dispatch `check` and `apply`.

**Files**: row S4. The pin comes from a `honeygain-digest` record, never from the version tag. Records expire after 30 days: when S1's has expired, the lead asks the owner to approve a `docker-images.yml image=honeygain` dispatch from `main` and uses its record.

**Work**: the workflow contract; golden copy; `tests/repo.sh`: third entry in `check_tailnet_name`, shape check (trigger, `if:`, guard step, no `${{ }}` in `run:`), golden, pin and old-image checks; README with the owner actions, dashboard check, `check` schedule, console or LAN restore (FR-011), removal steps and the weaker-rules warning; `CLAUDE.md` names the third joined workflow and "never dispatch".

**Accept**: AC-028 to AC-031, FR-016 to FR-018.

**Tests**: `tests/opi-honeygain.sh` runs the workflow's `run:` blocks against stubbed `dilu-ssh` and API; `tests/repo.sh` mutation fixtures.

### S5. Pi token in a main-only environment (security finding 9)

**Goal**: a workflow on another branch cannot read the token that reaches the Pi.

**Owner first**: create environment `opi`, deployment branches `main` only, no reviewers (the health job runs on a schedule), and put `BWS_ACCESS_TOKEN` in it. A branch workflow can still read the repository-level secret until it is deleted, so list every job that reads it, give each an environment, then delete it.

**Work**: `environment: opi` on the three Pi jobs and their golden copies; `tests/repo.sh` allows `opi` for those three only, with mutations.

**Accept**: every joined job declares the environment; `tests/repo.sh` fails without it. The owner confirms a branch workflow cannot read the token. No agent dispatches to verify.

## Test plan (qa)

| AC | Where | What must be shown |
|---|---|---|
| 001 | `smoke.sh`, `tests/honeygain-image.sh` | 18,500,000 passes, one more fails; both platforms |
| 002, 003, 004 | `smoke.sh`, Dockerfile `RUN` | clean listing, non-root; a removed library fails the build (try once in S1, then revert); `--network=none`, no credential |
| 005, 006 | `tests/image-workflow.sh`, `tests/repo.sh` | two platforms, version and `sha-` tags, record, no `latest`; a failed platform gives no manifest and no record; crossed artifact rejected; QEMU rules |
| 007, 008 | stub | `check` calls no writing `io_*`; each `change` kind; usage; `health` line for running, stopped, OOM, missing lock, unreadable |
| 009, 010 | stub | one case per preflight code; 199 fails, 200 passes; volume 50 MB passes, one byte more fails |
| 011, 012 | stub, workflow blocks | missing and newline values stop before `dilu-ssh`; 56 passes, 57 and `a b` fail; empty uses host name |
| 013 to 015 | stub | 6 hex suffix equals hostname and `-device`; converged restarts nothing; changed password replaces; `.Args` comparison; no label holds a hash; never two running |
| 016 | stub, CI | exit, OOM and restart in the settle window for install, takeover, replace |
| 017, 018 | stub with fake clock, CI | 299 s confirm keeps, 301 s rolls back; kill after every step; boot rollback; supervisor refuses on `changing` after boot and on `rollback-failed` |
| 019, 020 | stub, CI | each previous kind restored; `is-enabled` after confirm, unit absent after takeover and install rollbacks; takeover rollback keeps the table; planted symlink to a file outside the volume is copied as a link and the target is untouched; partial copy never restored |
| 021 | stub | second run busy; Tailscale pending blocks honeygain and the reverse |
| 022, 023, 027 | `honeygain-apply.sh` | the probe uses the script's own network and lock functions, resolves through `127.0.0.11`, and a counter on `br-honeygain` shows the query crossed it; AdGuard passes, others and the host's own resolver fail; `doh4` address blocked on 443 and on another port; with AdGuard's listener down, lookup fails |
| 024 | `honeygain-apply.sh` | private, shared-range, link-local, multicast, broadcast, Pi-own and IPv6 targets fail; a public address routed through a second interface fails; TCP 25 fails |
| 025 | `honeygain-apply.sh` | the runner and a second container reach every target |
| 026 | `honeygain-apply.sh` | `systemctl restart docker`: table present before `StartedAt`; with a broken `lock.nft` a stopped container stays stopped, a running one stops, Docker stays up; `nft flush ruleset` stops the container within 10 s; `config-mismatch` on a second network |
| 028, 029 | `tests/repo.sh` | mutated workflow, script, extra joined file, non-owner, non-main all fail |
| 030, 031 | stub | four bad lookups end before SSH; sentinel email, password, device, suffix, address and log text never appear in output or CI argv; `::add-mask::` and `::error` lines from a device command are dropped |
| 032 | stub, CI | no file under the state folder or `/run` holds the sentinel password in any terminal state; `honeygain-next` absent |
| 033 to 035 | `tests/honeygain-bump.sh` | listed under S2 |
| 036 | CI | install, takeover of a deployment made by a copy of the old script's commands, confirm, missed confirm, failing container |
| 037, 038 | live, owner | one new active device within 30 minutes; at most 40 MiB and 2% CPU after 10 minutes |

Harness rules: the network namespace targets must not use cloud metadata or wireserver addresses, or anything that overlaps the runner's NIC or Docker subnets (pick another address in `169.254/16` for link-local). Run the `nft flush ruleset` case last, or restart Docker after it. The stand-in image is a digest-pinned BusyBox whose entrypoint accepts the client's flags and sleeps or exits on demand. Overrides: `io_arch`, `image_re`, `confirm_secs`, `io_uplinks` (the harness veth) and the connection cap.

## Invariants (property tests)

1. After any prefix of `apply`, `change` or `rollback`, followed by a boot, at most one of `honeygain`, `honeygain-previous`, `honeygain-next` runs.
2. Every state the scripts reach with a running Honeygain container has the nftables table loaded, restored old deployments included.
3. Every output line matches the grammar, whatever a device command prints.
4. No output, label, state file, unit file or CI argv contains the password or the device suffix. Docker's own record of a container is the exception.
5. `rollback` run any number of times ends in the same state as once.
6. `apply` twice with the same inputs: the second reports `change none` and calls no writing command.
7. Traffic from `br-honeygain` leaves the Pi only if the destination is public, not in `doh4`, not DNS outside the two AdGuard addresses, not TCP 25, and the egress is an uplink other than `tailscale0`.
8. Traffic on any other incoming interface gets no drop from this table.
9. `check` performs no write for any device state.
10. A pin line is accepted by script, workflow and `repo.sh` if and only if it has the one shape.
11. No symlink inside the volume makes the script read or write a file outside it.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| Build | upstream adds a library | smoke `RUN` | nothing publishes, PR red | 003 |
| Build | QEMU or binfmt pull fails | build error | `build-honeygain` red; other images publish | 005 |
| Publish | one platform push fails | digest check | no manifest, no record | 006 |
| Bump | registry down or odd answer | exit code, regex | red, no push | 035 |
| Pin | record expired, or record and tag disagree | compare | red or dispatch, no proposal | 034 |
| Lookup | device offline or ambiguous | `find_pi` | red before SSH | 030 |
| Preflight | old subnet or bridge differs | inspect | `fail network` | 009 |
| Arm | timer or unit write fails | exit code | `rolled-back`, nothing changed | 018 |
| Create next | wrong flag, disk full | exit code | restore now | 018 |
| Volume copy | over cap, copy fails | `du`, exit code | restore; partial copy ignored | 019 |
| Lock load | kernel lacks a feature; `nft -f` fails | preflight `-c`; exit code | supervisor does not start the container | 026 |
| Start | client exits | settle | restore | 016 |
| Running | client exits or is OOM-killed later | `docker wait` | restart after 60 s, counted in `health` | 008 |
| Running | volume grows | 5 minute check | stopped, stays stopped, `volume-over-size` | 010 |
| Running | second network, changed DNS | 60 s check | stopped, `config-mismatch` | 026 |
| Running | ruleset flushed or nftables stopped | `PartOf`, 5 s poll | stop, reload, restart | 026 |
| Running | uplink changes | poll | reload lock | 024 |
| Running | Docker restarts | `PartOf` | supervisor restarts after Docker | 026 |
| Change | SSH drops, run cancelled | timer | confirm or rollback | 018 |
| Change | reboot or power loss | boot unit | roll back | 018 |
| Rollback | lock cannot load | presence check | stopped, `rollback-failed`, data kept | 020 |
| Confirm | a cleanup remove fails | exit code | `warn cleanup-incomplete`, stays confirmed | 020 |

## Pre-mortem

It shipped and broke. The five likeliest causes:

1. **The client needs something the small image dropped.** Prevention: dependency closure measured above, settle check, automatic rollback on exit. A silent idle client shows only in the dashboard, so the owner checks it after the first `apply` and each version bump.
2. **The lock blocks something the client needs** (local discovery, a DoH bootstrap in `doh4`, IPv6, more than 512 connections). Prevention: rollback covers a crash; AC-037 and the `health` line cover the rest. Fix by a reviewed change, never a run-time option.
3. **The Pi's kernel or firewall differs from the runner's** (no `nft_fib`, connlimit or cgroup memory). Prevention: `check` first, `nft -c` preflight.
4. **Honeygain bans or rejects** (redistribution, many stale devices). Prevention: none in code; dashboard check.
5. **A takeover rollback meets an old deployment in an unexpected shape.** Prevention: preflight refuses unknown network shapes; `check` runs first; `rollback-failed` keeps everything and the README gives console steps.

## Edge cases (feiyi-edge-cases)

| Group | Items |
|---|---|
| Inputs | empty, newline, 56/57 characters: handled (011, 012). Unicode device name rejected by the pattern; shell characters in a password pass as one quoted argv item (stub row). Malformed registry, API, pin: handled (030, 035). Several matching devices refused (030). |
| State | first install, takeover of older data, crash mid-change, partial failure, retry: handled (014 to 020, invariants 1, 5, 6). |
| Time and concurrency | double run, cross-script lock, monotonic timer, confirm against timer (both take the flock), timeouts on every `docker`, `nft`, `systemctl` and API call: handled (017, 021). Wall clock only for the device key expiry on the runner, as in 022. |
| Resources | disk 199/200 MB, volume cap at change and while running, one 1 MB log, one previous container and volume copy, two images, 64 MiB, 512 connections: handled (010, 038). |
| Permissions | owner-only dispatch, root script behind a golden copy, values re-validated on the Pi, hostile volume contents: handled (019, 028, 029, 031). `ps` shows the password: accepted by the spec. |
| UI | the run form's one choice input applies. Empty, loading and offline states: N/A, no UI; an offline Pi ends red (030). |

## Rollout and rollback

### Owner actions

| Action | Before |
|---|---|
| Turn on "Allow GitHub Actions to create and approve pull requests"; the repository reports it off, and the bump's `gh pr create` needs it | S2 |
| Check that the Docker Hub token can push `sudtanj/honeygain` | S1 merge |
| Require `test` and `scope` on `main`, and `honeygain-apply` after S3 | S2, S3 |
| Confirm that agent tokens cannot dispatch workflows or push branches that change them | S4 |
| Do S5's environment steps | first `apply` |
| Stop `infrastructure-tools` rebuilding `sudtanj/honeygain` weekly, and remove or exclude `init-honeygain` from its Orange Pi script runner, which defaults to it | first `apply` |
| Check the Bitwarden account can read the three `HONEYGAIN_*` keys | first `check` |
| Set `OPI_SSH_HOST_KEY`; this run carries the Honeygain password | first `check` |
| Turn off router WAN administration and NAT hairpin, review port forwards | first `apply` |
| Have console or LAN access ready, then say the Pi may be touched | first `apply` |

### Rollout

1. Merge S1; confirm the manifest reads without login and note the record.
2. Merge S2, S3, S4, then S5.
3. Owner: dispatch `check`, read the report, dispatch `apply`, look for one new device in the dashboard.
4. Owner: run `check` after 10 minutes (SC-002, SC-003), at day 1, day 7 and after each `apply`, and read `health` with the dashboard. No scheduled job contacts the Pi.

### Rollback

- Before confirm: automatic.
- A bad image after confirm: revert the pin pull request, `apply` again, and leave the re-proposed pin pull request unmerged.
- A bad script: revert on `main`, then `apply`.
- A bad S1 or S2: revert. Published tags stay.
- After confirm there is no automatic way back to the `infrastructure-tools` deployment.

Removal on the Pi, by hand: `systemctl disable --now` for `opi-honeygain`, `opi-honeygain-lock`, `opi-honeygain-rollback.timer` and `opi-honeygain-boot`, and `systemctl stop` for the change and rollback services; `docker rm -f honeygain honeygain-previous honeygain-next`; `nft delete table inet opi_honeygain`; `docker network rm honeygain-net`; delete the unit files and `/var/lib/honeygain-deploy`; `systemctl daemon-reload`. In the repository, revert in reverse order.

## Complexity Tracking

| Violation or addition | Why needed | Simpler alternative rejected because |
|---|---|---|
| Third tailnet-joined workflow | deploys to the Pi | a mode in `opi-tailscale.yml` mixes two secret sets and two golden files |
| Third image job | keeps the closed binary away from other images' artifact | the shared job lets it poison them |
| Container-less bump and CI apply jobs | need Docker, `git`, `gh`, systemd, nftables | dilu-runner has none |
| Private range literals in two files | the lock must name what it blocks and keep the old network | building them at run time hides them from the check and from review |
| QEMU action | proves the arm64 client starts | static checks do not |
| Supervisor and lock units | lock before first packet, fail closed, stay locked after a restore | Docker restart policy races the lock |
| Volume copy | AC-019 | a shared volume lets a bad release corrupt the old device state |
| `opi` environment | a branch workflow must not read the Pi token | any branch can read a repository secret |

## Infrastructure assessment

From the devops review of the first draft. No new paid service.

| Area | Decided |
|---|---|
| CI | new job `honeygain-apply` and new stub tests; `test` must stay under 10 minutes |
| Build and publish | new job `build-honeygain`, one more artifact and record; the existing Docker Hub account |
| Deploy | dispatch only; the OAuth and SSH keys of spec 022 |
| Pi | new supervisor, lock, change, rollback and boot units, one nftables table, one state folder; needs `nft_fib`, set, connlimit and cgroup memory support, checked by preflight |
| Capacity | container 0.25 CPU and 64 MiB, plus a bash supervisor polling every 5 s; 200 MB free disk; one image and volume copy kept. SD writes only at changes, reloads and exits |
| Monitoring | `health` line in `check` and `status`, plus the Honeygain dashboard. No scheduled Pi contact |
| Rollback | see Rollout and rollback |

| Devops finding | Disposition | Step, AC |
|---|---|---|
| 1 tests fail `public.sh` (blocker) | tests build addresses from fragments; the allow-list covers only the script and its golden copy (D3) | S3 |
| 2 supervisor not enabled (blocker) | enable, record, disable and delete on rollback | S3; AC-019, 026 |
| 3 no health signal (blocker) | `health` line, owner check schedule | S3, S4; AC-008, SC-004 |
| 4 QEMU action caches (blocker) | four pinned settings and rules | S1; AC-003 |
| 5 QEMU before buildx, name it in 2.5.0 | done; the amendment moved to S1 | S1; FR-020 |
| 6 usrmerged loader paths | real paths | S1; AC-003 |
| 7 refuse on bad states | `supervise` refuses; `lock` does not (see Threat model) | S3; AC-018, 026 |
| 8 restart storm, polling | `RestartSec=60`, `docker wait`, 5 s table poll | S3; AC-016 |
| 9 bump parameters | full list in S2 | S2; AC-033, 034 |
| 10 expired record | owner-approved publish dispatch | S4; AC-034 |
| 11, 12 old repo still deploys; checks not required | owner actions; `ci.yml` comment fixed | S2, rollout |
| 13 `feiyi-pins.sh` paths | added to both lists | S1; AC-005 |
| 14 harness addresses and order | harness rules | S3; AC-024, 026 |
| 15 removal steps | full list, no way back after confirm | S4; FR-011 |
| 22 size measurement | gate set from `docker save` numbers; registry sum reported | S1; AC-001 |

## Threat model

**Assets**: Honeygain account, home network, tailnet, root on the Pi, `BWS_ACCESS_TOKEN`. **Actors**: a hostile Honeygain release, a stranger whose traffic the client relays, a hostile upstream or base image, a pull request or branch author, another local user on the Pi.

| Security finding | Decided | Step, AC |
|---|---|---|
| H1 takeover rollback drops the lock | table kept, loaded before Docker (D5) | S3; AC-019, 024, 026 |
| M2 hostile volume tree | Volume safety | S3; AC-019, 032 |
| M3 unbounded volume | 5 minute check, stays stopped | S3; AC-010 |
| M4 egress interface unfiltered | forward chain (D7) | S3; AC-024 |
| M5 DoH on other ports | drop everything to `doh4` (D6) | S3; AC-023 |
| M6 container config drift | verify before start and every 60 s | S3; AC-022, 026 |
| M7 closed binary in the shared build job | `build-honeygain` with its own artifact | S1; AC-003, 005 |
| M8 bump review is blind | digests, date, re-push warning, libraries and sizes; bounded version parts | S2; AC-033 |
| M9 branch workflows can read the token | S5 and owner actions | S5; FR-016 |
| L10 exported secrets | unexported variables, `export -n` | S3, S4; AC-031 |
| L11 password hash in a label | compare `.Args` | S3; AC-014 |
| L12 router hairpin | owner action | rollout |
| L13 nftables stop | `PartOf`; manual flush accepted | S3; AC-026 |
| L14 SMTP, connection flood | drop TCP 25, cap 512 | S3; AC-024 |
| L15 SSH host key | owner action | rollout |
| L16 source routing | drop `lsrr`, `ssrr` | S3; AC-024 |
| L17 probe fidelity | script's own functions, counter, failing-lock case | S3; AC-022, 026 |

The script's output rules (fd redirect at start, change ID stripped from the log) are in Contracts "Script".

Two findings are applied with a limit:

- **M6**: the review asked for the configuration check on each poll. It runs before every start and every 60 s, because a `docker inspect` every 5 s costs CPU on the Pi, and changing a container's network needs Docker access, which already means root.
- **Devops 7**: the review asked `lock` to refuse on `rollback-failed` or `changing` as well. Only `supervise` refuses. Refusing to load the table would leave a restored container unlocked, against H1.

## Accepted risks

- **R1 Redistribution: accepted by the owner.** Honeygain's terms forbid republishing; the owner keeps public `sudtanj/honeygain` and accepts the risk of suspension or takedown. The build also uploads the image as a workflow artifact for one day. If the owner changes this later: a private repository needs a pull token on the Pi, a separate publish path and a pin job that trusts the record alone; building on the Pi publishes nothing.
- **R3** The DoH list is incomplete, and the client may reach DoH on a shared CDN address.
- **R4** The client is closed source and relays strangers' traffic from the home address. The home router's public address stays reachable until the owner turns off hairpin.
- **R5** Confirmation proves reachability, not earnings.
- **R6** A manual `nft flush ruleset` leaves up to 5 s without the lock. A restored old deployment has no supervisor, so it stays unlocked until the lock unit reloads. The same holds if that unit fails at boot.
- **R7** Password readable by local users on the Pi and in Docker's record (accepted in the spec).
- **R8** No test logs in. A new version's first proof is the dashboard.
- **R9** `-tou-get` may need the network (S1 finds out; fallback `-h`).
- **R10** Libraries come from `cc-debian13` while the client was built against upstream's Debian trixie; a mismatch would fail the smoke `RUN`.

R2 (the AdGuard secondary address) is closed by D1.
