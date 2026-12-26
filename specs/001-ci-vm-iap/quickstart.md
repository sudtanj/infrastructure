# Quickstart: one-time owner setup and live checks

Nobody has run anything below. Every command is unverified until the owner runs it, and several may need a flag fix. Replace the upper-case placeholders; keep real identifiers out of the repository. The agent that wrote this plan has no GCP access and ran none of it.

Run it from the owner's own shell with `gcloud` and `gh` signed in as a project owner and a repository admin.

## Placeholders

`PROJECT_ID`, `PROJECT_NUMBER`, `ZONE`, `VM`, `NET` (the VM's network), `VMSA_EMAIL` (the VM's attached service account, if any), `REPO_ID` (the GitHub repository's numeric ID), `OWNER_EMAIL` (the owner's own Google account).

## Setup (once)

0. Before turning on OS Login, read this: **OS Login disables SSH keys stored in instance or project metadata.** Anyone who logs in today with a metadata key loses access when step 3 runs. First give your own account a login role on the VM and test it, so you cannot lock yourself out:

   ```bash
   gcloud compute instances add-iam-policy-binding VM --zone=ZONE \
     --member=user:OWNER_EMAIL --role=roles/compute.osAdminLogin
   ```

   Roles such as project owner may already include this; confirm with `gcloud compute ssh VM --zone=ZONE --tunnel-through-iap` after step 3 and keep the serial console or a second session open until it works (unverified).

1. Enable the APIs.

   ```bash
   gcloud services enable iap.googleapis.com iamcredentials.googleapis.com sts.googleapis.com oslogin.googleapis.com
   ```

2. Allow SSH from the IAP range only, scoped by a target tag, and remove any rule that opens it to the internet.

   ```bash
   gcloud compute instances add-tags VM --zone=ZONE --tags=iap-ssh
   gcloud compute firewall-rules create allow-ssh-from-iap --network=NET \
     --direction=INGRESS --action=allow --rules=tcp:22 \
     --source-ranges=35.235.240.0/20 --target-tags=iap-ssh
   gcloud compute firewall-rules list --filter="direction=INGRESS" \
     --format="table(name,network,sourceRanges.list(),allowed[].map().firewall_rule().list(),targetTags.list(),disabled)"
   gcloud compute firewall-rules delete default-allow-ssh   # only if the listing shows it
   ```

   Read the whole ingress listing, not only a filter: a rule that allows all ports, `tcp:0-65535`, or a protocol `all` also opens port 22. Delete or narrow any such rule for this network. External IP: keep the VM's current external IP (owner decision 7); the firewall is what closes port 22.

3. Turn on OS Login and guest attributes (host key publishing) on the VM.

   ```bash
   gcloud compute instances add-metadata VM --zone=ZONE \
     --metadata=enable-oslogin=TRUE,enable-guest-attributes=TRUE
   ```

   Guest attributes publish host keys when the guest environment restarts; reboot the VM if V4 finds no keys (unverified).

4. Create the CI identity and grant it access (owner decision 5, default: login and tunnel on the one VM, read-only at project level).

   ```bash
   gcloud iam service-accounts create ci-deploy
   SA=ci-deploy@PROJECT_ID.iam.gserviceaccount.com
   gcloud compute instances add-iam-policy-binding VM --zone=ZONE \
     --member=serviceAccount:$SA --role=roles/compute.osAdminLogin
   gcloud iap web add-iam-policy-binding --resource-type=iap_tunnel \
     --zone=ZONE --instance=VM \
     --member=serviceAccount:$SA --role=roles/iap.tunnelResourceAccessor   # syntax unverified
   gcloud projects add-iam-policy-binding PROJECT_ID \
     --member=serviceAccount:$SA --role=roles/compute.viewer
   # only if the VM has an attached service account
   gcloud iam service-accounts add-iam-policy-binding VMSA_EMAIL \
     --member=serviceAccount:$SA --role=roles/iam.serviceAccountUser
   ```

   If V1 shows that something more is needed, record exactly which role. The fallback for the login role is the project-level form: `gcloud projects add-iam-policy-binding PROJECT_ID --member=... --role=roles/compute.osAdminLogin`.

5. Create the GitHub Environment `vm`, limited to `main`.

   ```bash
   gh api -X PUT repos/sudtanj/infrastructure/environments/vm \
     -F 'deployment_branch_policy[protected_branches]=false' \
     -F 'deployment_branch_policy[custom_branch_policies]=true'
   gh api -X POST repos/sudtanj/infrastructure/environments/vm/deployment-branch-policies \
     -f name=main
   ```

   Syntax unverified. The web settings page (Settings, Environments) does the same. Add required reviewers there if you want a human gate on every deploy.

6. Create the Workload Identity pool and provider, locked to this repository, `main` and the Environment.

   ```bash
   REPO_ID=$(gh api repos/sudtanj/infrastructure --jq .id)
   gcloud iam workload-identity-pools create github --location=global
   gcloud iam workload-identity-pools providers create-oidc infrastructure \
     --location=global --workload-identity-pool=github \
     --issuer-uri=https://token.actions.githubusercontent.com \
     --attribute-mapping='google.subject=assertion.sub,attribute.repository_id=assertion.repository_id' \
     --attribute-condition="assertion.repository_id=='${REPO_ID}' && assertion.ref=='refs/heads/main' && assertion.environment=='vm'"
   gcloud iam service-accounts add-iam-policy-binding $SA \
     --role=roles/iam.workloadIdentityUser \
     --member="principalSet://iam.googleapis.com/projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/github/attribute.repository_id/${REPO_ID}"
   ```

7. Protect `main` with a ruleset. Push access to `main` is root on the VM, so this step is required.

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

8. Set the five variables on the Environment (they are not secrets).

   ```bash
   gh variable set GCP_PROJECT_ID      --env vm --body PROJECT_ID
   gh variable set GCP_ZONE            --env vm --body ZONE
   gh variable set GCP_VM_NAME         --env vm --body VM
   gh variable set GCP_WIF_PROVIDER    --env vm --body projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/github/providers/infrastructure
   gh variable set GCP_SERVICE_ACCOUNT --env vm --body $SA
   ```

## Live checks

V1 to V4 run before implementation starts (plus the S0 spike in plan.md). V5 to V8 run on the first live runs of the job.

| ID | Check | Command or action | Expected |
|----|-------|-------------------|----------|
| V1 | The CI identity's roles are enough and its key expires | `gcloud compute ssh VM --zone=ZONE --project=PROJECT_ID --tunnel-through-iap --quiet --ssh-key-expire-after=10m --impersonate-service-account=$SA --command='sudo id -u'` | Prints `0`; no permission error. Record every role added beyond step 4, and confirm the key disappears from `gcloud compute os-login describe-profile --impersonate-service-account=$SA` after 10 minutes |
| V2 | Exit code, streamed script, `flock` and `timeout` work | Same command with `--command='sudo timeout -k 10 840 bash -c "$(cat)"' < t.sh`, where `t.sh` is first `main() { echo vm-setup:one; }; main "$@"`, then one that ends `exit 7`. Run `echo $?` after each. Also `--command='command -v flock timeout'` | Prints the line; `$?` is `0`, then `7`. Also try a missing VM name to see 255 or a gcloud code. The `exit 7` case runs only here, never as a push to `main` |
| V3 | A tunnel failure is distinguishable, and the message format is known | Run V2 with a wrong `--zone` or a stopped VM | Non-zero exit and a message naming the instance or tunnel. Copy the exact error code text into research U12 |
| V4 | Host key verification works and fails closed | Add `--strict-host-key-checking=yes` to V2; run `gcloud compute instances get-guest-attributes VM --zone=ZONE --query-path=hostkeys/` | Connects. Guest attributes list the host keys. A forged known_hosts entry makes the connection fail |
| V5 | A non-`main` ref cannot authenticate | In GitHub, run the workflow from a branch with `workflow_dispatch` once implemented | The job is skipped by its `if`. On a test branch with the `if` removed, the Environment rule or `auth` refuses it with a condition error |
| V6 | No ingress rule opens SSH to the internet | `gcloud compute instances network-interfaces get-effective-firewalls VM --zone=ZONE` (syntax unverified), or the full ingress listing from step 2 | Only the IAP rule allows tcp:22; no rule with source `0.0.0.0/0` allows tcp:22, `tcp:0-65535` or protocol `all` for this VM |
| V7 | The script is idempotent live and the lock works | Dispatch the workflow twice in a row; then start a second run while the first is in its script (use a script with `sleep`, only in the owner's test) | Run 2 prints `unchanged` for every step and passes. The overlapping one prints `vm-setup: busy` and fails with 75 |
| V8 | `main` is protected and the Environment holds | `gh api repos/sudtanj/infrastructure/rulesets` and `gh api repos/sudtanj/infrastructure/environments/vm` | An active ruleset on the default branch with `pull_request`, `required_status_checks` (`test`), `non_fast_forward`, `deletion` and an empty `bypass_actors`; the Environment shows a custom branch policy for `main`. Run again after any repository settings change |

## Rollback of the setup

Delete the Environment and its variables, the provider and pool, the service account, the IAM bindings, the firewall rule and the `iap-ssh` tag. Turn `enable-oslogin` off only if the owner used metadata keys before, and then re-add those keys. OS Login keys from CI expire on their own after 10 minutes. Keep the ruleset on `main` even if the rest is removed.
