# Quickstart: one-time owner setup and live checks

Nobody has run anything below. Every command is unverified until the owner runs it, and several may need a flag fix. Replace the upper-case placeholders; keep real identifiers out of the repository. The agent that wrote this plan has no GCP access and ran none of it.

Run it from the owner's own shell with `gcloud` signed in as a project owner.

## Placeholders

`PROJECT_ID`, `PROJECT_NUMBER`, `ZONE`, `VM`, `NET` (the VM's network), `VMSA_EMAIL` (the VM's attached service account, if any), `REPO_ID` (the GitHub repository's numeric ID).

## Setup (once)

1. Enable the APIs.

   ```bash
   gcloud services enable iap.googleapis.com iamcredentials.googleapis.com sts.googleapis.com
   ```

2. Allow SSH from the IAP range only, and remove any rule that opens it to the internet.

   ```bash
   gcloud compute firewall-rules create allow-ssh-from-iap --network=NET \
     --direction=INGRESS --action=allow --rules=tcp:22 --source-ranges=35.235.240.0/20
   gcloud compute firewall-rules list --filter="sourceRanges:0.0.0.0/0 AND allowed[].ports:22"
   gcloud compute firewall-rules delete default-allow-ssh   # only if the list above shows it
   ```

3. Turn on OS Login and guest attributes (host key publishing) on the VM.

   ```bash
   gcloud compute instances add-metadata VM --zone=ZONE \
     --metadata=enable-oslogin=TRUE,enable-guest-attributes=TRUE
   ```

   Guest attributes publish host keys when the guest environment restarts; reboot the VM if V4 finds no keys (unverified).

4. Create the CI identity and grant it access to the one VM (owner decision 5, default).

   ```bash
   gcloud iam service-accounts create ci-deploy
   SA=ci-deploy@PROJECT_ID.iam.gserviceaccount.com
   gcloud compute instances add-iam-policy-binding VM --zone=ZONE \
     --member=serviceAccount:$SA --role=roles/compute.osAdminLogin
   gcloud iap web add-iam-policy-binding --resource-type=iap_tunnel \
     --zone=ZONE --instance=VM \
     --member=serviceAccount:$SA --role=roles/iap.tunnelResourceAccessor   # syntax unverified
   # only if the VM has an attached service account
   gcloud iam service-accounts add-iam-policy-binding VMSA_EMAIL \
     --member=serviceAccount:$SA --role=roles/iam.serviceAccountUser
   ```

   If V1 shows gcloud needs project-level reads, add the missing read role at project level and record which one (unverified). The fallback for the whole step is the project-level form: `gcloud projects add-iam-policy-binding PROJECT_ID --member=... --role=...` for the two roles.

5. Create the Workload Identity pool and provider, locked to this repository and `main`.

   ```bash
   REPO_ID=$(gh api repos/sudtanj/infrastructure --jq .id)
   gcloud iam workload-identity-pools create github --location=global
   gcloud iam workload-identity-pools providers create-oidc infrastructure \
     --location=global --workload-identity-pool=github \
     --issuer-uri=https://token.actions.githubusercontent.com \
     --attribute-mapping='google.subject=assertion.sub,attribute.repository_id=assertion.repository_id' \
     --attribute-condition="assertion.repository_id=='${REPO_ID}' && assertion.ref=='refs/heads/main'"
   gcloud iam service-accounts add-iam-policy-binding $SA \
     --role=roles/iam.workloadIdentityUser \
     --member="principalSet://iam.googleapis.com/projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/github/attribute.repository_id/${REPO_ID}"
   ```

6. Set the five repository variables (they are not secrets).

   ```bash
   gh variable set GCP_PROJECT_ID     --body PROJECT_ID
   gh variable set GCP_ZONE           --body ZONE
   gh variable set GCP_VM_NAME        --body VM
   gh variable set GCP_WIF_PROVIDER   --body projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/github/providers/infrastructure
   gh variable set GCP_SERVICE_ACCOUNT --body $SA
   ```

## Live checks

V1 to V4 run before implementation starts. V5 to V7 run on the first live runs of the job.

| ID | Check | Command or action | Expected |
|----|-------|-------------------|----------|
| V1 | The CI identity's roles are enough and its key expires | `gcloud compute ssh VM --zone=ZONE --project=PROJECT_ID --tunnel-through-iap --quiet --ssh-key-expire-after=10m --impersonate-service-account=$SA --command='sudo id -u'` | Prints `0`; no permission error. Record every role added beyond step 4 |
| V2 | Exit code and streamed script work | Same command with `--command='sudo bash -c "$(cat)"' < t.sh`, where `t.sh` is `echo one`, then `exit 7`. Then `echo $?` | Prints `one`; `$?` is `7`. Also run once with `exit 0` and once with a missing VM name to see 255 or a gcloud error code |
| V3 | A tunnel failure is distinguishable | Run V2 with a wrong `--zone` or a stopped VM | Non-zero exit and a message naming the instance or tunnel |
| V4 | Host key verification works and fails closed | Add `--strict-host-key-checking=yes` to V2, then change nothing; run `gcloud compute instances get-guest-attributes VM --zone=ZONE --query-path=hostkeys/` | Connects. Guest attributes list the host keys. A forged known_hosts entry makes the connection fail |
| V5 | A non-`main` ref cannot authenticate | In GitHub, run the workflow from a branch with `workflow_dispatch` once implemented | The job is skipped by its `if`. Remove the `if` temporarily on a test branch to confirm that `auth` also fails with a condition error |
| V6 | No rule opens SSH to the internet | `gcloud compute firewall-rules list --filter="sourceRanges:0.0.0.0/0 AND allowed[].ports:22"` | Empty output |
| V7 | The script is idempotent live | Dispatch the workflow twice in a row | Run 2 prints `unchanged` for every step and passes; two overlapping dispatches run one after the other |

## Rollback of the setup

Delete the provider and pool, the service account, the firewall rule and the repository variables. Set `enable-oslogin` back only if the owner used metadata keys before. OS Login keys from CI expire on their own after 10 minutes.
