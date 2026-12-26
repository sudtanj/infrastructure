# Research: CI to a GCP VM without public SSH

Date: 2026-12-26. Nothing here was run against GCP. Items marked unverified need one smoke run or a documentation check; plan.md lists the ones that block implementation.

## Options compared

Each option is judged against the constitution. "Output and exit code" means the job sees the script's output as it runs and fails when the script fails.

| # | Option | Output and exit code | Secrets (II) | Image and pin (I) | Cost | Complexity |
|---|--------|----------------------|--------------|-------------------|------|------------|
| 1 | IAP SSH with `gcloud compute ssh --tunnel-through-iap`, OS Login, Workload Identity Federation (WIF), in a job on the digest-pinned `google-cloud-cli` slim image | Streams output. Exit code passes through (unverified) | No GCP secret. WIF uses GitHub's OIDC token | Breaks I: job is not in dilu-runner. Needs an amendment and an allowlist. Image is about 241 MB compressed | IAP core features free (TCP forwarding not named explicitly, medium confidence). Cloud NAT only if the VM needs egress | Medium: one WIF pool and provider, one service account, two IAM bindings, one firewall rule, one job |
| 2 | Same command on the bare `ubuntu-24.04` host, no `container:` | Same as 1 | Same as 1 | Breaks I harder: the runner image floats and has no digest. Preinstalled gcloud and ssh are reported but unverified | Free | Lowest: no image to maintain, but nothing pins the tools |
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

Decision: `google-github-actions/auth`, pinned by commit SHA, with `workload_identity_provider` and `service_account`. The provider's attribute condition is `assertion.repository_id=='<id>' && assertion.ref=='refs/heads/main'`.

Rationale: no long-lived key, and Principle II keeps its single secret. The repository ID is immutable, unlike the name, which can be reused after a rename or transfer. The ref condition refuses pull requests (ref `refs/pull/N/merge`) and forks even if the workflow file is edited.

Alternatives rejected: a service account key in GitHub secrets (breaks II and is long-lived); a key in Bitwarden (still long-lived, and the gcloud job has no `dilu-env`).

### D3. Job image: `google-cloud-cli` slim, pinned by digest

Decision: a separate job whose `container.image` is the slim variant of the Google Cloud CLI image, pinned `@sha256:...`, tag noted in a comment.

Rationale: slim is the only variant listed with `openssh-client`, and it is Debian, so the runner's mounted node (needed by the `auth` action) works. Alpine is smaller (about 114 MB) but musl and the mounted glibc node are a known mismatch (unverified here). Both are far over dilu-runner's 64 MiB budget, so adding gcloud and ssh to dilu-runner is not an option.

Alternatives rejected: put gcloud and ssh in dilu-runner (size budget, and it widens an image every job uses); the bare runner host (D1, option 2); alpine.

### D4. Where run settings live

Decision: five GitHub repository variables: `GCP_PROJECT_ID`, `GCP_ZONE`, `GCP_VM_NAME`, `GCP_WIF_PROVIDER` (the full provider resource name) and `GCP_SERVICE_ACCOUNT`.

Rationale: Principle II says every setting comes from Bitwarden, but the gcloud image has no `dilu-env`. The Bitwarden route needs a first job in dilu-runner that exports the values as job outputs. `dilu-env` masks what it loads, and GitHub drops any job output that contains a masked value, so the second job would receive empty strings. Passing them through an artifact would work but moves identifiers through a public artifact and adds an upload and a download for five strings. Repository variables are a native feature, hold no secret, keep the values out of the public repository files, and need no extra job. Hardcoding in the workflow is the simplest, but the owner does not want real identifiers in the repo.

Cost of the choice: the amendment has to allow non-secret identifiers as variables. And the values will appear in the public log, because gcloud prints the instance and project on its own and the second job has no masking (see D8). Owner decision 3 records this.

Alternatives rejected: Bitwarden through a first job (outputs dropped; artifact detour); hardcoding (identifiers in a public repo).

### D5. Trigger and concurrency

Decision: a job `vm-setup` in the existing `ci.yml`, with `needs: test`, `if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'`, and `workflow_dispatch` added to `on:`. The job carries `concurrency: { group: vm-setup, cancel-in-progress: false }` and `timeout-minutes: 15`.

Rationale: `needs: test` gives "tests first" without a second workflow or `workflow_run`. The `if` and the WIF ref condition both block pull requests and other refs, so a mistake in one does not open access. With `cancel-in-progress: false`, a newer run waits for the running script instead of killing it halfway; GitHub keeps only the newest pending run, which is enough because the script converges to the latest `main`. Running on every push costs little because the script is idempotent. Fifteen minutes is far below IAP's one-hour idle drop.

Alternatives rejected: a separate workflow with a `paths:` filter (needs `workflow_run` to wait for tests, and a second file to keep in step with `tests/repo.sh`); `cancel-in-progress: true` (kills a script mid-run).

### D6. Host key checking

Decision: set `enable-guest-attributes=TRUE` on the VM so the VM publishes its host keys, and let gcloud verify them. Pass `--strict-host-key-checking=yes` so the connection fails when the key is unknown or changed.

Rationale: through IAP the tunnel endpoint is Google, but the SSH session is still end to end with the VM, so the host key is the only proof that the session reaches the real VM. The container is fresh each run, so trust on first use would trust whatever answers every time. Failing closed costs one metadata setting.

Unverified: whether gcloud reads guest attributes with the roles planned, and whether `yes` works with the guest-attribute path in the current gcloud release. The smoke check V4 answers this. If it fails, the fallback is a pinned host key committed as a non-secret value, not `no`.

Alternatives rejected: `--strict-host-key-checking=no` (accepts any key).

### D7. Script delivery and exit code

Decision: stream the script over stdin and run it with `--command='sudo bash -c "$(cat)"'`. The remote shell reads the whole script into the argument first, so the script's own commands cannot swallow the rest of it by reading stdin. The alternative `sudo bash -s` runs the script as it reads it, and any command that reads stdin (package tools, `read`) eats the next lines.

Rationale: no file is left on the VM, and nothing needs `scp`. `gcloud compute ssh` hands the command to `ssh`, which returns the remote exit status; ssh's own failures return 255. Both are unverified through the IAP proxy, so smoke V2 runs `exit 7` and checks `$?`. If gcloud swallows the status, the fallback is a final line `vm-setup: ok` that the job greps for, with `pipefail`.

Quoting inside `--command` is unverified; V2 covers it too. A fallback is `gcloud compute scp` followed by `sudo bash /tmp/file`.

Alternatives rejected: `sudo bash -s` (stdin hazard); base64 in the argument (same stdin pipe, more quoting).

### D8. Public logs

Decision: the VM job has no `dilu-env`, so nothing is masked. The script sends all tool output to `/var/log/vm-setup.log` on the VM and prints only lines starting `vm-setup:` to the job. It never runs with `set -x`, never prints the environment, and never takes a secret from CI. If it ever needs a secret, the VM fetches it itself, by its own identity.

Rationale: Principle III. The guard cannot be masking, so it must be what the script prints. The owner reads the full log by SSH when a step fails; the CI log names the step and line.

Alternatives rejected: printing everything and trusting review (one mistake is public forever); uploading the log as an artifact (artifacts are public).

### D9. IAM scope

Decision: bind `roles/iap.tunnelResourceAccessor` and `roles/compute.osAdminLogin` on the single instance, not the project.

Rationale: the CI identity can then reach this VM and no other, now or when more VMs appear. `osAdminLogin` gives root through `sudo`, so the identity is root on this VM: a malicious commit on `main` is root on the VM, which is why the WIF condition and branch protection on `main` matter.

Unverified: per-instance binding syntax for `iap_tunnel`; and whether `gcloud compute ssh` needs project-level reads (project metadata) that an instance-level binding does not give. Smoke V1 settles it; the fallback is project-level `compute.osAdminLogin` with the tunnel role still on the instance, or both at project level (owner decision 5).

Alternatives rejected: project-level roles by default (reaches every current and future VM).

### D10. Session key lifetime

Decision: pass `--ssh-key-expire-after=10m`, so the per-run key that gcloud registers in the service account's OS Login profile expires without a cleanup step.

Unverified: that the flag exists in the pinned gcloud version and that a service account may register keys under the planned roles (V1). Fallback: an `if: always()` step that removes the key with `gcloud compute os-login ssh-keys remove`.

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
