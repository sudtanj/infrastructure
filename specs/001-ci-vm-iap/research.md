# Research: CI to a GCP VM without public SSH

Date: 2026-12-26. Nothing here was run against GCP. Items marked unverified need one smoke run or a documentation check; plan.md lists the ones that block implementation.

## Options compared

Each option is judged against the constitution. "Output and exit code" means the job sees the script's output as it runs and fails when the script fails.

| # | Option | Output and exit code | Secrets (II) | Image and pin (I) | Cost | Complexity |
|---|--------|----------------------|--------------|-------------------|------|------------|
| 1a | IAP SSH with `gcloud compute ssh --tunnel-through-iap`, OS Login, Workload Identity Federation (WIF) from GitHub OIDC, in a job on the digest-pinned `google-cloud-cli` slim image | Streams output. Exit code passes through (unverified) | No GCP secret. WIF uses GitHub's OIDC token | Breaks I: job is not in dilu-runner. Needs an amendment and an allowlist. Image is about 241 MB compressed | IAP core features free (TCP forwarding not named explicitly, medium confidence). Cloud NAT only if the VM needs egress | Medium: one WIF pool and provider, one service account, IAM bindings, one firewall rule, one job. A moved or new repository needs a provider and IAM edit in GCP, because the condition names the repository ID |
| 1b | Same transport and image as 1a, but authenticated with a service account JSON key stored in Bitwarden, loaded in the job with `bitwarden/sm-action` and passed to `google-github-actions/auth` as `credentials_json` (**chosen by the owner**) | Same as 1a | One CI secret, `BWS_ACCESS_TOKEN`; the key, project, zone and VM name are Bitwarden secrets. No GitHub variables. Principle II holds without an amendment | Same as 1a. The job also runs a second pinned action (`sm-action`) | Same as 1a | Medium to low: no pool, no provider, no condition. One service account, one key, a bootstrap script, a rotation habit. A moved or new repository needs only the token secret, the job and the script. Cost: a long-lived credential that GCP cannot tie to a repository or branch, a 90-day rotation duty, and an organisation policy that may block key creation |
| 2 | Same command on the bare `ubuntu-24.04` host, no `container:` | Same as 1 | Same as 1 | Breaks I harder: the runner image floats and has no digest. Preinstalled gcloud and ssh are reported but unverified | Free | Lowest: no image to maintain, but nothing pins the tools. First spike in S5, because it avoids the container problems U6 and U7 |
| 3 | Stay in dilu-runner: Compute REST calls from `actions/github-script` that set `startup-script` metadata, reset the VM and read the serial port for the exit line | Polling. Output through the serial port, and the format is unverified. Exit line parsed from text | Needs credentials for the REST calls, so the same key is still needed | Keeps I | Free | High: reboots the VM on every run, so it is not a safe "presetup" for a running host; custom polling and parsing |
| 4 | VM Manager OS Config policies with exec resources | No stdout. Compliance state only (COMPLIANT, NON-COMPLIANT, UNKNOWN). Exec exit codes limited to 100 and 101. Runs under `/bin/sh`. Apply latency undocumented | Needs credentials to deploy the policy | Keeps I if applied by REST | Free for 100 VMs per billing account, then $0.003 per VM-hour | Medium to high: new service, asynchronous, hard to test |
| 5 | Static IAP client (third-party Go clients of an undocumented relay) plus a static ssh client inside dilu-runner | Streams. Exit code from ssh | Needs credentials, the same key | Keeps I | Free | High: build and pin our own binaries against an undocumented protocol; weak sources |

Rejected on sight: `google-github-actions/ssh-compute`. It wraps the same gcloud and ssh, exposes stdout and stderr, but does not return the exit code.

## Decisions

### D1. Transport: IAP SSH with OS Login (options 1a and 1b)

Decision: `gcloud compute ssh --tunnel-through-iap` to the one VM.

Rationale: it is the only option that gives synchronous output and an exit code, needs no key, and never opens port 22 to the internet. The firewall allows tcp:22 only from Google's IAP range (35.235.240.0/20). OS Login ties the SSH account to an IAM role, so no key lives in VM or project metadata.

Alternatives rejected: options 2 to 5 in the table. Option 2 is lowest effort but weakens Principle I further for no gain. Options 3 and 4 give weak feedback. Option 5 means owning unreviewed protocol code.

### D2. Authentication: service account key from Bitwarden (owner decision)

Decision: the job loads `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE` and `GCP_VM_NAME` from Bitwarden with `bitwarden/sm-action`, pinned by commit SHA, using only `BWS_ACCESS_TOKEN`. It passes the key to `google-github-actions/auth`, also pinned by SHA, as `credentials_json`. The service account is `ci-deploy`, with the roles in D9.

Why the owner picked the key over WIF (option 1a): a moved or new repository reuses it with no GCP change. WIF binds the provider to a repository ID, so every move or new repository needs a provider and IAM edit. The key follows the repo's existing Bitwarden pattern, keeps Principle II as written (one CI secret, every other value from Bitwarden), and needs no GitHub variables, no pool, no provider, no `id-token` permission.

What the choice costs, stated plainly: the key is a long-lived credential. GCP can no longer lock access to a repository, a branch or an Environment; whoever holds the key, or the Bitwarden token that releases it, is root on the VM until the key is revoked. The controls that remain are GitHub-side (the ruleset on `main`, the job guard, and the Environment that releases the token only to `main`), a Bitwarden machine account scoped to four secrets, rotation every 90 days, and a revocation runbook. An organisation policy may block creating the key at all (`iam.disableServiceAccountKeyCreation`, enforced by default in new organisations; projects without an organisation are not affected); owner decision 13 covers it. If that policy cannot be lifted, the plan reverts to 1a.

Key handling in the job: the `auth` action writes a credentials file `gha-creds-*.json` into the workspace and exports `GOOGLE_APPLICATION_CREDENTIALS`; its post step deletes the file. The runner is discarded afterwards, the job uploads no artifacts, and a text check forbids `upload-artifact` in the job. If a job is killed before the post step, the file dies with the runner. Whether `sm-action` and the runner mask a multiline JSON value (and every line of it) is unverified (U16); the plan stores the key minified on one line to keep masking exact, and V9 reads a real log.

Alternatives rejected: WIF (above; kept as the fallback); a key in GitHub secrets (breaks Principle II); a key mounted from the repository (never).

### D3. Job image: `google-cloud-cli` slim, pinned by digest

**Superseded 2026-12-26.** The job runs in dilu-runner, which now ships `dilu-gcp-ssh` (IAP SSH with OS Login, no `gcloud` or `ssh`). The text below records the earlier decision.

Decision: a separate job whose `container.image` is the slim variant of the Google Cloud CLI image, pinned `@sha256:...`, tag noted in a comment. The container runs with `options: --user root` and `HOME` set (U7).

Rationale: slim is the only variant listed with `openssh-client`, and it is Debian, so the runner's mounted node (needed by the `auth` action) works. Alpine is smaller (about 114 MB) but musl and the mounted glibc node are a known mismatch (unverified here). Both are far over dilu-runner's 64 MiB budget, so adding gcloud and ssh to dilu-runner is not an option. `ssh` needs a passwd entry for its uid, which the existing `--user 1001` of the dilu-runner job does not have in this image, so the job likely runs as root; root also leaves a root-owned workspace for the runner's cleanup (unverified).

First spike in S5: option 2, the bare hosted runner with no `container:`. It avoids U6 (node actions in a container), U7 (uid and HOME) and the image pull. Its price is an unpinned image, which breaks Principle I harder. If the spike works, the owner chooses (spec decision 11); the recommendation stays the pinned container because the constitution asks for pins.

Alternatives rejected: put gcloud and ssh in dilu-runner (size budget, and it widens an image every job uses); alpine.

### D4. Where run settings live

Decision: Bitwarden holds all four values: `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE` and `GCP_VM_NAME`. `bitwarden/sm-action` loads them in the first steps of the same job, exports them as environment variables and masks them. The job passes them to the shell only as quoted environment variables (`"$GCP_PROJECT_ID"`); no `${{ ... }}` appears inside a `run:` block, so a value cannot become shell syntax.

Rationale: Principle II says every setting comes from Bitwarden, and with a key in Bitwarden anyway nothing else needs another home. The earlier problem (a first job in dilu-runner passing masked values as job outputs, which GitHub drops) does not arise, because loading and use happen in one job. No GitHub variables and no Principle II amendment are needed.

Detail to verify: `sm-action` maps a secret by its Bitwarden ID (a UUID), not by its name (U15). The four IDs would then sit in the public workflow file. A UUID is an identifier, not a credential: reading a secret needs the token. The constitution says docs name secrets by key; the workflow comment names each key beside its ID.

Alternatives rejected: GitHub variables (needed only for WIF); hardcoding identifiers in the workflow.

### D5. Trigger and concurrency

Decision: a job `vm-setup` in the existing `ci.yml`, with `needs: test`, `environment: vm`, `if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'`, and `workflow_dispatch` added to `on:`. The job carries `concurrency: { group: vm-setup, cancel-in-progress: false }` and `timeout-minutes: 15`.

Rationale: `needs: test` gives "tests first" without a second workflow or `workflow_run`. The `if` and the Environment's branch rule each block pull requests and other refs, so a mistake in one does not open access. On `workflow_dispatch` from a branch other than `main`, `test` runs on that branch and `vm-setup` is skipped. With `cancel-in-progress: false`, a newer run waits for the running job instead of killing it; GitHub cancels an older run that is still pending behind it, so an older commit's `vm-setup` can show as cancelled. That is safe because the newest run carries the newest script and the script converges to the latest `main`. Running on every push costs little because the script is idempotent. Fifteen minutes is far below IAP's one-hour idle drop.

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

Decision, overlap: after `umask 077`, `main` takes the lock: `exec 9>/run/vm-setup.lock; flock -n 9 || { echo "vm-setup: busy"; exit 75; }`, and `timeout -k 10 840` wraps the remote command. A cancelled or timed-out GitHub job leaves the remote script running; the lock stops the next run from overlapping it, and the timeout bounds how long a hung script holds the lock. A child that inherits fd 9 keeps the lock after bash is killed, which is the safe direction. Busy fails the run (exit 75) and is not retried.

Decision, retries: the job step tries the ssh command up to 3 times, 15 seconds apart, only on exit 255 or a gcloud IAP 4xxx tunnel error, and only while the output has no `vm-setup: start` line. After `start` the script began, so a failure is reported and never retried. Messages stay separate: auth failure (its own step), tunnel or ssh failure, script failure, session lost after start, finished without the ok line, and busy. The 4xxx error format is unverified (U12).

Rationale: no file is left on the VM, nothing needs `scp`, and a dropped stream, a cancelled job and a flaky tunnel each end in a defined state.

Quoting inside `--command` is unverified; V2 covers it. A fallback is `gcloud compute scp` followed by `sudo bash /tmp/file`, which loses the no-file property.

Alternatives rejected: `sudo bash -s` (stdin hazard, runs partial scripts); base64 in the argument (same stdin pipe, more quoting); relying on the exit code alone (a truncated but complete function definition exits 0).

### D8. Public logs

Decision: the VM job has no `dilu-env`. `sm-action` masks the values it loads (U16 asks whether it handles multiline values); the job adds explicit `::add-mask::` for anything it derives. The script sends all tool output to `/var/log/vm-setup.log` on the VM and writes only lines starting `vm-setup:` to the CI channel, file descriptor 3, which is the session's original stdout. It never runs with `set -x`, never prints the environment, and takes no secret from CI. If it ever needs a secret, the VM fetches it itself, by its own identity.

Values that can still leak, from gcloud and ssh rather than from the script:
- the instance's numeric ID, which gcloud writes into `known_hosts` lines and host key warnings (not known before the run);
- the OS Login user name `sa_<number>`, shown in the ssh command and connection messages (the number is the service account's unique ID, also not known in advance);
- the service account email, which sits inside the key JSON and is not its own secret, so it is masked only if the whole JSON is matched or the `auth` action masks it (U9);
- resource paths in gcloud errors, such as `projects/<id>/zones/<zone>/instances/<vm>` (masked piecewise, because each part is masked);
- the external IP, if gcloud prints it in a warning (unverified).

Masking cuts out exact strings, so a transformed form (a hash, a split value) is not covered. Owner decision 3 accepts the unmaskable ones. None of them is a secret, and the access controls do not depend on hiding them. The key itself is the exception that must never appear; V9 reads a real log for it.

Alternatives rejected: printing everything and trusting review (one mistake is public forever); uploading the log as an artifact (artifacts are public).

### D9. IAM scope

Decision: bind `roles/iap.tunnelResourceAccessor` and `roles/compute.osAdminLogin` on the single instance, and `roles/compute.viewer` at project level. Add `roles/iam.serviceAccountUser` on the VM's own service account if it has one.

Rationale: the two roles that grant access (the tunnel and root login) are then limited to this VM. `compute.viewer` is read-only and covers the instance, project metadata and guest-attribute reads that `gcloud compute ssh` makes; it may be broader than strictly needed, and V1 records the minimum that works. `osAdminLogin` gives root through `sudo`, so the identity is root on this VM: a malicious commit on `main` is root on the VM, which is why D11 exists.

Unverified: the per-instance binding syntax for `iap_tunnel`; and whether an instance-level `osAdminLogin` is enough once `compute.viewer` is present. Smoke V1 settles it; the fallback is project-level `compute.osAdminLogin` with the tunnel role still on the instance, or both at project level (owner decision 5).

Alternatives rejected: project-level login roles by default (reach every current and future VM).

### D10. Session key lifetime

Decision: pass `--ssh-key-expire-after=10m`, so the per-run key that gcloud registers in the service account's OS Login profile expires without a cleanup step.

Unverified: that the flag exists in the pinned gcloud version and that a service account may register keys under the planned roles (V1). Fallback: an `if: always()` step that removes the key with `gcloud compute os-login ssh-keys remove`.

### D11. Trust boundary: ruleset, job guard and the Environment

Decision: the controls, all GitHub-side now that GCP cannot check the caller:
- A ruleset on `main` requires a pull request and the passing `test` check, blocks force push and deletion, and has no bypass actors.
- The job runs only on `main` after `test` (the `if` guard).
- The Environment `vm`, with a deployment-branch rule limited to `main`, holds `BWS_ACCESS_TOKEN` as its secret. Only a job on `main` that declares `environment: vm` receives the token.
- A Bitwarden machine account used only by this pipeline, with read access to only the four secrets.

Rationale: whoever holds the key or the token is root on the VM, and with the key in Bitwarden the only barrier between "any workflow in this repository" and the key is the token. If the token were a plain repository secret, a workflow file on any same-repository branch could read it, load the key and run `gcloud` (fork pull requests get no secrets, but branches do). Keeping the token as an Environment secret with a branch rule closes that: a job from another branch or a pull request ref is refused the environment, so it never sees the token. That is the one thing the Environment still adds, and it is enough to keep it. The ruleset then matters because a change to the workflow on `main` is the remaining way in, and it passes through a reviewed pull request.

What it does not stop: anyone with write access to `main` through a legitimate pull request, an owner account takeover, a leaked key or token, and anyone with admin rights on the repository (who can change the Environment's rules). Only the owner pushes to this repository; that is part of the control (R1).

Alternatives rejected: the token as a plain repository secret (any branch workflow reads it); dropping the Environment (see above); pinning `job_workflow_ref` (a GCP-side claim, which only WIF can check).

## Facts and sources

- IAP TCP forwarding (https://docs.cloud.google.com/iap/docs/using-tcp-forwarding): firewall ingress tcp:22 from 35.235.240.0/20 (IPv6 2600:2d00:1:7::/64). The VM needs no external IP. Roles: `roles/iap.tunnelResourceAccessor`, and `roles/iam.serviceAccountUser` when the VM has an attached service account. Sessions drop after one hour idle. Not meant for bulk transfer. `--dry-run` prints the ssh command.
- `google-github-actions/auth` (https://github.com/google-github-actions/auth): accepts `credentials_json`, a service account key. It is a node24 action, writes `gha-creds-*.json` into the workspace, exports `GOOGLE_APPLICATION_CREDENTIALS` and `CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE`, and deletes the file in its post step. Run checkout first. The same action also supports WIF (needs `permissions: id-token: write` and an attribute condition, preferably on `repository_id`); that route is the fallback.
- `bitwarden/sm-action` (https://github.com/bitwarden/sm-action): loads secrets with a machine account token into environment variables and masks them; it addresses secrets by ID (unverified, U15).
- Service account keys: new organisations enforce the policy `iam.disableServiceAccountKeyCreation` by default; projects with no organisation are not affected (owner-supplied). Google recommends against long-lived keys where alternatives exist (https://docs.cloud.google.com/iam/docs/best-practices-for-managing-service-account-keys).
- OS Login (https://docs.cloud.google.com/compute/docs/oslogin/set-up-oslogin): `roles/compute.osAdminLogin` gives sudo, `roles/compute.osLogin` does not. Metadata `enable-oslogin=TRUE`; instance FALSE overrides project TRUE. With OS Login on, metadata SSH keys are ignored. Two-step verification is not enforced for service accounts. `gcloud compute ssh` generates and registers a per-run key.
- Cost: IAP core features free (medium confidence). Cloud NAT is needed only if the VM has no external IP and needs egress.
- GitHub drops job outputs that contain masked values (documented runner behavior).

## Unverified items

U-numbers are kept stable; retired items say so.

| ID | Item | Check | Blocks implementation |
|----|------|-------|-----------------------|
| U1 | Remote exit code reaches the shell through `gcloud compute ssh --tunnel-through-iap` | Quickstart V2: `--command='exit 7'` and read `$?` | Yes (the `ok` line makes the job safe either way, but V2 decides the message) |
| U2 | `sudo timeout -k 10 840 bash -c "$(cat)"` quoting works through `--command` | Quickstart V2: stream a two-line script | Yes |
| U3 | Host key verification via guest attributes with `--strict-host-key-checking=yes` | Quickstart V4 | Yes |
| U4 | Roles needed at instance level (tunnel, login) plus project `compute.viewer`, and the `iap_tunnel` binding syntax | Quickstart V1 | Yes |
| U5 | `--ssh-key-expire-after` exists and a service account may register keys | Quickstart V1 | No: fallback is a cleanup step |
| U6 | The node actions (`sm-action`, `auth`) run in a custom container on the slim image's mounted node. Retired: the OIDC half, since the job no longer uses OIDC | First live run, or the bare-runner spike | Yes, only the first live run can show it |
| U7 | Container user: `ssh` needs a passwd entry for the uid, so the job probably must run as root, which conflicts with the `--user 1001` that checkout uses in the dilu-runner job | First live run | Yes |
| U8 | Canonical registry path and slim tag of the Google Cloud CLI image, and its digest | Documentation check on the day | Yes, at implementation |
| U9 | `gcloud` echoes project, instance and zone to the log; whether `auth` logs the service account email when given `credentials_json` | First live run | No: owner decision 3 already accepts it |
| U10 | IAP TCP forwarding is free | Billing page | No |
| U11 | `flock` and `timeout` exist on the VM image | Quickstart V2: `command -v flock timeout` | Yes |
| U12 | Format of gcloud's IAP tunnel error (4xxx code) that the retry rule matches | Quickstart V3 | No: exit 255 alone drives the retry until known |
| U13 | `gcloud compute instances network-interfaces get-effective-firewalls` syntax and output | Quickstart V6 | No: a full ingress rule listing is the fallback |
| U14 | A ruleset with no bypass actors and the Environment's branch rule (and an Environment secret) can be created through `gh api` as written | Quickstart steps 6 and 7, check V8 | No: the owner can use the web settings |
| U15 | `bitwarden/sm-action` takes secret IDs (UUIDs) rather than names, and the mapping syntax | Action README on the day of implementation; first live run | Yes |
| U16 | `sm-action` and the runner mask a multiline JSON value completely, line by line | Quickstart V9: read a real log; store the key minified on one line to reduce the risk | Yes |
| U17 | The organisation policy `iam.disableServiceAccountKeyCreation` is not enforced on the project, and the `gcloud org-policies` syntax that reads it | Quickstart step 1 | Yes |
| U18 | `credentials_json` works with the slim image and the pinned `auth` version, and the post step removes the credentials file | First live run (look for the file after the step) | Yes |
| U19 | `bws` or the Bitwarden machine account can be scoped to four secrets, and the token released to an Environment secret only | Bitwarden console and V8 | No |
