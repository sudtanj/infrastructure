# Implementation Plan: Honeygain on the Orange Pi, built here and deployed by hand

**Branch**: `opi-honeygain-plan` | **Date**: 2027-01-01 | **Spec**: [spec.md](spec.md) | **Tasks**: [tasks.md](tasks.md)

Status: draft, before the devops and security assessments (requests at the end). Research, data model and contracts live in this file, as in spec 022.

## Hard rules

1. Nobody dispatches `opi-honeygain.yml` until the owner says so, in `check` mode too. No agent contacts the Pi.
2. Pull request and push CI never contacts the Pi and never uses the Honeygain account.
3. No tracked file, log, summary, artifact or error message holds the email, password, device name or suffix, device ID, an owner address or a tailnet name.
4. Nobody merges step S1 before the owner answers the redistribution question (Open risks R1). A merge to `main` publishes the image.

## Decisions this plan takes that differ from the spec text

The lead or owner has to accept or reverse each one before S3.

| # | Spec says | Plan does | Why |
|---|---|---|---|
| D1 | AdGuard Family is `94.140.14.15` and `94.140.14.16` (FR-012, AC-022) | `94.140.14.15` and `94.140.15.16` | AdGuard's [provider list](https://github.com/AdguardTeam/KnowledgeBaseDNS/blob/master/docs/general/dns-providers.md) names that pair for Family Protection (read 2027-01-01). `94.140.14.16` is not on it; the old script has the typo or an unlisted address. The two values sit in one constant each in the script, smoke and tests. |
| D2 | One change set amends the constitution (FR-020) | One amendment (2.5.0) in S2; each later step adds only its own `tests/repo.sh` rules | Four shippable pull requests, one version bump. |
| D3 | The `tests/public.sh` allow-list grows "in that file only" | Two files: `scripts/opi/honeygain.sh` and its byte copy `tests/golden/honeygain.sh` | `tests/repo.sh` requires the golden copy to hold the same bytes. |
| D4 | `apply` fails when the image "reports another version" | The script reads the image label `org.opencontainers.image.version` | Nobody has found a version flag in the client. S1 looks for one and adds it to the smoke test if it exists. |

## Summary

Build `sudtanj/honeygain` here from the official client's three files on `distroless/static`, publish it for arm64 and amd64, and let a daily job propose upstream and base bumps. Deploy it with `scripts/opi/honeygain.sh`, an idempotent, self-reverting script modelled on `scripts/opi/tailscale.sh`, from a dispatch-only workflow. The network lock is an nftables table of its own, and a systemd supervisor is the only thing that starts the container.

## Technical Context

- **Execution Environment**: `docker.io/sudtanj/dilu-runner` by digest. Exceptions: the image jobs, the new bump job and the new CI apply job run on bare hosted runners. The Pi script uses the Pi's own tools.
- **Language**: bash 5.3 builtins in CI; bash on the Pi; one Dockerfile.
- **Secrets**: `HONEYGAIN_EMAIL`, `HONEYGAIN_PASSWORD`, `HONEYGAIN_DEVICE?`, and spec 022's `TAILSCALE_OAUTH_CLIENT_SECRET`, `OPI_TS_TAGS`, `OPI_TS_HOSTNAME?`, `OPI_SSH_USER`, `OPI_SSH_PASSWORD`, `OPI_SSH_PORT?`, `OPI_SSH_HOST_KEY?`.
- **Dependencies**: Docker, systemd, `nft`, `flock`, `sha256sum`, `od` on the Pi. One new action, `docker/setup-qemu-action`, pinned by SHA, with its binfmt image pinned by digest.
- **Storage**: `/var/lib/honeygain-deploy` (mode 700) and the `honeygain-data` volume.
- **Testing**: `tests/*.sh` in dilu-runner; `docker-images/honeygain/smoke.sh` in the image job; `tests/integration/honeygain-apply.sh` on a hosted runner.
- **Target**: Orange Pi Zero 3, `aarch64`, SD card.
- **Constraints**: 0.25 CPU, 64 MiB, 64 processes; 5 minute confirm window; planning machine runs no docker, make, go or heavy tests.
- **Scale**: one device, one container.

## Constitution Check

| Gate | Result |
|---|---|
| I. Runs in dilu-runner by digest | Violation until amended: a third joined workflow and two bare-runner jobs. Amendment 2.5.0 in S2 (Complexity Tracking). |
| II. Only the CI secrets Principle II names | Pass. Only `BWS_ACCESS_TOKEN`. Principle II gains one sentence: readers of the token also reach the Honeygain password. |
| III. Nothing private in public logs | Pass. Fixed output grammar, no container logs. |
| IV. Simplicity | Pass with the rows in Complexity Tracking. |
| V. Every criterion has a test | Pass. Test plan maps AC-001 to AC-038; 037 and 038 are live. |
| VI. Public repository | Violation until justified: private range literals in the script. Public AdGuard and DoH resolver addresses are allowed. |
| VII. Lean runs | Slower: S1 adds a QEMU step and a third image; S3 adds one parallel job and stub tests. Path filters on the image workflow stay. No new cache. |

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
| Base | `distroless/static-debian13:nonroot` plus the loader, `libc`, `libpthread`, `libdl` and `libgcc_s` copied from `distroless/cc-debian13`, both by digest | `cc-debian13` as the final base (ships the unused 35 MB); `base-nossl` (keeps `gconv`); libraries from the upstream image (last pushed 2025-12-04, so no security updates); `scratch` (no CA bundle or passwd maintenance) |
| arm64 execution (AC-003) | QEMU through `setup-qemu-action`, `RUN --network=none` in the Dockerfile | an arm64 runner (restructures `build` and its guard rules); a static `NEEDED` check (does not prove the client starts) |
| Per-image size cap | `docker-images/<name>/max-unpacked`, printed by `image-inputs.sh`, default 22,000,000 | raising the shared cap (weakens Tailscale); dropping the workflow check (loses a guard `tests/repo.sh` holds) |
| Network lock | own table `inet opi_honeygain`, one prerouting chain at priority `raw`, loaded atomically with `nft -f` | `DOCKER-USER` iptables rules (forwarded traffic only, miss the Pi itself, lost on flush, partial application possible); a second `input` chain (prerouting covers both paths); `--internal` network with a proxy (a new component) |
| Start order | container `--restart no`; `opi-honeygain.service` loads the lock, then starts the container and watches both | Docker restart policy plus a unit `After=docker` (the old race); a lock unit `Before=docker` with `RequiredBy` (a lock error would stop Docker, and Tailscale with it) |
| Change machinery | copy the patterns of `tailscale.sh` into `honeygain.sh` | a shared sourced library (the script travels on stdin; a library changes the Tailscale golden file and its workflow) |
| Password on disk | the SSH session creates the new container, stopped, after the timer is armed; no env file | an `env` file as in 022 (a copy to delete on every path) |
| Bump job | `honeygain-bump.sh` sources `tailscale-bump.sh`, which gains an image name parameter | a second copy of propose and pin logic; a step inside `tailscale-versions.yml` (one failure would hide the other) |

## Architecture

```text
image:   upstream + cc (libs) + static -> docker-images.yml -> sudtanj/honeygain@manifest -> honeygain-digest record
updates: honeygain-versions.yml -> bot/honeygain-version (pins) and bot/honeygain-image (Pi pin)
deploy:  opi-honeygain.yml -> device API -> dilu-ssh -> bash -s honeygain.sh
Pi:      change unit -> supervisor unit -> nft table -> container on honeygain-net
         rollback timer (300 s) and boot unit revert anything unconfirmed
```

## Project Structure

| Step | Files |
|---|---|
| S1 image | new `docker-images/honeygain/{Dockerfile,versions.env,tags,platforms,max-unpacked,smoke.sh,README.md}`, `tests/honeygain-image.sh`; change `.github/workflows/docker-images.yml`, `scripts/ci/{image-inputs,feiyi-pins}.sh`, `tests/{image-inputs,image-workflow,repo}.sh`, fixtures, `README.md` |
| S2 updates | new `scripts/ci/honeygain-bump.sh`, `.github/workflows/honeygain-versions.yml`, `tests/honeygain-bump.sh`; change `scripts/ci/{tailscale-bump,feiyi-io}.sh`, `.github/workflows/ci.yml` (`scope`), `tests/{tailscale-bump,repo}.sh`, constitution, `CLAUDE.md`, `README.md` |
| S3 script | new `scripts/opi/honeygain.sh`, `tests/opi-honeygain.sh`, `tests/integration/honeygain-apply.sh`; change `scripts/opi/tailscale.sh`, `tests/golden/tailscale.sh`, `tests/opi-tailscale.sh`, `tests/public.sh`, `tests/repo.sh`, `.github/workflows/ci.yml` (`honeygain-apply`), `README.md` |
| S4 workflow | new `.github/workflows/opi-honeygain.yml`, `scripts/opi/honeygain.image`, `tests/golden/{opi-honeygain.yml,honeygain.sh}`; change `tests/{repo,opi-honeygain}.sh`, `.specify/templates/plan-template.md`, `CLAUDE.md`, `README.md` |

**Structure decision**: the existing layout. No new top-level folder.

## Contracts

### Image

- `versions.env`: `HONEYGAIN_VERSION`, `HONEYGAIN_SHA256` (upstream index digest), `CC_SHA256`, `STATIC_SHA256`; hex without `sha256:`. The Dockerfile holds no literal version or digest.
- Final image: user `65532`, `HOME` and `WORKDIR` `/home/nonroot`, `LD_LIBRARY_PATH=/usr/lib`, entrypoint `/usr/local/bin/honeygain`, label `org.opencontainers.image.version`.
- Smoke in the build: `RUN --network=none ["/usr/local/bin/honeygain","-tou-get"]`. If `-tou-get` needs the network, use `-h`. No credential, ever.
- Sizes: `docker save | gzip | wc -c` at most 18,500,000 per platform; `docker export | wc -c` at most `max-unpacked`. After the first CI measurement, the same pull request lowers both to measured plus 5%.
- `platforms`: `linux/arm64`. `tags`: the version. Never `latest`.
- Publish record: artifact and summary line `honeygain-digest`, content `<version> sha256:<manifest> <commit sha>`, 30 days.

### Pin file `scripts/opi/honeygain.image`

One line: `docker.io/sudtanj/honeygain:<x.y.z>@sha256:<64 hex>`. The script, workflow, bump job and `tests/repo.sh` accept this shape only.

### Script

`bash -s -- check|apply|status`, `bash -s -- confirm <id>`; units call `change`, `rollback`, `lock`, `supervise`. Inputs as `OPI_IN_HONEYGAIN_EMAIL`, `OPI_IN_HONEYGAIN_PASSWORD`, `OPI_IN_HONEYGAIN_DEVICE` (the first two for `apply` only; `check` gets none) and `OPI_IN_IMAGE`.

Every printed line matches one of these, and nothing else reaches stdout or stderr:

```text
^opi-honeygain: preflight pass$
^opi-honeygain: preflight fail (arch|tools|systemd|docker|cgroup|firewall|disk|image|version|network|rollback-failed)$
^opi-honeygain: preflight fail input (HONEYGAIN_EMAIL|HONEYGAIN_PASSWORD|HONEYGAIN_DEVICE|IMAGE)$
^opi-honeygain: change (none|install|takeover|replace|repair)$
^opi-honeygain: note credentials-not-compared$
^opi-honeygain: version (deployed|target) ([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|unknown)$
^opi-honeygain: usage (none|memory-mib [0-9]{1,5} cpu-percent [0-9]{1,3}\.[0-9]{2})$
^opi-honeygain: state (idle|changing|awaiting-confirm|confirmed|rolled-back|rollback-failed)( change [0-9a-f]{16})?$
^opi-honeygain: warn (settle-failed|lock-repaired|cleanup-incomplete|tailscale-pending)$
```

Exit codes follow spec 022: 0 success, 10 preflight refusal, 11 rolled back, 12 rollback failed, 13 busy.

### State in `/var/lib/honeygain-deploy`

| Path | Content |
|---|---|
| `run.sh`, `lock.nft` | what the supervisor runs and loads |
| `change/{id,state,kind,run.sh,prev,warn}` | the change record; its own `run.sh`, so a rollback never runs the new supervisor code |
| `change/{run.sh.prev,lock.nft.prev,unit.prev,volume.prev}` | what ran before |
| `confirmed` | image references of the last confirmed change and the one before |

States: `changing -> awaiting-confirm -> confirmed`, or `-> rolled-back | rollback-failed` from either of the first two. A retried rollback may move `rollback-failed` to `rolled-back`. Writes are tmp, `sync`, rename, `sync`.

Containers: `honeygain` (running), `honeygain-next` (created, not yet in place), `honeygain-previous` (kept until confirm). Labels: `opi-honeygain.spec` is `sha256sum` over image, email, password, base name and the fixed limits; the old `honeygain.config` label marks a takeover.

### Network lock (AC-022 to AC-027)

Applies to `iifname "br-honeygain"` only; every other packet leaves the chain at the first rule. In order:

1. drop IPv6 (all of it; the network has none and the container gets `disable_ipv6`);
2. drop `fib daddr type { local, broadcast, multicast }` (the Pi on any address, including a public one);
3. drop IPv4 destinations in `0/8`, the three RFC 1918 blocks, `100.64.0.0/10`, `127/8`, `169.254/16`, `192.0.0.0/24`, `198.18.0.0/15`, `224/4`, `240/4`;
4. accept TCP and UDP 53 and 853 to the two AdGuard Family addresses;
5. drop every other TCP and UDP 53 and 853;
6. drop TCP and UDP 443 to the set `doh4`;
7. policy accept.

A drop in any nftables base chain is final and an accept is not, so the table can only tighten what Docker and Tailscale already allow. The file starts with `table inet opi_honeygain` and `delete table inet opi_honeygain` and then defines it, so `nft -f` replaces it in one transaction. Only a takeover rollback removes the table while a Honeygain container exists, and only after it has verified the old lock.

`doh4` (committed in the script): `1.1.1.1 1.0.0.1 1.1.1.2 1.0.0.2 1.1.1.3 1.0.0.3 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112 9.9.9.10 149.112.112.10 9.9.9.11 149.112.112.11 208.67.222.222 208.67.220.220 208.67.222.123 208.67.220.123 94.140.14.14 94.140.15.15 94.140.14.140 94.140.14.141 185.228.168.9 185.228.169.9 185.228.168.168 185.228.169.168 45.90.28.0/24 45.90.30.0/24 194.242.2.0/24 76.76.2.0/24 76.76.10.0/24 185.222.222.222 45.11.45.11 223.5.5.5 223.6.6.6 1.12.12.12 120.53.53.53 77.88.8.8 77.88.8.1`. The AdGuard Family addresses are not in it.

### Units

| Unit | Role |
|---|---|
| `opi-honeygain.service` | `After=docker.service opi-honeygain-boot.service`, `Requires=docker.service`, `PartOf=docker.service`, `ReloadPropagatedFrom=nftables.service`, `WantedBy=multi-user.target docker.service`. `ExecStartPre=run.sh lock`, `ExecStart=run.sh supervise`, `ExecReload=run.sh lock`, `ExecStopPost=` `docker stop honeygain`, `Restart=always`, `RestartSec=10`, `StartLimitIntervalSec=0` |
| `opi-honeygain-change.service` | the change, `RuntimeMaxSec=200` |
| `opi-honeygain-rollback.{timer,service}` | `OnActiveSec=300`, monotonic |
| `opi-honeygain-boot.service` | enabled while a change is pending; rolls back at boot |

`supervise` starts the container, then every 5 s checks that the container runs and that `nft list table` equals the listing taken at load. A missing or changed table stops the container and exits non-zero; the restart reloads the lock first. Worst case after someone flushes the ruleset by hand: 5 s of unlocked traffic (R6).

Nothing here makes Docker depend on the lock, so a lock failure leaves Tailscale and other containers running.

The boot unit is ordered before the supervisor, so a rollback that starts the supervisor must use `systemctl start --no-block`; a blocking start from inside the boot unit would deadlock. S3 tests a reboot during a pending replace with real systemd ordering (`systemd-analyze verify` plus starting the boot unit by hand).

### Change flow

`apply`, in the SSH session: read inputs, take `/run/opi-tailscale.lock` (shared with 022), refuse when either script has a pending change, preflight, classify. For `none`, stop. Otherwise pull by digest and check the label, then:

1. record `prev` (container and its restart policy, network present, lock kind, unit, volume present), write units and `change/run.sh`, enable the boot unit, start the rollback timer, write `changing`;
2. load the lock, create the network if missing, and for `install`, `takeover`, `replace`: `docker create` as `honeygain-next` with `--restart no` and the device name `<base>-<6 hex>`;
3. start the change unit and print `state changing change <id>`.

Change unit: stop the supervisor and the old container, set the old one's restart policy to `no`, rename it to `honeygain-previous`, copy the volume, rename `next` to `honeygain`, install `run.sh`, `lock.nft` and the unit, start it. Settle 20 s: same `StartedAt`, running, `RestartCount` 0, not `OOMKilled`, supervisor `NRestarts` 0. Then `awaiting-confirm`; else restore now.

`repair` (same container settings, lock or unit missing or different) takes the same path without `next`, keeping container and device name.

Confirm: lock, match the ID and `awaiting-confirm`, write `confirmed`, disarm, then remove `honeygain-previous`, `volume.prev`, images other than the last two confirmed, and after a takeover the old `honeygain-dns-lock` unit, script and `HONEYGAIN-DNS` iptables chain.

Rollback: stop change unit, take the lock, re-read state, stop the supervisor, remove `honeygain-next`. Restore the volume copy, `run.sh`, `lock.nft`, unit, name and restart policy, then start:

- previous was this script's: load `lock.nft.prev`, start its supervisor;
- previous was `infrastructure-tools`': delete the new table, run its lock script, verify the `DOCKER-USER` jump, then start the old container. If the jump is missing, leave it stopped and write `rollback-failed`;
- there was none: remove container, unit, table and the network this change created.

Every step is safe to run twice.

### Preflight (AC-009, AC-010)

`aarch64`; `docker`, `nft`, `systemctl`, `flock`, `sha256sum`, `od` present; systemd runs; Docker answers and reports a memory limit; `nft -c -f -` accepts the ruleset (checks `fib` and interval sets without applying); 200 MB free on Docker's data root and `/var/lib`; volume at most 50 MB; an existing `honeygain-net` has the old script's /29 subnet, bridge `br-honeygain`, no IPv6 and no foreign container; no `rollback-failed`; image: `check` uses `docker manifest inspect`, `apply` pulls and reads the label.

### Container flags

`--restart no --hostname <dev> --network honeygain-net --dns 94.140.14.15 --dns 94.140.15.16 --sysctl net.ipv6.conf.all.disable_ipv6=1 -v honeygain-data:/home/nonroot --read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=8m --cpus 0.25 --cpu-shares 256 --memory 64m --memory-swap 64m --oom-score-adj 500 --pids-limit 64 --cap-drop ALL --security-opt no-new-privileges --log-driver json-file --log-opt max-size=1m --log-opt max-file=1`, then `-tou-accept -email E -pass P -device <dev>`. No published port. None of it is configurable.

### Workflow `opi-honeygain.yml`

A copy of `opi-tailscale.yml` with: one phase, no `settings` or `ip`; script `scripts/opi/honeygain.sh`; pin `scripts/opi/honeygain.image`; `DILU_KEYS` as listed under Secrets; concurrency group `opi-health`; `timeout-minutes: 20`. It keeps the four-condition job `if:`, the first guard step, the checkout pin, `find_pi`, the output grammar filter, the masked change ID, the follow loop (status, then confirm over a new connection) and the cancelled-join cleanup. It validates email and password (non-empty, no newline) and the device name before any connection, and sends Honeygain values only for `apply`. The OAuth secret stays on the runner.

### Bump job

`honeygain-versions.yml`: cron `29 5 * * *` and `workflow_dispatch`, from `main`, `github.token` with `contents`, `pull-requests`, `actions` write, no secret, concurrency `honeygain-versions`.

1. Version: list tags of `honeygain/honeygain`, take the highest `^[0-9]+\.[0-9]+\.[0-9]+$` at or above the pin whose manifest has amd64 and arm64. Resolve its index digest and the two distroless digests. Write `versions.env` and `tags` on `bot/honeygain-version` when any of them differs. The body says merging accepts Honeygain's terms for that version. Dispatch `ci.yml` and `docker-images.yml image=honeygain`.
2. Pin: `bump_pin` from `tailscale-bump.sh` with image `honeygain`: only a digest from a `honeygain-digest` record of a successful `main` run, equal to the registry's `sha-<12>` tag, goes to `bot/honeygain-image`. It does nothing while `scripts/opi/honeygain.image` does not exist.

Unreachable or unreadable upstream: exit non-zero and push nothing. An older or platform-short newest version: notice, no push.

## Ordered steps and engineer briefs

S1 and S3 can run in parallel. S2 needs S1 merged (it reuses the publish record). S4 needs S1 published, S2 and S3 merged. Each step is one pull request. Common constraints for all four: public repository, placeholders only; no `set -x`; secrets never in a file, log or CI argv; never contact the Pi, dispatch a workflow or run `gh workflow run`; on the planning VM run only `bash -n`, `tests/public.sh`, `git`, `grep` and push to read CI; load the anti-slop and edge-case skills first.

### S1. Image and publishing (US1)

**Goal**: `sudtanj/honeygain` built, tested and publishable from this repository.

**Files**: row S1 above. Source: `infrastructure-tools` `builder-tools/honeygain/Dockerfile` (read only).

**Work**:

1. `Dockerfile`: `ARG`s before the first `FROM`; stages `upstream`, `libs` (cc), `base` (static), `rt-amd64`, `rt-arm64`, then `FROM rt-${TARGETARCH}`. The per-arch stages copy the loader to its interpreter path (`/lib64/ld-linux-x86-64.so.2`, `/lib/ld-linux-aarch64.so.1`); the last stage copies `libc`, `libpthread`, `libdl`, `libgcc_s` with `/usr/lib/*-linux-gnu/` wildcards, then the client and its two libraries, then the `RUN` smoke line.
2. `smoke.sh <image>`: for the image and `<image>-arm64`, export and check no shell, package manager, setuid or setgid file, user non-root, both size gates, label equals `HONEYGAIN_VERSION`; run amd64 with `--network none --cap-drop ALL --read-only ... -tou-get`. Keep the size comparison in a function a test can source (AC-001 boundary).
3. `check_size_text` in `feiyi-pins.sh` (one line, 1 to 9 digits, no leading zero, final newline); `image-inputs.sh` prints `maxsize N`.
4. `docker-images.yml`: SHA-pinned `setup-qemu-action` with `platforms: arm64` and a digest-pinned binfmt `image:`, in `build` only; the arm64 cap comes from `maxsize` (default 22000000, reset per image in the loop); `publish` writes `honeygain-digest` beside `tailscale-digest`.
5. Extend `tests/repo.sh` (record upload row for `honeygain-digest`, fixtures) and `tests/image-workflow.sh` (per-image cap, honeygain manifest and record, one platform failing).

**Accept**: AC-001 to AC-006. Tailscale, gh-runner and feiyi build and publish as before. The pull request body reports measured sizes per platform against the table in Research.

**Tests**: `tests/honeygain-image.sh` (no literal pins; `tags` equals `HONEYGAIN_VERSION`; `--network=none` on the smoke line; 18,500,000 passes and 18,500,001 fails), `tests/image-inputs.sh` size rows, image job in CI.

**Merge gate**: owner answer on R1, and owner action 2 (stop `infrastructure-tools` publishing the same repository).

### S2. Daily updates and governance (US5)

**Goal**: version and pin pull requests; the one constitution amendment.

**Files**: row S2.

**Work**: parameterise `tailscale-bump.sh` (`image_name`, used by `bump_propose`, `bump_pin`, the record artifact name and the pin line) with no change in Tailscale behaviour; `honeygain-bump.sh` sources it and defines its own version step; `io_*` wrappers for Docker Hub tags and digests; `scope` job branches `bot/honeygain-version` (non-empty subset of `versions.env`, `tags`) and `bot/honeygain-image` (exactly the pin); generalise `tv_wf_rules` for the second checker; constitution 2.5.0: third joined workflow and its golden pair, container-less jobs `check` of `honeygain-versions.yml` and `honeygain-apply` of `ci.yml`, and the Principle II sentence about the Honeygain password.

**Accept**: AC-033, AC-034, AC-035. No merge call anywhere.

**Tests**: `tests/honeygain-bump.sh` with every `io_*` stubbed: same, newer, older, re-pushed digest, new base digest, tag with shell characters, missing arm64, unreachable, unreadable, record and registry disagree, no pin file, merge stub never called. Existing `tests/tailscale-bump.sh` stays green unchanged except for the new variable.

### S3. Pi script and real lock test (US2, US3)

**Goal**: `scripts/opi/honeygain.sh`, proven with stubs and with real Docker, systemd and nftables.

**Files**: row S3. Start from `infrastructure-tools` `bash-scripts/init-honeygain.sh` for flags and takeover, and from `scripts/opi/tailscale.sh` for structure (`io_*` functions, `say`, record, `write_state`, units, `run_script`, confirm, rollback, sourced-or-`bash -s` guard).

**Work**: the Contracts above. Also add the honeygain pending check to `tailscale.sh` `apply` and `api_phase` (read `change/state` of honeygain; busy exit 13) with its golden copy. `tests/public.sh`: a second allow-list for the two files in D3 holding the three RFC 1918 blocks and the old script's /29, with self-test rows that a host address still fails there and the literals fail elsewhere. `ci.yml` job `honeygain-apply` (`ubuntu-24.04`, `contents: read`, no secret, `timeout-minutes: 20`) plus its `tests/repo.sh` rules, and a rule that only the opi workflow and this job name the script.

**Accept**: AC-007 to AC-027, AC-031, AC-032, AC-036.

**Constraints specific here**: no container log, host name, address or API body is printed; password never written to a file; the script never removes the nft table while a Honeygain container exists, except on takeover rollback after the old lock is verified; `honeygain.sh` must not contain text `tests/tailscale-image.sh` reads as a Tailscale CLI call.

**Tests**: see the test plan.

### S4. Workflow, pin and docs (US4)

**Goal**: the owner can dispatch `check` and `apply`.

**Files**: row S4. The pin comes from the `honeygain-digest` record of S1's publish, never from the version tag.

**Work**: the workflow contract; golden copies; `tests/repo.sh`: third entry in `check_tailnet_name`, `ots_rules`-style shape check for the new workflow (trigger, `if:`, guard step, no `${{ }}` in `run:`), golden and pin checks, old-image rule; README with the dashboard check, console or LAN restore steps (FR-011) and the weaker-rules warning about `infrastructure-tools`; `CLAUDE.md` names the third joined workflow and "never dispatch".

**Accept**: AC-028 to AC-031 (workflow side), FR-016 to FR-018.

**Tests**: `tests/opi-honeygain.sh` runs the workflow's `run:` blocks against stubbed `dilu-ssh` and API, as `tests/opi-tailscale.sh` does; `tests/repo.sh` mutation fixtures.

## Test plan (qa)

| AC | Where | What must be shown |
|---|---|---|
| 001 | `smoke.sh`, `tests/honeygain-image.sh` | 18,500,000 passes, one more fails; both platforms |
| 002, 003, 004 | `smoke.sh`, Dockerfile `RUN`, text test | listing clean, non-root; a removed library fails the build (try once in the S1 pull request, then revert); `--network=none`, no credential |
| 005, 006 | `tests/image-workflow.sh`, `tests/repo.sh` | two platforms, version and `sha-` tags, record, no `latest`; a failed platform gives no manifest and no record |
| 007, 008 | stub | `check` calls no writing `io_*`; each `change` kind; usage numbers; `note credentials-not-compared` |
| 009, 010 | stub | one case per preflight code; 199 fails, 200 passes |
| 011, 012 | stub, workflow blocks | missing and newline values stop before `dilu-ssh`; 56 passes, 57 and `a b` fail; empty uses host name |
| 013 to 015 | stub | 6 hex suffix equals hostname and `-device`; converged restarts nothing; changed password replaces, volume kept, never two running |
| 016 | stub, CI | exit, restart, OOM in the settle window for install, takeover, replace |
| 017, 018 | stub with fake clock, CI | 299 s confirm keeps, 301 s rolls back; kill after every step of `apply` and `change`; boot rollback |
| 019, 020 | stub, CI | each previous kind restored; failed restore leaves no unlocked container and keeps data |
| 021 | stub | second run busy; Tailscale pending blocks honeygain and the reverse |
| 022 to 025, 027 | `honeygain-apply.sh` | hermetic targets: a network namespace on the runner holds the AdGuard addresses, one `doh4` address, private, shared-range and link-local addresses and one ordinary public address, reached through the runner by route. A probe container on `honeygain-net` gets through or not as the AC says; the runner itself and a second container still reach all of them; with AdGuard's listener down, name lookup fails |
| 026 | `honeygain-apply.sh` | `systemctl restart docker`: table present before the container's `StartedAt`; with a broken `lock.nft` the container stays stopped and Docker stays up; `nft flush ruleset` stops the container within 10 s |
| 028, 029 | `tests/repo.sh` | mutated workflow, script, extra joined file, non-owner, non-main all fail |
| 030, 031 | stub | four bad device lookups end before SSH; sentinel email, password, device, suffix, address and log text never appear in output or CI argv |
| 032 | stub, CI | no file under the state folder or `/run` holds the sentinel password in any terminal state or after boot rollback; `honeygain-next` absent |
| 033 to 035 | `tests/honeygain-bump.sh` | listed under S2 |
| 036 | CI | install, takeover of a deployment made by a copy of the old script's commands, confirm, missed confirm, failing container |
| 037, 038 | live, owner | one new active device within 30 minutes; at most 40 MiB and 2% CPU after 10 minutes |

The stand-in image in CI is a digest-pinned BusyBox with a script entrypoint that accepts the client's flags and sleeps or exits on demand, pushed to a local registry. The harness overrides `io_arch`, `image_re` and `confirm_secs` only.

## Invariants (property tests)

1. After any prefix of `apply`, `change` or `rollback`, followed by a boot, at most one of `honeygain`, `honeygain-previous`, `honeygain-next` runs.
2. No state in which a Honeygain container runs lacks a lock: either the nft table or, for a restored old deployment, the `DOCKER-USER` jump.
3. Every output line matches the grammar, whatever any device command prints.
4. No output, state file, unit file or CI argv contains the password or the device suffix.
5. `rollback` run any number of times ends in the same state as once.
6. `apply` twice with the same inputs: the second reports `change none` and calls no writing command.
7. For any destination and port, the ruleset's verdict for `br-honeygain` traffic is accept only if the destination is public, and not DNS outside AdGuard, and not 443 to `doh4`.
8. Traffic on any other interface gets no drop from this table.
9. `check` performs no write for any device state.
10. A pin line is accepted by script, workflow and `repo.sh` if and only if it has the one shape.

## Failure modes

| Step | What can fail | Detection | Behaviour | Test |
|---|---|---|---|---|
| Build | upstream adds a library | smoke `RUN` fails | nothing publishes; PR red | 003 |
| Build | binfmt or QEMU fails | build error | image marked failed; others go on | image-workflow |
| Publish | one platform push fails | digest check | no manifest, no record | 006 |
| Bump | registry down or odd answer | exit code, regex | red, no push | 035 |
| Pin | record and tag disagree | compare | red, no proposal | 034 |
| Lookup | device offline or ambiguous | `find_pi` | red before SSH | 030 |
| Preflight | old subnet or bridge differs | inspect | `fail network` | 009 |
| Arm | timer or unit write fails | exit code | `rolled-back`, nothing changed | 018 stub |
| Create next | wrong flag or disk full | exit code | restore now | 018 stub |
| Lock load | kernel lacks `fib`; `nft -f` fails | preflight `-c`; exit code | container not started | 026 |
| Start | client exits (bad credentials) | settle | restore | 016 |
| Settle passes, client idle | no signal | dashboard only | stays (R5) | 037 |
| SSH drops, run cancelled | none needed | timer | confirm or rollback | 018 |
| Reboot or power loss | pending state at boot | boot unit | roll back | 018 |
| Ruleset flushed | `nft flush ruleset` | supervisor poll | stop, reload lock, restart | 026 |
| Docker restart | daemon restarts | `PartOf` | supervisor restarts after Docker | 026 |
| Rollback | old lock cannot come back | jump check | stopped, `rollback-failed`, data kept | 020 |
| Cleanup at confirm | a remove fails | exit code | `warn cleanup-incomplete`, state stays confirmed | stub |

## Pre-mortem

It shipped and broke. The five likeliest causes:

1. **The client needs something the small image dropped** (a file or `dlopen` that only a login reaches). Prevention: dependency closure measured above, settle check, automatic rollback on exit; a silent idle client shows only in the dashboard (AC-037), so the owner checks it on the first `apply` and after each version bump.
2. **The lock blocks something the client needs** (local discovery, a DoH bootstrap in `doh4`, IPv6). Prevention: rollback covers a crash; AC-037 covers silence. Fix by a reviewed list change, never a run-time option.
3. **The Pi's firewall or Docker differs from the runner's** (no `nft_fib`, legacy iptables, `live-restore`). Prevention: `check` first, `nft -c` preflight, own table independent of the iptables backend.
4. **Honeygain bans or rejects** (redistribution, exit node address, many stale devices). Prevention: R1 decided before publish; dashboard check after the first deploy.
5. **Rollback of a takeover meets an old deployment in a shape the script did not expect** (hand-edited, other subnet, missing lock script). Prevention: preflight refuses unknown network shapes; `check` runs first; `rollback-failed` keeps everything and the README gives console steps.

## Edge cases (feiyi-edge-cases)

| Group | Items |
|---|---|
| Inputs | empty, newline, 56/57 characters: handled (011, 012). Unicode in device name: rejected by the pattern. Unicode or shell characters in password: passed as one quoted argv item, stub row. Malformed registry, API and pin data: handled (030, 035, pin shape). Duplicates: several matching devices refused (030). |
| State | first install, takeover of older data, crash mid-change, partial failure, retry: handled (014 to 020, invariants 1, 5, 6). |
| Time and concurrency | double run, cross-script lock, monotonic timer, confirm against timer race (both take the flock), timeouts on every `docker`, `nft`, `systemctl` and API call: handled (017, 021). Wall clock: only the device key expiry on the runner, as in 022. |
| Resources | disk 199/200 MB, volume cap 50 MB, logs 1 file of 1 MB, one previous container and volume copy, images pruned to two, 64 MiB memory: handled (010, 038). |
| Permissions | owner-only dispatch, root script behind golden copy, client values re-validated on the Pi: handled (028, 029, 031). `ps` shows the password: accepted by the spec. |
| UI | run form's one choice input: applies. Empty, loading and offline states: N/A, no UI; an offline Pi ends red (030). |

## Rollout and rollback

1. Owner: decide R1, stop `infrastructure-tools` publishing and deploying, check Bitwarden keys and the Docker Hub token.
2. Merge S1; confirm the manifest reads without login and note the record.
3. Merge S2, then S3, then S4.
4. Owner, with console or LAN access ready: dispatch `check`, read the report, dispatch `apply`, look for one new device in the dashboard, run `check` after 10 minutes for SC-002 and SC-003.

Rollback: on the Pi, automatic before confirm. After confirm, revert the pin pull request and `apply` again. To remove the feature on the Pi by hand: `systemctl disable --now opi-honeygain`, `docker rm -f honeygain`, `nft delete table inet opi_honeygain`, `docker network rm honeygain-net`. In the repository, revert in reverse order; deleting the pin file stops the pin job.

## Complexity Tracking

| Violation or addition | Why needed | Simpler alternative rejected because |
|---|---|---|
| Third tailnet-joined workflow | deploys to the Pi | a mode in `opi-tailscale.yml` mixes two secret sets and two golden files |
| Container-less bump job and CI apply job | need Docker, `git`, `gh`, systemd, nftables | dilu-runner has none |
| Private range literals in two files | the lock must name what it blocks and keep the old network | building the strings at run time hides them from the check and from review |
| Public resolver addresses in the repo | the lock | none |
| QEMU action | proves the arm64 client starts | static checks do not |
| Supervisor unit | lock before first packet, fail closed | Docker restart policy races the lock |
| Volume copy | AC-019 | keeping the volume shared lets a bad release corrupt the old device state |

## Open risks

- **R1 Redistribution (owner decision, blocks S1 merge).** Honeygain's terms forbid republishing; a public `sudtanj/honeygain` does that. The default here is the owner's: public Docker Hub. The build also uploads the image as a workflow artifact of a public repository for one day on `main`.
  **Private alternative**: the pin file and its shape stay. Change: make the repository private; give the Pi a read-only pull token (new Bitwarden key, sent on stdin, `docker login` into a temporary config that the script deletes); skip the anonymous inspect for this image; let the pin job trust the publish record alone (it holds no secret to ask a private registry); keep the image out of the shared artifact, which means a separate publish path. That last item makes the switch more than a one-line change. A third option, building on the Pi from the official image, publishes nothing and drops S1 publishing and the pin job.
- **R2** AdGuard secondary address (D1). If the owner wants `94.140.14.16` anyway, it is one constant, with unknown filtering behind it.
- **R3** The DoH list is incomplete, and the client may speak DoH to a shared CDN address. DoH over other ports is open.
- **R4** The client is closed source and relays strangers' traffic from the home address. The public address of the home router stays reachable from the container (hairpin), including anything the router forwards.
- **R5** Confirmation proves reachability, not earnings.
- **R6** A manual `nft flush ruleset` leaves up to 5 s without the lock.
- **R7** Password readable by local users on the Pi (accepted in the spec).
- **R8** No test logs in. A new version's first proof is the dashboard.
- **R9** `-tou-get` may need the network (S1 finds out; fallback `-h`).
- **R10** Libraries come from `cc-debian13` while the client was built against upstream's Debian trixie; a glibc mismatch would fail the smoke `RUN`.

## Devops assessment request

Check and report required changes, each with the step it belongs to:

1. **Image workflow**: `setup-qemu-action` plus a digest-pinned binfmt image in the secret-free `build` job. Acceptable under the constitution's image-job exception? Runtime and disk cost for PRs that build all images? `RUN --network=none` under `buildx --load` on the default builder.
2. **Dockerfile**: the per-arch loader copy onto `distroless/static-debian13` (symlinked `/lib` and `/lib64`), wildcard `COPY`, glibc version match with the client, missing files a Go binary with glibc needs (`nsswitch.conf`, CA path, tzdata).
3. **Publish**: repository permission of the Docker Hub token for `sudtanj/honeygain`, tag collisions with `infrastructure-tools`' `v0.1.x` and `latest`, the second digest artifact, the one-day `images` artifact given R1.
4. **Bump job**: Docker Hub tag API limits for anonymous callers, sourcing `tailscale-bump.sh` without changing Tailscale behaviour, cron clash, the auto-dispatch of a publish when the version tag is missing (it would publish without a person if the pin file exists).
5. **Pi**: Armbian or Orange Pi OS kernel support for `nft_fib_inet`, interval sets and cgroup memory limits; coexistence with Docker's iptables and tailscaled's nftables; `nftables.service` presence and `ReloadPropagatedFrom`; SD card writes from the 5 s supervisor poll and the volume copy.
6. **Units**: ordering between boot rollback, supervisor and Docker; `PartOf` with `live-restore`; `Restart=always` storms; the 300 s budget against pull, create, settle and the CI poll.
7. **CI job**: can a hosted runner run the network-namespace target set beside Docker's own FORWARD rules; run time within 20 minutes; effect of the new stub test on the 10 minute `test` job.

## Security threat-model request

Assets: Honeygain account, home network, tailnet, root on the Pi, `BWS_ACCESS_TOKEN`. Actors: a hostile or compromised Honeygain release, a stranger whose traffic the client relays, a hostile upstream or distroless image, a pull request author, another local user on the Pi. Check and rank:

1. **Lock bypass** from inside the container: IPv6, link-local, ARP or L2 to the bridge, broadcast, IP options, IPv4-mapped forms, fragments, ICMP to the Pi, the router's public address (R4), DoH and DoQ outside the list, Docker's embedded resolver path (does dockerd ever forward from the host namespace, which the table would miss?).
2. **Fail-open windows**: boot order, Docker restart, unit failure, ruleset flush, takeover rollback that deletes the new table.
3. **Secrets**: password in `docker create` argv and `docker inspect`, `honeygain-next` lifetime, the spec label hash as an offline password check for a root reader, dockerd or journal logging of create arguments, the volume copy's content.
4. **Public output**: can any device command, `dilu-ssh` error or `docker stats` value get past the grammar filter, including workflow commands (`::add-mask::`, `::error`)?
5. **Supply chain**: the bump job reads tags from an upstream it does not control; a poisoned version reaches the Pi after two human merges and one `apply`. Is the pull request text enough for the reviewer? The QEMU image and action pins. Running the closed binary during build and smoke in the job that produces the publish artifact for every image.
6. **Third joined workflow**: one more reader of `BWS_ACCESS_TOKEN`; is the owner-only guard plus golden copy enough?
7. **D1**: confirm the AdGuard Family addresses from an independent source.
