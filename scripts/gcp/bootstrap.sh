#!/usr/bin/bash
# One-time, repeatable GCP preparation for the CI VM presetup. Run it in the owner's shell, never
# in CI. Plan: specs/001-ci-vm-iap, interface "Bootstrap contract". Each step reads the current
# state and creates only what is missing; nothing is ever deleted and an existing firewall rule is
# never changed. It uses bash builtins, mktemp and gcloud.
set -euo pipefail
set -o errtrace
umask 077

usage() {
	echo "usage: bootstrap.sh VM ZONE [PROJECT_ID] [--new-key] [--enable-oslogin] [--allow-broad-vm-sa]" >&2
	exit 2
}

(($# >= 2 && $# <= 6)) || usage
vm=$1 zone=$2
shift 2
[[ -n $vm && -n $zone && $vm != -* && $zone != -* ]] || usage
project="" new_key=0 enable_oslogin=0 allow_broad=0
for arg in "$@"; do
	case $arg in
	--new-key) new_key=1 ;;
	--enable-oslogin) enable_oslogin=1 ;;
	--allow-broad-vm-sa) allow_broad=1 ;;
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
pause() { read -r -t "${BOOTSTRAP_RETRY_PAUSE:-10}" <> <(:) || :; }

# read_policy COMMAND...: prints the value; prints "unread" when the read fails for any reason
# other than NOT_FOUND (an unset policy).
read_policy() {
	local out
	if out=$("$@" 2>&1); then
		printf '%s' "$out"
	elif [[ $out != *NOT_FOUND* ]]; then
		printf unread
	fi
}

# opens_ssh ALLOWED: true when a comma or semicolon list of firewall "allowed" items covers tcp 22.
opens_ssh() {
	local item lo hi
	for item in ${1//[;,]/ }; do
		case $item in
		all | tcp) return 0 ;;
		tcp:*)
			[[ $item =~ ^tcp:([0-9]+)(-([0-9]+))?$ ]] || return 0
			lo=$((10#${BASH_REMATCH[1]}))
			hi=$((10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}))
			((lo <= 22 && 22 <= hi)) && return 0
			;;
		esac
	done
	return 1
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

legacy=$(read_policy gcloud resource-manager org-policies describe constraints/iam.disableServiceAccountKeyCreation \
	--project="$project" --effective --format='value(booleanPolicy.enforced)')
managed=$(read_policy gcloud org-policies describe iam.managed.disableServiceAccountKeyCreation \
	--project="$project" --effective --format='value(spec.rules[0].enforce)')
if [[ ${legacy^^} == *TRUE* || ${managed^^} == *TRUE* ]]; then
	die "the organisation blocks service account key creation; use the Workload Identity Federation fallback in the plan"
elif [[ $legacy == unread || $managed == unread ]]; then
	say "key policy not checked"
fi

# The VM's own service account is root's identity on the VM, so it must not be a broad one.
vm_sa=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(serviceAccounts[0].email)')
if [[ -z $vm_sa ]]; then
	say "vm service account absent"
else
	broad=""
	if [[ $vm_sa == *-compute"@"developer.gserviceaccount.com ]]; then
		broad="is the default compute service account"
	else
		roles_held=$(gcloud projects get-iam-policy "$project" --flatten='bindings[].members' \
			--filter="bindings.members='serviceAccount:$vm_sa' AND (bindings.role='roles/owner' OR bindings.role='roles/editor')" \
			--format='value(bindings.role)') || die "cannot read the project IAM policy"
		[[ -z $roles_held ]] || broad="holds roles/owner or roles/editor on the project"
	fi
	if [[ -n $broad ]]; then
		((allow_broad)) ||
			die "VM service account $vm_sa $broad. The CI identity is root on the VM, so it could use that account. Run the VM as a dedicated service account with no roles (quickstart step 0), or pass --allow-broad-vm-sa."
		echo "bootstrap: WARNING VM service account $vm_sa $broad; continuing because of --allow-broad-vm-sa"
	fi
fi

if ((enable_oslogin)); then
	account=$(gcloud config get-value account 2>/dev/null || true)
	[[ -n $account ]] || die "no active gcloud account"
	member=user:$account
	[[ $account == *.gserviceaccount.com ]] && member=serviceAccount:$account
	login_filter="bindings.members='$member' AND (bindings.role='roles/compute.osLogin' OR bindings.role='roles/compute.osAdminLogin')"
	holds=$(gcloud projects get-iam-policy "$project" --flatten='bindings[].members' \
		--filter="$login_filter" --format='value(bindings.role)')
	[[ -n $holds ]] || holds=$(gcloud compute instances get-iam-policy "$vm" --zone="$zone" --project="$project" \
		--flatten='bindings[].members' --filter="$login_filter" --format='value(bindings.role)')
	[[ -n $holds ]] ||
		die "the active account $account holds neither roles/compute.osLogin nor roles/compute.osAdminLogin on the project or the VM; OS Login would lock you out. Grant it first (quickstart step 0)."
fi
say "preflight present"

step=apis
for api in iap oslogin compute; do
	if [[ -n $(gcloud services list --enabled --project="$project" --filter="config.name='$api.googleapis.com'" --format='value(config.name)') ]]; then
		say "api-$api present"
	else
		gcloud services enable "$api.googleapis.com" --project="$project"
		say "api-$api created"
	fi
done

step=network
tag=iap-ssh
net=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(networkInterfaces[0].network)')
net=${net##*/}
tags=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(tags.items)')
if [[ ";$tags;" == *";$tag;"* ]]; then
	say "tag present"
else
	gcloud compute instances add-tags "$vm" --zone="$zone" --project="$project" --tags="$tag"
	say "tag created"
fi
rule=allow-ssh-from-iap-$net
if [[ -n $(gcloud compute firewall-rules list --project="$project" --filter="name='$rule'" --format='value(name)') ]]; then
	fw_ranges=$(gcloud compute firewall-rules describe "$rule" --project="$project" --format='value(sourceRanges.list())')
	fw_allowed=$(gcloud compute firewall-rules describe "$rule" --project="$project" --format='value(allowed[].map().firewall_rule().list())')
	fw_tags=$(gcloud compute firewall-rules describe "$rule" --project="$project" --format='value(targetTags.list())')
	fw_disabled=$(gcloud compute firewall-rules describe "$rule" --project="$project" --format='value(disabled)')
	fw_direction=$(gcloud compute firewall-rules describe "$rule" --project="$project" --format='value(direction)')
	fw_network=$(gcloud compute firewall-rules describe "$rule" --project="$project" --format='value(network)')
	[[ ${fw_ranges//;/,} == 35.235.240.0/20 && ${fw_allowed//;/,} == tcp:22 && ${fw_tags//;/,} == "$tag" &&
		${fw_disabled^^} == FALSE && $fw_direction == INGRESS && ${fw_network##*/} == "$net" ]] ||
		die "firewall rule $rule exists but is not exactly: enabled, ingress, network $net, source 35.235.240.0/20, allow tcp:22, target tag $tag. Fix it yourself; this script never changes a rule."
	say "firewall present"
else
	gcloud compute firewall-rules create "$rule" --project="$project" --network="$net" \
		--direction=INGRESS --allow=tcp:22 --source-ranges=35.235.240.0/20 --target-tags="$tag"
	say "firewall created"
fi
open_rules=$(gcloud compute firewall-rules list --project="$project" \
	--filter="direction=INGRESS AND disabled=false AND (sourceRanges:0.0.0.0/0 OR sourceRanges:'::/0')" \
	--format='value(name,allowed[].map().firewall_rule().list())')
while IFS=$'\t' read -r name allowed _; do
	[[ -n $name ]] || continue
	if opens_ssh "$allowed"; then
		echo "bootstrap: WARNING rule $name opens port 22 to the internet; after you confirm IAP login works, delete it yourself: gcloud compute firewall-rules delete $name --project=$project"
	fi
done <<<"$open_rules"

step=metadata
oslogin=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(metadata.items[key=enable-oslogin].value)')
guest=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(metadata.items[key=enable-guest-attributes].value)')
if [[ ${oslogin^^} == TRUE ]]; then
	say "oslogin present"
else
	echo "bootstrap: WARNING OS Login locks out ssh keys kept in instance or project metadata; make sure your own account can log in through OS Login first"
	if ((enable_oslogin)); then
		gcloud compute instances add-metadata "$vm" --zone="$zone" --project="$project" --metadata=enable-oslogin=TRUE
		say "oslogin created"
	else
		say "oslogin skipped: would set enable-oslogin=TRUE on $vm; run again with --enable-oslogin to apply it"
	fi
fi
if [[ ${guest^^} == TRUE ]]; then
	say "guest-attributes present"
else
	gcloud compute instances add-metadata "$vm" --zone="$zone" --project="$project" --metadata=enable-guest-attributes=TRUE
	say "guest-attributes created"
fi

step=account
sa_email="ci-deploy@$project.iam.gserviceaccount.com"
sa_new=0
if out=$(gcloud iam service-accounts describe "$sa_email" --project="$project" --format='value(email)' 2>&1); then
	say "account present"
elif [[ $out == *NOT_FOUND* ]]; then
	gcloud iam service-accounts create ci-deploy --project="$project" --display-name="CI deploy"
	sa_new=1
	say "account created"
else
	die "cannot read service account ci-deploy: $out"
fi

step=roles
retry_binds=$sa_new
cond=(--condition=None)
cond_filter=""
# bind ROLE GROUP RESOURCE_ARGS...: GROUP is the gcloud command group, for example "compute instances".
# A new account can take a minute to propagate, so its first bind is tried up to 3 times.
bind() {
	local role=$1 group=$2 attempt=1
	shift 2
	local -a words
	read -r -a words <<<"$group"
	if [[ -n $(gcloud "${words[@]}" get-iam-policy "$@" --flatten='bindings[].members' \
		--filter="bindings.role='$role' AND bindings.members='serviceAccount:$sa_email'$cond_filter" --format='value(bindings.role)') ]]; then
		say "$role present"
		return
	fi
	until gcloud "${words[@]}" add-iam-policy-binding "$@" --member="serviceAccount:$sa_email" --role="$role" "${cond[@]}"; do
		((retry_binds && attempt < 3)) || die "could not bind $role"
		attempt=$((attempt + 1))
		pause
	done
	retry_binds=0
	say "$role created"
}
bind roles/compute.viewer "compute instances" "$vm" --zone="$zone" --project="$project"
bind roles/compute.osAdminLogin "compute instances" "$vm" --zone="$zone" --project="$project"
# An unconditional tunnel binding for this account lets it reach every port; warn, never remove it.
tunnel_rows=$(gcloud iap web get-iam-policy --resource-type=iap_tunnel --instance="$vm" --zone="$zone" --project="$project" \
	--flatten='bindings[].members' \
	--filter="bindings.role='roles/iap.tunnelResourceAccessor' AND bindings.members='serviceAccount:$sa_email'" \
	--format='value(bindings.role,bindings.condition.expression)') || die "cannot read the IAP tunnel policy"
while IFS=$'\t' read -r row_role row_expr; do
	[[ -n $row_role && -z ${row_expr// /} ]] || continue
	echo "bootstrap: WARNING $sa_email has an unconditional roles/iap.tunnelResourceAccessor binding on $vm, which is broader than port 22; remove it yourself once the conditional one works"
done <<<"$tunnel_rows"
cond=(--condition='expression=destination.port == 22,title=ssh-port-22-only')
cond_filter=" AND bindings.condition.expression='destination.port == 22'"
bind roles/iap.tunnelResourceAccessor "iap web" --resource-type=iap_tunnel --instance="$vm" --zone="$zone" --project="$project"
cond=(--condition=None)
cond_filter=""
# gcloud compute ssh reads project metadata; compute.projects.get is the one project-wide permission.
project_role=ciDeployProjectGet
if [[ -n $(gcloud iam roles list --project="$project" --filter="name='projects/$project/roles/$project_role'" --format='value(name)') ]]; then
	say "role-$project_role present"
else
	gcloud iam roles create "$project_role" --project="$project" --title="CI deploy project read" \
		--description="compute.projects.get only, for gcloud compute ssh" --permissions=compute.projects.get --stage=GA
	say "role-$project_role created"
fi
bind "projects/$project/roles/$project_role" projects "$project"
[[ -z $vm_sa ]] || bind roles/iam.serviceAccountUser "iam service-accounts" "$vm_sa" --project="$project"

step=key
keys=$(gcloud iam service-accounts keys list --iam-account="$sa_email" --managed-by=user --project="$project" --format='value(name)')
if [[ -n $keys && $new_key == 0 ]]; then
	say "key present"
else
	d=$(mktemp -d)
	key_file=$d/key.json
	gcloud iam service-accounts keys create "$key_file" --iam-account="$sa_email" --project="$project" ||
		{ rmdir "$d" 2>/dev/null; die "could not create the key"; }
	say "key created, written to $key_file"
	for key in $keys; do
		say "old key ${key##*/}: delete it after Bitwarden holds the new key"
	done
	say "next: paste the key on one line (tr -d '\\n' < $key_file) into Bitwarden as GCP_SA_KEY, then delete the directory: rm -r $d"
	say "shred is unreliable on SSDs and copy-on-write file systems, so do not rely on it"
fi
