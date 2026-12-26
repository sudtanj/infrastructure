# Quickstart: one-time owner setup, live checks, rotation and revocation

Nobody has run anything below, and `scripts/gcp/bootstrap.sh` has run only against a stub `gcloud` (`tests/bootstrap.sh`). Every command is unverified until the owner runs it, and several may need a flag fix. Replace the upper-case placeholders; keep real identifiers and key text out of the repository. The agent that wrote this plan has no GCP access and ran none of it.

Run the GCP part in Google Cloud Shell, signed in as a project owner; run the `gh` steps signed in as a repository admin. The bootstrap script is for the owner only and never runs in CI.

## Placeholders

`PROJECT_ID`, `ZONE`, `VM` (the instance name), `OWNER_EMAIL` (the owner's own Google account), `KEY_ID` (a service account key ID). The service account is `ci-deploy@PROJECT_ID.iam.gserviceaccount.com`, written `$SA` below.

## One-time setup

0. Know what the script changes before you run it. It runs in Google Cloud Shell, signed in as a project owner, and does the OS Login and VM service account work itself:

   - **OS Login disables SSH keys stored in instance or project metadata.** Anyone who logs in today with a metadata key loses access when the script runs. The script first gives your own account `roles/compute.osAdminLogin` on the VM if it holds no login role, then turns OS Login on. Keep the serial console or a second session open until `gcloud compute ssh` works (unverified).
   - The CI identity is root on the VM, and root can use the VM's own service account, so a broad one (the default compute account, or any account with `roles/owner` or `roles/editor`) hands that power to the pipeline. When the VM runs as a broad account, the script asks `Continue? [y/N]`, then creates `vm-runner` (no roles), stops the VM, runs it as `vm-runner@PROJECT_ID.iam.gserviceaccount.com` with scope `logging-write`, and starts it again if it was running. Plan the downtime. Workloads on the VM that relied on the old account's access lose it. Pass `--allow-broad-vm-sa` to keep the old account and get a warning instead.
   - The check is shallow on purpose: it covers only a direct project-level `roles/owner` or `roles/editor` and the default compute account. It misses folder and organisation grants, group memberships, and roles such as `roles/compute.admin` or `roles/iam.serviceAccountTokenCreator`. A VM with no service account is fine too: the script prints `vm service account absent`. `logging-write` is only a starting point for the scopes `vm-runner` needs (unverified), and it does nothing until you grant `vm-runner` `roles/logging.logWriter`. A fresh `roles/compute.osAdminLogin` grant can take a minute to apply, so a first `gcloud compute ssh` right after the script may fail; retry.

1. Check that the organisation allows service account keys. New organisations enforce `iam.disableServiceAccountKeyCreation` by default; a project with no organisation is not affected.

   ```bash
   gcloud org-policies describe iam.disableServiceAccountKeyCreation --project=PROJECT_ID --effective   # syntax unverified
   ```

   If it is enforced, the bootstrap will stop at key creation. Either grant this project an exception (needs the Organization Policy Administrator role) or stop and revert the plan to Workload Identity Federation (owner decision 13).

2. In Cloud Shell, run the script for the project, zone and VM. It is idempotent: it checks before each create, so it is safe to run again.

   ```bash
   git clone https://github.com/sudtanj/infrastructure && cd infrastructure && bash scripts/gcp/bootstrap.sh PROJECT_ID ZONE VM
   ```

   What it does, in order, and what it prints:
   - stops with usage and exit 2 if `PROJECT_ID`, `ZONE` or `VM` is missing or a flag is unknown, before calling `gcloud`;
   - preflight, with no writes: `gcloud` is signed in, the project and VM exist, the key-creation policy is not enforced (it prints `key policy not checked` when it cannot read the policy; the managed constraint syntax is unverified), and it reads the VM's attached service account;
   - VM service account: if it is the default compute account or holds `roles/owner` or `roles/editor` on the project, it asks `Continue? [y/N]` and switches the VM to `vm-runner` as step 0 describes. Any answer but `y` stops the run with no change. If the script fails while the VM is stopped, it prints that the VM is stopped and the exact `gcloud compute instances start` command;
   - enables the APIs `iap`, `oslogin` and `compute`;
   - tags the VM `iap-ssh` (an exact match on the tag, so `iap-ssh-old` does not count) and creates the firewall rule `allow-ssh-from-iap-<network>` (tcp:22 from 35.235.240.0/20, target tag `iap-ssh`) if missing. If the rule exists, it compares source ranges, allowed protocols and target tags, stops on any difference, and never edits the rule;
   - lists any other ingress rule from `0.0.0.0/0` or `::/0` whose allowed items cover tcp:22 (`all`, a bare `tcp`, `tcp:22`, or a range such as `tcp:20-30`; not `tcp:2222`), and prints the exact delete command for each. It does not delete them: removing a rule can lock the owner out, so the owner runs the delete after confirming V1;
   - self-login: if your active account holds neither `roles/compute.osLogin` nor `roles/compute.osAdminLogin` on the project or the VM, it binds `roles/compute.osAdminLogin` for it on the VM (`self-login created`, else `self-login present`);
   - sets `enable-oslogin=TRUE` and `enable-guest-attributes=TRUE` if they differ, with the OS Login lock-out warning first;
   - creates the service account `ci-deploy` if the lookup says it is not found (any other error stops the run);
   - binds `roles/compute.osAdminLogin` on the VM and `roles/iap.tunnelResourceAccessor` on the project with the condition `destination.port == 22`, each only if not already bound. It also creates the custom role `ciDeployVmRead`, holding `compute.instances.getGuestAttributes`, and binds it on the VM (undeleting or updating it if it drifted), because `dilu-gcp-ssh` reads the VM and its host keys. It warns, and never removes, an older `roles/compute.viewer` or `ciDeployProjectGet` binding. It checks that the VM publishes an ssh-ed25519 host key in guest attributes and, if not, tells you to reboot the VM once. It binds `roles/iam.serviceAccountUser` on the VM's own service account, if it has one (`vm-runner` after a switch). The first bind after creating the account is retried up to 3 times for IAM propagation. If you bound the tunnel role without the condition earlier, remove that binding yourself;
   - creates a key only if the service account has none, or when `--new-key` is passed. The key goes to `gcp-sa-key.json` at the repo root, which is gitignored, with mode 600. The script rewrites it as one line (the real newlines between fields removed; the `\n` escapes inside the private key stay) and never prints the key. If that file already exists, the script stops before it creates a key; delete the old file first. It also prints the existing key IDs;
   - prints the next steps: save the key file in Bitwarden, add the three other Bitwarden secrets, test the IAP login, delete any open port 22 rule it listed.

   For another VM, run it again with that VM's name and zone: it reuses the service account and the firewall rule, and adds the tag, the metadata and the instance-level roles for the new VM.

3. Put the secrets in Bitwarden. Create four secrets in one Bitwarden project, named exactly `GCP_SA_KEY`, `GCP_PROJECT_ID`, `GCP_ZONE` and `GCP_VM_NAME`. For `GCP_SA_KEY`, open `gcp-sa-key.json` in the Cloud Shell editor, or download it (Cloud Shell menu > Download), copy its whole content and paste it as the value in the Bitwarden web vault. Do not pass it on a command line: shell history and the process list keep it. Do not edit it: the `\n` escapes inside the private key must stay as the two characters backslash and n. Then delete the file with `rm gcp-sa-key.json`; the script never deletes it for you.

   Create a machine account used only by this pipeline, with read access to that project and nothing else, and issue it an access token.

4. Set up the repository on GitHub.
   - Create the Environment `vm`, limited to `main`, and put the token in it as the secret `BWS_ACCESS_TOKEN` (not as a repository secret):

     ```bash
     gh api -X PUT repos/sudtanj/infrastructure/environments/vm \
       -F 'deployment_branch_policy[protected_branches]=false' \
       -F 'deployment_branch_policy[custom_branch_policies]=true'
     gh api -X POST repos/sudtanj/infrastructure/environments/vm/deployment-branch-policies -f name=main
     gh secret set BWS_ACCESS_TOKEN --env vm
     ```

     Syntax unverified; the web settings page does the same. Add required reviewers there if you want a human gate on every deploy.
   - Protect `main` with a ruleset. Whoever can land a commit on `main` can change the job, so this is required:

     ```bash
     gh api -X POST repos/sudtanj/infrastructure/rulesets --input - <<'JSON'
     {
       "name": "main",
       "target": "branch",
       "enforcement": "active",
       "bypass_actors": [],
       "conditions": { "ref_name": { "include": ["~DEFAULT_BRANCH"], "exclude": [] } },
       "rules": [
         { "type": "deletion" },
         { "type": "non_fast_forward" },
         { "type": "pull_request", "parameters": {
             "required_approving_review_count": 0,
             "dismiss_stale_reviews_on_push": false,
             "require_code_owner_review": false,
             "require_last_push_approval": false,
             "required_review_thread_resolution": false } },
         { "type": "required_status_checks", "parameters": {
             "strict_required_status_checks_policy": false,
             "required_status_checks": [ { "context": "test" } ] } }
       ]
     }
     JSON
     ```

     Field names are from memory and unverified. With no bypass actors the owner also goes through pull requests, which the constitution already requires.

5. After V1 passes, delete the rules the bootstrap listed as open to the internet.

6. Turn on GitHub secret scanning and push protection for the repository (Settings, then Code security). Both are free on public repositories. `tests/public.sh` reads files only, so these cover what it cannot: commit history and secrets in pushes. Reviewers still read commit messages and pull request text for real identifiers.

## Live checks

V1 to V4 run before implementation starts, together with the bare-runner spike in plan step S5. V5 to V9 run on the first live runs of the job. V10 runs with the bootstrap.

| ID | Check | Command or action | Expected |
|----|-------|-------------------|----------|
| V1 | The service account's roles are enough and its session key expires | `gcloud compute ssh VM --zone=ZONE --project=PROJECT_ID --tunnel-through-iap --quiet --ssh-key-expire-after=10m --impersonate-service-account=$SA --command='sudo id -u'` | Prints `0`; no permission error. Record every role added beyond the bootstrap's list, and confirm the OS Login key disappears from `gcloud compute os-login describe-profile --impersonate-service-account=$SA` after 10 minutes |
| V2 | Exit code, streamed script, `flock` and `timeout` work | Same command with `--command='sudo timeout -k 10 840 bash -c "$(cat)"' < t.sh`, where `t.sh` is first `main() { echo vm-setup:one; }; main "$@"`, then one that ends `exit 7`. Run `echo $?` after each. Also `--command='command -v flock timeout'` | Prints the line; `$?` is `0`, then `7`. Also try a missing VM name to see 255 or a gcloud code. The `exit 7` case runs only here, never as a push to `main` |
| V3 | A tunnel failure is distinguishable, and the message format is known | Run V2 with a wrong `--zone` or a stopped VM | Non-zero exit and a message naming the instance or tunnel. Copy the exact error code text into research U12 |
| V4 | Host key verification works and fails closed | Add `--strict-host-key-checking=yes` to V2; run `gcloud compute instances get-guest-attributes VM --zone=ZONE --query-path=hostkeys/` | Connects. Guest attributes list the host keys. A forged known_hosts entry makes the connection fail |
| V5 | A non-`main` ref cannot get the token | Run the workflow from a branch with `workflow_dispatch` once implemented | The job is skipped by its `if`. On a test branch with the `if` removed, the Environment refuses the job and the token is never released |
| V6 | No ingress rule opens SSH to the internet | `gcloud compute instances network-interfaces get-effective-firewalls VM --zone=ZONE` (syntax unverified), or the full ingress listing | Only the IAP rule allows tcp:22; no rule with source `0.0.0.0/0` allows tcp:22, `tcp:0-65535` or protocol `all` for this VM |
| V7 | The script is idempotent live and the lock works | Dispatch the workflow twice in a row; then start a second run while the first is in its script (a script with `sleep`, only in the owner's test) | Run 2 prints `unchanged` for every step and passes. The overlapping one prints `vm-setup: busy` and fails with 75 |
| V8 | `main` is protected and the Environment holds | `gh api repos/sudtanj/infrastructure/rulesets` and `gh api repos/sudtanj/infrastructure/environments/vm` | An active ruleset on the default branch with `pull_request`, `required_status_checks` (`test`), `non_fast_forward`, `deletion` and an empty `bypass_actors`; the Environment shows a custom branch policy for `main` and the secret `BWS_ACCESS_TOKEN`. Run again after any repository settings change |
| V9 | The key never shows in a log, and rotation and revocation work | Read one whole run log for any line of the key JSON or the service account email. Then walk the rotation runbook below once, and disable the service account once to see the failure message | No key line in the log. After rotation a run passes with the new key and the old key ID is gone. With the account disabled the job fails in the auth step with its own message; re-enable it afterwards |
| V10 | The bootstrap is idempotent | Run `bash scripts/gcp/bootstrap.sh PROJECT_ID ZONE VM` twice | The second run reports every step as present and creates nothing, and writes no new key file |

## Rotation runbook (every 90 days)

Create the new key first and delete the old one last, so the pipeline never has a gap.

1. Create a new key: `bash scripts/gcp/bootstrap.sh PROJECT_ID ZONE VM --new-key`. It writes the new key as one line to `gcp-sa-key.json` at the repo root and lists the existing key IDs; note them as the old keys. If the file is still there from an earlier run, delete it first.
2. Replace the value of `GCP_SA_KEY` in Bitwarden with the whole content of `gcp-sa-key.json`, then delete the file with `rm gcp-sa-key.json`.
3. Dispatch the workflow and confirm it passes (the job loads the new key).
4. Delete the old keys: `gcloud iam service-accounts keys delete KEY_ID --iam-account=$SA` for each old ID.
5. Write the date down and set the next reminder for 90 days.

Also rotate the Bitwarden machine account token on the same schedule (create a new token, update the Environment secret, revoke the old token).

## Revocation runbook (key or token suspected leaked)

Stop access first, investigate second. Whoever has the key or the token is root on the VM.

1. Disable the account: `gcloud iam service-accounts disable $SA`. Every key stops working at once.
2. Delete every user-managed key: list with `gcloud iam service-accounts keys list --iam-account=$SA --managed-by=user`, then `keys delete KEY_ID` for each.
3. Revoke the Bitwarden machine account token and replace the Environment secret `BWS_ACCESS_TOKEN` with a new one. Treat the four Bitwarden secrets as exposed if the token leaked.
4. Check for damage. Read the audit logs for the service account (`gcloud logging read 'protoPayload.authenticationInfo.principalEmail="ci-deploy@PROJECT_ID.iam.gserviceaccount.com"' --freshness=30d`, filter unverified) and the VM's own logs (`last`, `/var/log/auth.log`, new users, `authorized_keys`, `sudoers`, cron). If anything looks changed, rebuild the VM from a known image rather than clean it.
5. Remove OS Login keys registered under the service account profile, if any remain (`gcloud compute os-login ssh-keys remove --key=...`).
6. Re-enable the account (`gcloud iam service-accounts enable $SA`), create a new key with `--new-key`, update Bitwarden, dispatch the workflow to confirm.
7. Find the cause. If a log leaked the key, delete that run's logs (`gh run delete`) and fix the step that printed it before the next run. If a branch workflow read the token, check the Environment's branch rule (V8).

Google may disable a key it finds in public GitHub content; do not count on it (unverified).

## Moving the pipeline to another repository

A new or moved repository needs three things and no GCP change:
1. the secret `BWS_ACCESS_TOKEN` (in an Environment `vm` limited to `main`, as above);
2. the `vm-setup` job, copied from `ci.yml` with its pinned digests and SHAs;
3. `scripts/vm/setup.sh`.

The ruleset on `main` is a GitHub setting and also moves with the repository. If the old repository is abandoned, revoke its copy of the token. The Bitwarden machine account can be reused, or give the new repository its own account scoped to the same four secrets.

## Rollback of the setup

Remove the Environment and its secret, revoke the machine account token, disable the service account and delete its keys, then delete the service account, the IAM bindings, the firewall rule and the `iap-ssh` tag. Turn `enable-oslogin` off only if the owner used metadata keys before, and then re-add those keys. OS Login keys from CI expire on their own after 10 minutes. Keep the ruleset on `main` even if the rest is removed.
