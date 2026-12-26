# Research: CI to a GCP VM without public SSH

Date: 2026-12-26. Nothing here was run against GCP. Items marked unverified need one smoke run or a documentation check; plan.md lists the ones that block implementation.

## Options compared

Each option is judged against the constitution. "Output and exit code" means the job sees the script's output as it runs and fails when the script fails.

| # | Option | Output and exit code | Secrets (II) | Image and pin (I) | Cost | Complexity |
|---|--------|----------------------|--------------|-------------------|------|------------|
| 1 | IAP SSH with `gcloud compute ssh --tunnel-through-iap`, OS Login, Workload Identity Federation (WIF), in a job on the digest-pinned `google-cloud-cli` slim image | Streams output. Exit code passes through (unverified) | No GCP secret. WIF uses GitHub's OIDC token | Breaks I: job is not in dilu-runner. Needs an amendment and an allowlist. Image is about 241 MB compressed | IAP core features free (TCP forwarding not named explicitly, medium confidence). Cloud NAT only if the VM needs egress | Medium: one WIF pool and provider, one service account, two IAM bindings, one firewall rule, one job |
| 2 | Same command on the bare `ubuntu-24.04` host, no `container:` | Same as 1 | Same as 1 | Breaks I harder: the runner image floats and has no digest. Preinstalled gcloud and ssh are reported but unverified | Free | Lowest: no image to maintain, but nothing pins the tools. First spike in S0, because it avoids the container problems U6 and U7 |
| 3 | Stay in dilu-runner: Compute REST calls from `actions/github-script` that set `startup-script` metadata, reset the VM and read the serial port for the exit line | Polling. Output through the serial port, and the format is unverified. Exit line parsed from text | Needs credentials for the REST calls, so WIF is still needed | Keeps I | Free | High: reboots the VM on every run, so it is not a safe "presetup" for a running host; custom polling and parsing |
| 4 | VM Manager OS Config policies with exec resources | No stdout. Compliance state only (COMPLIANT, NON-COMPLIANT, UNKNOWN). Exec exit codes limited to 100 and 101. Runs under `/bin/sh`. Apply latency undocumented | Needs credentials to deploy the policy | Keeps I if applied by REST | Free for 100 VMs per billing account, then $0.003 per VM-hour | Medium to high: new service, asynchronous, hard to test |
| 5 | Static IAP client (third-party Go clients of an undocumented relay) plus a static ssh client inside dilu-runner | Streams. Exit code from ssh | Needs credentials, WIF or a key | Keeps I | Free | High: build and pin our own binaries against an undocumented protocol; weak sources |

Rejected on sight: `google-github-actions/ssh-compute`. It wraps the same gcloud and ssh, exposes stdout and stderr, but does not return the exit code.

## Decisions

### D1. Transport: IAP SSH with OS Login (option 1)

Decision: `gcloud compute ssh --tunnel-through-iap` to the one VM.

Rationale: it is the only option that gives synchronous output and an exit code, needs no key, and never opens port 22 to the internet. The firewall allows tcp:22 only from Google's IAP range (35.235.240.0/20). OS Login ties the SSH account to an IAM role, so no key lives in VM or project metadata.

Alternatives rejected: options 2 to 5 in the table. Option 2 is lowest effort but weakens Principle I further for no gain. Options 3 and 4 give weak feedback. Option 5 means owning unreviewed protocol code.

### D2. Authentication: WIF from GitHub OIDC

Decision: `google-github-actions/auth`, pinned by commit SHA, with `workload_identity_provider` and `service_account`. The provider's attribute condition is `assertion.repository_id=='<id>' && assertion.ref=='refs/heads/main' && assertion.environment=='vm'`.

Rationale: no long-lived key, and Principle II keeps its single secret. The repository ID is immutable, unlike the name, which can be reused after a rename or transfer. The ref condition refuses pull requests (ref `refs/pull/N/merge`) and forks even if the workflow file is edited. The environment condition is the third lock; see D11 for why it beats pinning `job_workflow_ref`.

Alternatives rejected: a service account key in GitHub secrets (breaks II and is long-lived); a key in Bitwarden (still long-lived, and the gcloud job has no `dilu-env`).

### D3. Job image: `google-cloud-cli` slim, pinned by digest

Decision: a separate job whose `container.image` is the slim variant of the Google Cloud CLI image, pinned `@sha256:...`, tag noted in a comment. The container runs with `options: --user root` and `HOME` set (U7).

Rationale: slim is the only variant listed with `openssh-client`, and it is Debian, so the runner's mounted node (needed by the `auth` action) works. Alpine is smaller (about 114 MB) but musl and the mounted glibc node are a known mismatch (unverified here). Both are far over dilu-runner's 64 MiB budget, so adding gcloud and ssh to dilu-runner is not an option. `ssh` needs a passwd entry for its uid, which the existing `--user 1001` of the dilu-runner job does not have in this image, so the job likely runs as root; root also leaves a root-owned workspace for the runner's cleanup (unverified).

First spike in S0: option 2, the bare hosted runner with no `container:`. It avoids U6 (OIDC variables in a container), U7 (uid and HOME) and the image pull. Its price is an unpinned image, which breaks Principle I harder. If the spike works, the owner chooses (spec decision 11); the recommendation stays the pinned container because the constitution asks for pins.

Alternatives rejected: put gcloud and ssh in dilu-runner (size budget, and it widens an image every job uses); alpine.

### D4. Where run settings live

Decision: five GitHub variables on the Environment `vm`: `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`, `GCP_WIF_PROVIDER` (the full provider resource name) and `GCP_SERVICE_ACCOUNT`. The job copies them into `env:` and the script uses `"$GCP_*"`. No `${{ vars.* }}` appears in a `run:` block, so a value cannot become shell syntax. The first step masks each value with `::add-mask::`, plus the project number cut out of the provider path.

Rationale: Principle II says every setting comes from Bitwarden, but the gcloud image has no `dilu-env`. The Bitwarden route needs a first job in dilu-runner that exports the values as job outputs. `dilu-env` masks what it loads, and GitHub drops any job output that contains a masked value, so the second job would receive empty strings. Passing them through an artifact would work but moves identifiers through a public artifact and adds an upload and a download for five strings. Variables are a native feature, hold no secret, keep the values out of the public repository files, and need no extra job. Scoping them to the Environment means only a job that deploys to `vm` can read them. Hardcoding in the workflow is the simplest, but the owner does not want real identifiers in the repo.

Cost of the choice: the amendment has to allow non-secret identifiers as variables and require masking where there is no `dilu-env`. Masking is partial; D8 lists what escapes. Owner decision 3 records it.

Alternatives rejected: Bitwarden through a first job (outputs dropped; artifact detour); hardcoding (identifiers in a public repo).

### D5. Trigger and concurrency

Decision: a job `vm-setup` in the existing `ci.yml`, with `needs: test`, `environment: vm`, `if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'`, and `workflow_dispatch` added to `on:`. The job carries `concurrency: { group: vm-setup, cancel-in-progress: false }` and `timeout-minutes: 15`.

Rationale: `needs: test` gives "tests first" without a second workflow or `workflow_run`. The `if`, the Environment's branch rule and the WIF conditions each block pull requests and other refs, so a mistake in one does not open access. On `workflow_dispatch` from a branch other than `main`, `test` runs on that branch and `vm-setup` is skipped. With `cancel-in-progress: false`, a newer run waits for the running job instead of killing it; GitHub cancels an older run that is still pending behind it, so an older commit's `vm-setup` can show as cancelled. That is safe because the newest run carries the newest script and the script converges to the latest `main`. Running on every push costs little because the script is idempotent. Fifteen minutes is far below IAP's one-hour idle drop.

Note that a GitHub cancel or timeout stops the local ssh only. The remote script keeps running, so the VM needs its own lock and time limit (D7).

Alternatives rejected: a separate workflow with a `paths:` filter (needs `workflow_run` to wait for tests, and a second file to keep in step with `tests/repo.sh`; it would avoid the cancelled status, and that is its only gain); `cancel-in-progress: true` (kills the local ssh mid-run).

### D6. Host key checking

Decision: set `enable-guest-attributes=TRUE` on the VM so the VM publishes its host keys, and let gcloud verify them. Pass `--strict-host-key-checking=yes` so the connection fails when the key is unknown or changed.

Rationale: through IAP the tunnel endpoint is Google, but the SSH session is still end to end with the VM, so the host key is the only proof that the session reaches the real VM. The container is fresh each run, so trust on first use would trust whatever answers every time. Failing closed costs one metadata setting.

Unverified: whether gcloud reads guest attributes with the roles planned, and whether `yes` works with the guest-attribute path in the current gcloud release. The smoke check V4 answers this. If it fails, the fallback is a pinned host key committed as a non-secret value, not `no`.

Alternatives rejected: `--strict-host-key-checking=no` (accepts any key).

### D7. Script delivery, completion signal, overlap and retries

Decision, delivery: stream the script over stdin and run it with `--command='sudo timeout -k 10 840 bash -c "$(cat)"'`. The remote shell reads the whole script into one argument first, so the script's own commands cannot swallow the rest of it by reading stdin. The alternative `sudo bash -s` runs the script as it reads it, and any command that reads stdin (package tools, `read`) eats the next lines. Because the script is one argument, it is limited to 128 KB (MAX_ARG_STRLEN), not the 2 MB total argument limit; the plan caps it at 64 KB.

Decision, truncation: the script file holds only comments, `main() { ...; }` and a last line `main "$@"`. Bash parses a compound command completely before running it, so a copy cut anywhere inside `main` is a syntax error and no statement runs. A copy cut after the closing brace defines the function and exits 0 without running it, which the next rule catches.

Decision, completion: the job passes only when the session exits 0 and the captured output has the line `vm-setup: ok` (both mandatory). The job step uses `shell: bash` (which adds `pipefail`) and pipes gcloud through `tee`, so gcloud's status survives the pipe. `gcloud compute ssh` hands the command to `ssh`, which returns the remote exit status, and ssh's own failures return 255; both are unverified through the IAP proxy (U1), and V2 runs `exit 7` from the owner's shell to check.

Decision, overlap: the first statement of `main` is `exec 9>/run/vm-setup.lock; flock -n 9 || { echo "vm-setup: busy"; exit 75; }`, and `timeout -k 10 840` wraps the remote command. A cancelled or timed-out GitHub job leaves the remote script running; the lock stops the next run from overlapping it, and the timeout bounds how long a hung script holds the lock. A child that inherits fd 9 keeps the lock after bash is killed, which is the safe direction. Busy fails the run (exit 75) and is not retried.

Decision, retries: the job step tries the ssh command up to 3 times, 15 seconds apart, only on exit 255 or a gcloud IAP 4xxx tunnel error, and only while the output has no `vm-setup: start` line. After `start` the script began, so a failure is reported and never retried. Messages stay separate: auth failure (its own step), tunnel or ssh failure, script failure, session lost after start, finished without the ok line, and busy. The 4xxx error format is unverified (U12).

Rationale: no file is left on the VM, nothing needs `scp`, and a dropped stream, a cancelled job and a flaky tunnel each end in a defined state.

Quoting inside `--command` is unverified; V2 covers it. A fallback is `gcloud compute scp` followed by `sudo bash /tmp/file`, which loses the no-file property.

Alternatives rejected: `sudo bash -s` (stdin hazard, runs partial scripts); base64 in the argument (same stdin pipe, more quoting); relying on the exit code alone (a truncated but complete function definition exits 0).

### D8. Public logs

Decision: the VM job has no `dilu-env`, so nothing is masked automatically; the job masks what it can. Its first step runs `::add-mask::` on each identifier it reads and on the project number cut from the provider path. The script sends all tool output to `/var/log/vm-setup.log` on the VM and writes only lines starting `vm-setup:` to the CI channel, file descriptor 3, which is the session's original stdout. It never runs with `set -x`, never prints the environment, and takes no secret from CI. If it ever needs a secret, the VM fetches it itself, by its own identity.

Values that can still leak, from gcloud and ssh rather than from the script:
- the instance's numeric ID, which gcloud writes into `known_hosts` lines and host key warnings (not known before the run, so it cannot be masked in advance);
- the OS Login user name `sa_<number>`, shown in the ssh command and connection messages (the number is the service account's unique ID, also not known in advance);
- the service account email and the project number, in the WIF path and in errors (masked from the variables);
- resource paths in gcloud errors, such as `projects/<id>/zones/<zone>/instances/<vm>` (masked piecewise, because each part is masked);
- the external IP, if gcloud prints it in a warning (unverified).

Masking cuts out exact strings, so a transformed form (a hash, a split value) is not covered. Owner decision 3 accepts the unmaskable ones. None of them is a secret, and the access controls do not depend on hiding them.

Rationale: Principle III. Masking cannot be complete here, so the script's output rule carries the weight: the owner reads the full log by SSH when a step fails; the CI log names the step and line.

Alternatives rejected: printing everything and trusting review (one mistake is public forever); uploading the log as an artifact (artifacts are public).

### D9. IAM scope

Decision: bind `roles/iap.tunnelResourceAccessor` and `roles/compute.osAdminLogin` on the single instance, and `roles/compute.viewer` at project level. Add `roles/iam.serviceAccountUser` on the VM's own service account if it has one.

Rationale: the two roles that grant access (the tunnel and root login) are then limited to this VM. `compute.viewer` is read-only and covers the instance, project metadata and guest-attribute reads that `gcloud compute ssh` makes; it may be broader than strictly needed, and V1 records the minimum that works. `osAdminLogin` gives root through `sudo`, so the identity is root on this VM: a malicious commit on `main` is root on the VM, which is why D11 exists.

Unverified: the per-instance binding syntax for `iap_tunnel`; and whether an instance-level `osAdminLogin` is enough once `compute.viewer` is present. Smoke V1 settles it; the fallback is project-level `compute.osAdminLogin` with the tunnel role still on the instance, or both at project level (owner decision 5).

Alternatives rejected: project-level login roles by default (reach every current and future VM).

### D10. Session key lifetime

Decision: pass `--ssh-key-expire-after=10m`, so the per-run key that gcloud registers in the service account's OS Login profile expires without a cleanup step.

Unverified: that the flag exists in the pinned gcloud version and that a service account may register keys under the planned roles (V1). Fallback: an `if: always()` step that removes the key with `gcloud compute os-login ssh-keys remove`.

### D11. Trust boundary: ruleset, Environment and the WIF condition

Decision: three controls together. A ruleset on `main` requires a pull request and the passing `test` check, blocks force push and deletion, and has no bypass actors. The job runs in the GitHub Environment `vm`, limited to `main`. The WIF attribute condition adds `assertion.environment=='vm'`.

Rationale: the CI identity is root on the VM, so whoever can land a commit on `main` runs code as root there. The ruleset controls who can land one. The Environment is a GitHub-side control the owner can tighten later (required reviewers) without touching GCP. The environment claim is in the token, so a job that does not deploy to `vm` cannot mint the credential, even from `main`. I chose it over pinning `job_workflow_ref` because that ties GCP to one workflow file path, so a rename becomes a GCP change, and it adds no review step. Both pass the same trust test (someone who can edit the workflow on `main` can change either), so the ruleset is what makes them meaningful.

Alternatives rejected: repository ID and ref only (any merged workflow edit mints the token); `job_workflow_ref` alone (see above).

## Facts and sources

- IAP TCP forwarding (https://docs.cloud.google.com/iap/docs/using-tcp-forwarding): firewall ingress tcp:22 from 35.235.240.0/20 (IPv6 2600:2d00:1:7::/64). The VM needs no external IP. Roles: `roles/iap.tunnelResourceAccessor`, and `roles/iam.serviceAccountUser` when the VM has an attached service account. Sessions drop after one hour idle. Not meant for bulk transfer. `--dry-run` prints the ssh command.
- WIF (https://github.com/google-github-actions/auth and https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-deployment-pipelines): needs `permissions: id-token: write`. Always set an attribute condition; prefer `repository_id` over the name. The `auth` action is a node24 action, writes `gha-creds-*.json` into the workspace, exports `GOOGLE_APPLICATION_CREDENTIALS` and `CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE`, and deletes the file in its post step. Run checkout first.
- OS Login (https://docs.cloud.google.com/compute/docs/oslogin/set-up-oslogin): `roles/compute.osAdminLogin` gives sudo, `roles/compute.osLogin` does not. Metadata `enable-oslogin=TRUE`; instance FALSE overrides project TRUE. With OS Login on, metadata SSH keys are ignored. Two-step verification is not enforced for service accounts. `gcloud compute ssh` generates and registers a per-run key.
- Cost: IAP core features free (medium confidence). Cloud NAT is needed only if the VM has no external IP and needs egress.
- GitHub drops job outputs that contain masked values (documented runner behavior).

## Unverified items

| ID | Item | Check | Blocks implementation |
|----|------|-------|-----------------------|
| U1 | Remote exit code reaches the shell through `gcloud compute ssh --tunnel-through-iap` | Quickstart V2: `--command='exit 7'` and read `$?` | Yes |
| U2 | `sudo bash -c "$(cat)"` quoting works through `--command` | Quickstart V2: stream a two-line script | Yes |
| U3 | Host key verification via guest attributes with `--strict-host-key-checking=yes` | Quickstart V4 | Yes |
| U4 | Roles needed at instance level (tunnel, login, reads of instance and project metadata, guest attributes), and the `iap_tunnel` binding syntax | Quickstart V1 | Yes |
| U5 | `--ssh-key-expire-after` exists and a service account may register keys | Quickstart V1 | No: fallback is a cleanup step |
| U6 | OIDC request variables reach steps in a custom container, and `auth` runs on the slim image's mounted node | First live run of the job | Yes, but only the first live run can show it |
| U7 | Container user: `ssh` needs a passwd entry for the uid, so the job probably must run as root, which conflicts with the `--user 1001` that checkout uses in the dilu-runner job | First live run | Yes |
| U8 | Canonical registry path and slim tag of the Google Cloud CLI image, and its digest | Documentation check on the day | Yes, at implementation |
| U9 | `gcloud` echoes project, instance and zone to the log; whether `auth` logs the provider and service account | First live run | No: owner decision 3 already accepts it |
| U10 | IAP TCP forwarding is free | Billing page | No |
| U11 | `flock` and `timeout` exist on the VM image (util-linux and coreutils) | Quickstart V2: run `command -v flock timeout` over the session | Yes |
| U12 | Format of gcloud's IAP tunnel error (4xxx code) that the retry rule matches | Quickstart V3: read the message from a failed run | No: exit 255 alone drives the retry until known |
| U13 | `gcloud compute instances network-interfaces get-effective-firewalls` syntax and output | Quickstart V6 | No: a full ingress rule listing is the fallback |
| U14 | A ruleset with no bypass actors and the Environment's branch rule can be created through `gh api` as written | Quickstart steps 7 and 8, check V8 | No: the owner can use the web settings |
