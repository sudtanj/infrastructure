#!/usr/bin/bash
# One-time, repeatable GCP preparation for the CI VM presetup. Run it in the owner's shell, never
# in CI. Plan: specs/001-ci-vm-iap, interface "Bootstrap contract". Each step reads the current
# state and creates only what is missing; nothing is ever deleted. It uses bash builtins and gcloud.
set -euo pipefail
set -o errtrace
umask 077

usage() {
	echo "usage: bootstrap.sh VM ZONE [PROJECT_ID] [--new-key]" >&2
	exit 2
}

(($# >= 2 && $# <= 4)) || usage
vm=$1 zone=$2
shift 2
[[ -n $vm && -n $zone && $vm != -* && $zone != -* ]] || usage
project="" new_key=0
for arg in "$@"; do
	case $arg in
	--new-key) new_key=1 ;;
	-*) usage ;;
	*)
		[[ -z $project ]] || usage
		project=$arg
		;;
	esac
done

step=preflight
trap 'echo "bootstrap: failed $step line $LINENO" >&2' ERR
say() { echo "bootstrap: $*"; }
die() {
	echo "bootstrap: $*" >&2
	exit 1
}

[[ -n $(gcloud auth list --filter=status:ACTIVE --format='value(account)') ]] ||
	die "gcloud is not signed in; run: gcloud auth login"
if [[ -z $project ]]; then
	project=$(gcloud config get-value project 2>/dev/null || true)
	[[ -n $project && $project != "(unset)" ]] ||
		die "no PROJECT_ID given and no active gcloud project"
fi
[[ -n $(gcloud projects describe "$project" --format='value(projectId)') ]] ||
	die "project $project not found"
[[ -n $(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(name)') ]] ||
	die "VM $vm not found in zone $zone"
key_policy=$(gcloud resource-manager org-policies describe constraints/iam.disableServiceAccountKeyCreation \
	--project="$project" --effective --format='value(booleanPolicy.enforced)' 2>/dev/null || true)
[[ $key_policy != True ]] ||
	die "the organisation blocks service account key creation; use the Workload Identity Federation fallback in the plan"
say "preflight present"

step=apis
for api in iap oslogin compute; do
	if [[ -n $(gcloud services list --enabled --project="$project" --filter="config.name:$api.googleapis.com" --format='value(config.name)') ]]; then
		say "api-$api present"
	else
		gcloud services enable "$api.googleapis.com" --project="$project"
		say "api-$api created"
	fi
done

step=network
net=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(networkInterfaces[0].network)')
net=${net##*/}
tags=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(tags.items)')
if [[ $tags == *iap-ssh* ]]; then
	say "tag present"
else
	gcloud compute instances add-tags "$vm" --zone="$zone" --project="$project" --tags=iap-ssh
	say "tag created"
fi
rule=allow-ssh-from-iap-$net
if [[ -n $(gcloud compute firewall-rules list --project="$project" --filter="name=$rule" --format='value(name)') ]]; then
	say "firewall present"
else
	gcloud compute firewall-rules create "$rule" --project="$project" --network="$net" \
		--direction=INGRESS --allow=tcp:22 --source-ranges=35.235.240.0/20 --target-tags=iap-ssh
	say "firewall created"
fi
while IFS=$'\t' read -r name allowed _; do
	[[ -n $name ]] || continue
	case ,$allowed, in
	*22* | *0-65535* | *all* | *,tcp,*)
		echo "bootstrap: WARNING rule $name opens port 22 to the internet; after you confirm IAP login works, delete it yourself: gcloud compute firewall-rules delete $name --project=$project"
		;;
	esac
done < <(gcloud compute firewall-rules list --project="$project" \
	--filter="direction=INGRESS AND disabled=false AND sourceRanges.list():0.0.0.0/0" \
	--format='value(name,allowed[].map().firewall_rule().list())')

step=metadata
oslogin=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(metadata.items[key=enable-oslogin].value)')
guest=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(metadata.items[key=enable-guest-attributes].value)')
if [[ $oslogin == TRUE && $guest == TRUE ]]; then
	say "metadata present"
else
	say "WARNING OS Login locks out ssh keys kept in instance or project metadata; make sure your own account can log in through OS Login first"
	gcloud compute instances add-metadata "$vm" --zone="$zone" --project="$project" \
		--metadata=enable-oslogin=TRUE,enable-guest-attributes=TRUE
	say "metadata created"
fi

step=account
sa_email="ci-deploy@$project.iam.gserviceaccount.com"
if gcloud iam service-accounts describe "$sa_email" --project="$project" >/dev/null 2>&1; then
	say "account present"
else
	gcloud iam service-accounts create ci-deploy --project="$project" --display-name="CI deploy"
	say "account created"
fi

step=roles
# bind ROLE GROUP RESOURCE_ARGS...: GROUP is the gcloud command group, for example "compute instances".
bind() {
	local role=$1 group=$2
	shift 2
	local -a words
	read -r -a words <<<"$group"
	if [[ -n $(gcloud "${words[@]}" get-iam-policy "$@" --flatten='bindings[].members' \
		--filter="bindings.role=$role AND bindings.members=serviceAccount:$sa_email" --format='value(bindings.role)') ]]; then
		say "$role present"
	else
		gcloud "${words[@]}" add-iam-policy-binding "$@" --member="serviceAccount:$sa_email" --role="$role"
		say "$role created"
	fi
}
bind roles/compute.viewer projects "$project"
bind roles/compute.osAdminLogin "compute instances" "$vm" --zone="$zone" --project="$project"
bind roles/iap.tunnelResourceAccessor "iap web" --resource-type=iap_tunnel --instance="$vm" --zone="$zone" --project="$project"
vm_sa=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(serviceAccounts[0].email)')
[[ -z $vm_sa ]] || bind roles/iam.serviceAccountUser "iam service-accounts" "$vm_sa" --project="$project"

step=key
keys=$(gcloud iam service-accounts keys list --iam-account="$sa_email" --managed-by=user --project="$project" --format='value(name)')
if [[ -n $keys && $new_key == 0 ]]; then
	say "key present"
else
	key_file=${TMPDIR:-/tmp}/ci-deploy-key-$$.json
	gcloud iam service-accounts keys create "$key_file" --iam-account="$sa_email" --project="$project"
	say "key created, written to $key_file"
	for key in $keys; do
		say "old key ${key##*/}: delete it after Bitwarden holds the new key"
	done
	say "next: store the key on one line as GCP_SA_KEY in Bitwarden (tr -d '\\n' < $key_file), then run: shred -u $key_file"
fi
