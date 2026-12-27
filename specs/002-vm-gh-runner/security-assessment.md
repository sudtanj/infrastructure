# Security assessment: feature 002, GitHub Actions runner on the free-tier VM

Date: 2026-12-27. Scope: threat model of the plan (spec, research, plan, tasks, quickstart) against `scripts/vm/setup.sh`, `.github/workflows/ci.yml`, feature 001 and the constitution. Nothing is built, so every finding comes from reading the plan and the current repository. The repository is public: this file uses placeholders only.

**Summary.** The design keeps the PAT off the VM and blocks the metadata server, but four gaps need a plan change before anyone builds it: a repository-level `BWS_ACCESS_TOKEN` that bypasses the `vm` environment, a metadata block with a boot-time race, job-writable runner state that lets one job persist and override the hooks, and a publish job that `workflow_dispatch` can run from any branch.

## Trust boundaries and assets

| Boundary | Crosses it | Asset behind it |
|----------|-----------|-----------------|
| Anyone on the internet to the public infra repo | Fork pull requests (`pull_request`, no secrets, approval needed), issues | Workflow logs (public) |
| Infra repo `main` to GitHub Environment `vm` | `BWS_ACCESS_TOKEN` | Bitwarden machine account: GCP deploy key, PAT, repo name |
| CI job to the VM | IAP SSH, OS Login admin (root via `sudo`) | Whole VM, runner credentials, Docker |
| CI job to the GitHub API | PAT with Administration write on the runner repo | Runner repo settings, registration tokens |
| Runner repo workflows to runner container | Arbitrary code as uid 10001 | Runner credentials, `/state`, work volume |
| Runner container to the host and network | Docker bridge, `DOCKER-USER`, shared kernel | Host root, metadata server, VPC peers, host sshd |
| `GITHUB_TOKEN` in the publish job to ghcr | `packages: write` | The image the VM pulls |

Secrets in play: `BWS_ACCESS_TOKEN` (CI), `GCP_SA_KEY` (CI memory), `GH_RUNNER_PAT` (CI memory), the one-hour registration token (CI memory, SSH stream, registration container), the runner's long-lived credentials (`/state`, same uid as jobs), the VM service account token (metadata server).

## Blockers (fix in the plan before build)

### B1. `BWS_ACCESS_TOKEN` is a repository secret, so the `vm` environment protects nothing

Evidence: the brief states it is a repository secret; `ci.yml` job `vm-setup` sets `environment: vm`, but a repository secret is readable by any workflow run in the repository, whatever its environment. Feature 001 planned an Environment secret limited to `main` (001 plan, "Settings", item 1 and Complexity row on the Environment).
Impact: a workflow on any same-repository branch (a stolen owner token, a compromised action in a branch workflow, a mistaken push) can print or exfiltrate the token. Before this feature that token reached the GCP deploy key. After it, the same token also reaches `GH_RUNNER_PAT`, which can take over the runner repository and register runners.
Fix: add `BWS_ACCESS_TOKEN` as a secret of Environment `vm`, set the environment's deployment branches to `main` only, delete the repository-level secret, rotate the Bitwarden machine-account token after the move (an older branch run may have seen it). Add to S8 an owner step to confirm the repository secret list is empty. Add `tests/repo.sh` coverage only for what text can show (`environment: vm` and the `if` guard); the secret location is an owner check in quickstart.

### B2. The metadata block has a boot race and a check that can pass when it should fail

Evidence: plan "Boot hook" and D6. The container uses `--restart unless-stopped`, so dockerd starts it at boot, before the `startup-script` that re-adds the `DOCKER-USER` rule. The only guard is the entrypoint probe "refuse when the metadata server accepts a TCP connect within 3 seconds".
Problems:
1. The probe treats "no connection" as safe. If the NIC or route is not up yet, the connect fails, the probe passes, the runner starts, and the network comes up before the rule exists. The same applies to a 3 second timeout.
2. The probe runs once per container start. If the rule disappears later (dockerd restart that rebuilds chains, a COS update path, an owner running `iptables -F`), a running container keeps going until the next CI run, and the `isolation` step only runs when CI runs.
3. Any job that reaches the metadata server gets the VM service account token and `ssh-keys`/`startup-script` metadata. With a default compute service account that can be Editor on the project (see R-SA below).
Fix:
- Close the window by construction: create the container with `--restart no`, and have `boot.sh` install the rule first, then `docker start gh-runner`. If the boot hook is absent the runner stays down (fail closed; the next CI run starts it). If you keep `unless-stopped`, treat the probe as the only control and fix points 1 and 2.
- Make the probe positive: pass only on an immediate refusal (connect returns in under about 1 second with ECONNREFUSED, which is what `REJECT` gives) after confirming general egress works (for example a connect to the DNS address the container uses). Exit 124 or "unreachable" fails closed.
- Run the same probe in `hooks/job-started.sh` and fail the job on exposure. The hook runs before any step, so a rule lost at runtime stops the next job.
- Keep the `isolation` step in `runner.sh`; add a `docker exec` probe for IPv6 (below).

### B3. Job-writable runner state lets a job persist and override the hooks

Evidence: plan "images/gh-runner contract". `/state` is a named volume mounted read-write into the run container. The entrypoint copies `.runner`, `.credentials`, `.credentials_rsaparams`, `.env` and `.path` from `/state` into `/home/runner` on every start. `/home/runner` (the runner install tree) is owned by uid 10001, the same uid that runs jobs. The hooks that wipe `_work` are root-owned, but the runner takes their paths from `ACTIONS_RUNNER_HOOK_JOB_*`, and the runner loads `.env` into its process environment.
Attack: a job writes `.env` in `/home/runner` or `/state` with `ACTIONS_RUNNER_HOOK_JOB_STARTED=/state/x.sh`, `LD_PRELOAD`, or `DOTNET_STARTUP_HOOKS`, or replaces `run.sh`, `Runner.Listener` or `Runner.Worker` in the container's writable layer. Container restarts keep the writable layer; replacement copies `.env` back from `/state`. The foothold survives the cleanup hooks, survives container restarts, runs inside every later job (reading that job's secrets) and stays after the owner deletes the malicious workflow. D10 lists "other jobs' files" but not this.
Fix:
- Do not persist or copy `.env` and `.path`. Generate them in the entrypoint from fixed text, or do without them; hook variables come from the image `ENV` only (verify the runner does not let `.env` override; remove the file in the entrypoint before `exec`).
- Mount `/state` read-only in the run container (`-v gh-runner-state:/state:ro`); only the registration container mounts it read-write. The runner does not rewrite its credentials in normal operation (confirm in U10).
- Make the runner install tree root-owned and not writable by uid 10001, with only `_work`, `_diag` and `_temp` writable. If the runner needs to write `.runner`/`.credentials` at runtime, mount them from the read-only volume by symlink instead of copying into a writable tree.
- In `job-completed.sh`, kill every process of the runner uid except the listener and worker tree (the plan only wipes files; D10 accepts a lingering background process). Use `/proc` iteration with builtins if `procps` is absent.
- Add `tests/image.sh` rules for these (no `.env` in the copy list, install tree ownership line, `:ro` flag in `runner.sh`, I8 extended).

### B4. The publish job can run from any ref through `workflow_dispatch`

Evidence: plan "Image workflow": `publish` runs on `push` to `main` "and `workflow_dispatch` on `main`". A dispatch lets the caller choose any branch; `on: workflow_dispatch` does not restrict the ref. The plan names no job-level guard.
Impact: a branch workflow with `packages: write` pushes an image from branch code to the same package. The VM pins by digest, so it will not pull it unprompted, but the digest bump flow trusts what is in the package, and a branch-built image carries a `sha-<12 hex>` tag that looks like a main build.
Fix: give `publish` `if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'`, set `push: branches: [main]`, and make `tests/repo.sh` require both strings. Set `persist-credentials: false` on the checkout in both image jobs. Keep `build` (pull request) with no `packages: write` and no login, as planned.

## Recommendations

High:

- **R-PRIV. Refuse to register on a public repository.** The helper makes one more call, `GET /repos/<repo>`, requires `"private":true`, and refuses when `GH_RUNNER_REPO` equals the infra repo. A runner on a public repository executes fork pull request code on the VM (GitHub's own guidance). The owner flips visibility by mistake once, and the next push to `main` would otherwise not notice. Needs only Metadata read, which the PAT has. Also add to the quickstart: runner repo Settings, Actions: fork pull request workflows disabled, forking disabled, default `GITHUB_TOKEN` read-only, only SHA-pinned actions allowed.
- **R-NET. Close the host and VPC paths from the container (replaces residual R5).** In `DOCKER-USER` and `INPUT`, add: `INPUT -i docker0 -m conntrack --ctstate NEW -j REJECT` (container to host sshd and any host listener; container DNS goes to the metadata resolver, not the host, so it keeps working), and `DOCKER-USER -d` the three RFC 1918 blocks (10/8, 172.16/12, 192.168/16) `-j REJECT` placed after an accept for the Docker bridge's own range if needed. A job otherwise scans the VPC and any default-network peers (`default-allow-internal` is typical). Keep the DNS exception for `169.254.169.254` UDP/TCP 53 and nothing else on that address: write the rule as `ACCEPT udp,tcp dport 53` then `REJECT` for all other traffic to `169.254.169.254` instead of rejecting only TCP 80 and 443, so a future port (for example the NTP or HTTPS endpoints on the same address) does not need a plan change. Update the `-C` state check to match.
- **R-V6. Pin the container to IPv4 and say so.** GCP's metadata server has an IPv6 address, `fd20:ce::254` (IPv6-only VMs; the AWS one, `fd00:ec2::254`, does not apply), and `metadata.google.internal` resolves to the IPv4 address on IPv4 and dual-stack VMs. Docker's default bridge has no IPv6, so this is closed today, but nothing in the plan keeps it closed. Add to the `isolation` step: no global or ULA address in `/proc/net/if_inet6` inside the container, and `docker network inspect bridge` shows `EnableIPv6` false. If it is ever on, mirror every rule with `ip6tables` and block `fd20:ce::254`.
- **R-PAT. Shorten and isolate the PAT.** The default one-year lifetime (spec open question 6) is long for a token that, with Administration write, can delete the runner repository, flip its visibility, add collaborators and deploy keys, change branch protection and mint registration tokens (code execution in the container). GitHub offers no narrower repository permission for runner endpoints on a personal account. Use at most 90 days with a calendar entry, keep the PAT in its own Bitwarden project, and give it a distinct machine account from the GCP key if you can accept the second `BWS_ACCESS_TOKEN` (constitution II allows one per pipeline; if you keep one, B1 matters more). Add the PAT charset check `^[A-Za-z0-9_]+$` in the helper before it builds the curl config line, so a value with a quote or newline cannot inject a config directive.
- **R-SA. Make the VM service account harmless, then verify it.** The plan adds no GCP resources and treats the metadata block as the only protection. Add a precondition to quickstart: `gcloud compute instances describe` shows the attached service account and scopes, and its project roles are empty or logging and monitoring writer only (not the default compute account with Editor). If it is the default account, replace it with a dedicated account with no roles and the two logging scopes (OS Login and IAP SSH do not need any role on the VM's own account). Then B2 failing costs a log-writer token, not the project. Feature 001 owns the IAM; record the result in its research file.

Medium:

- **Token handling in CI.**
  - Keep `printf` and `$(<file)` builtins as planned; the remote wrapper puts `RUNNER_REG_TOKEN` in the environment of `exec bash -c`. Unset it at the top of `main` before any child starts, and run the first `read` inside the wrapper with `set +x` forced (`set +x` costs nothing and covers an inherited `BASH_XTRACEFD` or `SHELLOPTS`).
  - `dilu-env` exports every key to the whole step, so `dilu-gcp-ssh`, the helper and curl inherit `GH_RUNNER_PAT` and `GCP_SA_KEY` in their environment. Copy the PAT into a plain shell variable, `unset GH_RUNNER_PAT`, and pass it back only to the helper call that needs it.
  - `::add-mask::` masks the exact string only. Never log a transformed form (URL-encoded, base64, truncated). Run `tests/runner-api.sh` with a stub that echoes the PAT in a header to prove the mask line precedes any output, as planned.
  - Curl: no `-L`, add `--proto =https`, never `-v` or `--trace`, no proxy variables honoured (`--noproxy '*'`), so the `Authorization` header cannot reach another host.
  - `sudo` logs the command line; the wrapper text is static and holds no token. Keep it that way: a test must fail if the token variable appears in a `--command` string.
  - The registration container prints `config.sh` output to `/var/log/vm-runner.log` (root only, mode 600). It may contain the runner repository URL. Pipe it through a filter that drops lines containing the repository value or send it to `/dev/null` on success, and do not enable COS log shipping for that file (fluent-bit tails the journal by default; the runner uses `--log-driver local`, which it does not read; check U-new below).
- **Supply chain, image.**
  - The runner tarball checksum in S2 was taken from a streamed download. Cross-check it against the SHA-256 in the GitHub release notes for that version and record both in research.md; a hash taken from the download proves only that the download matches itself.
  - Pin the build actions by SHA as planned and name the release tag in a comment. Set `provenance: false` knowingly: it removes the only machine-checkable link between a digest and a commit. If you want it back, `actions/attest-build-provenance` needs `id-token: write` and `attestations: write`, which the amendment forbids; record that trade-off in Complexity Tracking instead of leaving it implicit.
  - Run the smoke test with `--network none`, before the registry login step, with no volume. Do not use the `type=gha` cache in `publish` (cache poisoning from an earlier job writes into a published image); use it only in `build` or set `no-cache` for publish.
  - The ghcr package: set "Manage Actions access" to the one repository, role Write, nobody else; confirm no personal access token with `write:packages` exists in the owner's account.
  - Base image `debian:bookworm-slim` is digest-pinned, but `apt-get install` pulls current packages at build time. State a rebuild and bump cadence (monthly, or when Debian publishes a security fix to a package in the image) next to the 63-day runner update limit; both end up as the same pull request.
- **Digest bump flow.** The pull request edits one line of `runner.sh`. Add to the PR checklist: the digest must appear in the summary of a `publish` run on `main` for the commit named in the tag. A fork pull request cannot reach the VM (the job runs on `push` to `main` only), so the review is the control; add a `tests/image.sh` check that the digest regex matches and, in CI on `main` before the VM step, that `docker.io`/`ghcr.io` returns a manifest for the digest if the helper can do it without a Docker CLI (optional; the VM `docker pull` already fails on a missing digest).
- **Environment protection.** With B1 done, add the owner as a required reviewer on `vm`. A solo owner can approve their own run, so this is a pause that stops an unattended push (stolen session, bot) from silently reaching the key and PAT, not a second person. Keep `ci.yml` free of `workflow_dispatch` unless the job keeps `github.ref == 'refs/heads/main'` (quickstart Q2 mentions "two dispatches"; the current `if` skips them, so Q2 needs another way to rerun).
- **Container hardening available without new tools.** Add `--read-only` with `--tmpfs /tmp` and `--tmpfs /home/runner/_temp` once B3 puts the install tree out of reach (D11 defers it; B3 makes it cheap), keep Docker's default seccomp and AppArmor profile (do not pass `--security-opt apparmor=unconfined` or `seccomp=unconfined`; add them to the I8 forbidden list), add `--security-opt no-new-privileges` (planned) and `--ipc private` explicitly, and add `--cpus` and `--pids-limit` as planned. `--cap-drop ALL` already removes `CAP_NET_RAW`.
- **Boot hook source.** `startup-script` must hold the script text, not a URL, so no second supply path exists (a bucket or a raw URL that someone else can overwrite runs as root at every boot). The owner pastes the file; add a drift check to the quickstart (diff `describe` output against `boot.sh`). Anyone with `compute.instances.setMetadata` on the VM gets root; confirm the CI deploy account does not hold it.

Low:

- Egress is unlimited (R4): a hostile job can mine or run a proxy within the CPU cap and the 1 GB free egress. Keep `--cpus` and add a billing budget alert on the project.
- Keep README text that says jobs are trusted code of one repository; do not describe the runner as a sandbox.
- Add a `tests/repo.sh` rule that no workflow in the infra repo uses `runs-on` with `self-hosted` (the runner is registered to another repository and cannot take these jobs, but a future registration on the public repo would be silent).

## Answers to the brief's questions

1. **Reaching the host, metadata, other containers, credentials, persistence.**
   - Host: needs a kernel or runc escape (non-root, no caps, no-new-privileges, default seccomp, no socket, no mounts). Residual kernel risk (shared COS kernel). Host sshd and the VPC are reachable until R-NET.
   - Metadata: blocked for TCP 80 and 443 on IPv4 only after the rule exists. DNS on `169.254.169.254` port 53 stays reachable by design; it leaks VM and project names through internal DNS (low) and carries no credentials. The boot window and a probe that passes on "unreachable" are B2. IPv6 `fd20:ce::254` is unreachable while Docker has no IPv6 (R-V6). Host networking is forbidden by I8 and the `--network host` test.
   - Other containers: there are none (one container, no socket). The registration container shares `/state` for seconds and exits.
   - Registration credentials: the registration token never reaches the run container. The runner's own credentials are readable by any job (same uid); that grants impersonating this runner for this repository only (accepted; B3 stops them being used to alter the install).
   - Persistence: B3. Also lingering background processes until the container is replaced.
2. **Token exposure.** The plan's design holds up on the VM (stdin only, unset env, no `docker -e`, no `set -x`, fd 3 carries fixed text). Gaps: environment inheritance in CI, curl config injection, config.sh output in the log, `::add-mask::` exact-match limits (see Medium).
3. **Supply chain.** See B4 and the supply chain items: checksum provenance, `provenance: false`, cache in publish, ghcr access list, rebuild cadence, digest review.
4. **Abusing the public repo.** `pull_request` runs `test` only, with `contents: read` and no secrets; fork runs need approval and get a read-only token. `vm-setup` runs on `push` to `main` only. The remaining path is anything that reaches `main` or reads the repository-level `BWS_ACCESS_TOKEN` from another ref (B1). `workflow_dispatch` is not in `ci.yml` today; the image workflow adds one (B4). A PR to the image workflow runs the PR's Dockerfile on a hosted runner without secrets or login: acceptable.
5. **Least privilege.** PAT: one repository and Administration write is the minimum GitHub offers for repository runner endpoints; shorten life (R-PAT). VM service account: verify and replace (R-SA). The CI deploy account keeps feature 001's roles; it has root on the VM through `osAdminLogin`, so its key is as sensitive as the PAT. `GITHUB_TOKEN` in `publish` is scoped to `contents: read` and `packages: write`: correct.

## Residual risks (accepted if the above is done)

- Shared kernel: a container escape gives host root and the runner credentials. No gVisor or user namespace remap on COS e2-micro.
- A job sees the runner's credentials and can impersonate the runner for the runner repository until the owner re-registers (runbook Q7).
- PAT with Administration write: a Bitwarden or `main` compromise reaches repository takeover and code execution inside the container. Mitigated by B1, short life, the owner's GitHub audit log.
- `BWS_ACCESS_TOKEN` compromise reaches both the GCP deploy key (root on the VM) and the PAT.
- The runner stops after 63 days without an update (`--disableupdate`); security fixes in the runner or base image need a manual bump.
- Unlimited egress within the free-tier cost cap.
- Non-ephemeral runner: files outside `_work` that the hooks do not clear, and background processes, persist until container replacement.
- Public Actions logs show job names, step names and timing of `vm-setup`.

## New items for the unverified list

- U-A. The runner re-reads `.env` and ignores hook variables from it, or the file can be omitted: test by writing a `.env` with a different hook path in a throwaway container and watching which hook runs.
- U-B. The runner never rewrites `.credentials` or `.runner` while running (needed for `:ro` state).
- U-C. `iptables -C`/`-I` on COS uses the same backend (nft or legacy) as Docker; a rule in the wrong backend shows as present but does nothing. Check with a real container reaching the metadata address before and after, as U2 says, from inside a container, not only by listing rules.
- U-D. Whether COS logging (fluent-bit) reads `/var/log/vm-runner.log` or container logs. Check `systemctl status fluent-bit` and its config on the VM.
- U-E. Whether `ACTIONS_RUNNER_HOOK_JOB_STARTED` runs before the job's steps even when the job runs a container step or a Docker action (no socket, so it should not apply).

## Not covered

No live system was tested: nothing is built and the brief forbade Docker, gcloud and builds. I did not read `dilu-gcp-ssh`, `dilu-env`, `tests/*.sh` or the dilu-runner image, so claims about masking and stdin handling rest on the plan's description. I did not check the GitHub repository settings, the Bitwarden machine-account scope, the VM's attached service account, COS's iptables backend or dockerd flags, or the runner's file-loading behaviour; each is an owner or build-time check above. The devops assessment (`devops-assessment.md`) was not read.
