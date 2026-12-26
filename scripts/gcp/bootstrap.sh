#!/usr/bin/bash
# One-time, repeatable GCP setup for the CI VM presetup. Run it in Cloud Shell as the owner, never
# in CI. Plan: specs/001-ci-vm-iap, interface "Bootstrap contract". Each step reads the current
# state and creates only what is missing; nothing is ever deleted and an existing firewall rule is
# never changed. It uses bash builtins, rm and gcloud.
set -euo pipefail
set -o errtrace
# gcloud asks hidden questions (e.g. "enable orgpolicy API?") when stderr is captured; never wait on them.
export CLOUDSDK_CORE_DISABLE_PROMPTS=1
umask 077

usage() {
	echo "usage: bootstrap.sh PROJECT_ID ZONE VM [--new-key] [--allow-broad-vm-sa]" >&2
	exit 2
}

(($# >= 3)) || usage
project=$1 zone=$2 vm=$3
shift 3
[[ -n $project && -n $zone && -n $vm && $project != -* && $zone != -* && $vm != -* ]] || usage
new_key=0 allow_broad=0
for arg in "$@"; do
	case $arg in
	--new-key) new_key=1 ;;
	--allow-broad-vm-sa) allow_broad=1 ;;
	*) usage ;;
	esac
done

step=preflight
vm_stopped=0
on_err() {
	# errtrace also fires inside $(...) subshells; report once, from the main shell.
	((BASH_SUBSHELL == 0)) || return 0
	echo "bootstrap: failed $step line $1" >&2
	if ((vm_stopped)); then
		echo "bootstrap: the VM $vm is stopped or stopping; start it with: gcloud compute instances start $vm --zone=$zone --project=$project" >&2
	fi
}
trap 'on_err $LINENO' ERR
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

say "project $project, zone $zone, VM $vm: checking sign-in, project and VM"
account=$(gcloud auth list --filter=status:ACTIVE --format='value(account)')
[[ -n $account ]] || die "gcloud is not signed in; run: gcloud auth login"
[[ -n $(gcloud projects describe "$project" --format='value(projectId)') ]] ||
	die "project $project not found"
[[ -n $(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(name)') ]] ||
	die "VM $vm not found in zone $zone"

say "checking the service account key policy"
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
say "checking the VM service account"
vm_sa=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(serviceAccounts[0].email)')
swap_sa=0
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
		if ((allow_broad)); then
			echo "bootstrap: WARNING VM service account $vm_sa $broad; continuing because of --allow-broad-vm-sa"
		else
			swap_sa=1
		fi
	fi
fi

# The firewall rule is only read here, so a mismatch dies before the VM is touched. It is created later.
say "checking the IAP firewall rule"
tag=iap-ssh
net=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(networkInterfaces[0].network)')
net=${net##*/}
rule=allow-ssh-from-iap-$net
fw_exists=0
if [[ -n $(gcloud compute firewall-rules list --project="$project" --filter="name='$rule'" --format='value(name)') ]]; then
	fw_exists=1
	fw_ranges=$(gcloud compute firewall-rules describe "$rule" --project="$project" --format='value(sourceRanges.list())')
	fw_allowed=$(gcloud compute firewall-rules describe "$rule" --project="$project" --format='value(allowed[].map().firewall_rule().list())')
	fw_tags=$(gcloud compute firewall-rules describe "$rule" --project="$project" --format='value(targetTags.list())')
	fw_disabled=$(gcloud compute firewall-rules describe "$rule" --project="$project" --format='value(disabled)')
	fw_direction=$(gcloud compute firewall-rules describe "$rule" --project="$project" --format='value(direction)')
	fw_network=$(gcloud compute firewall-rules describe "$rule" --project="$project" --format='value(network)')
	[[ ${fw_ranges//;/,} == 35.235.240.0/20 && ${fw_allowed//;/,} == tcp:22 && ${fw_tags//;/,} == "$tag" &&
		${fw_disabled^^} == FALSE && $fw_direction == INGRESS && ${fw_network##*/} == "$net" ]] ||
		die "firewall rule $rule exists but is not exactly: enabled, ingress, network $net, source 35.235.240.0/20, allow tcp:22, target tag $tag. Fix it yourself; this script never changes a rule."
fi

# warn_if_vm_not_running: a rerun after a partial failure can leave the VM stopped.
warn_if_vm_not_running() {
	local status
	status=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(status)')
	[[ $status == RUNNING ]] ||
		echo "bootstrap: WARNING VM $vm is $status; start it with: gcloud compute instances start $vm --zone=$zone --project=$project"
}
warn_if_vm_not_running
say "preflight present"

step=vm-sa
say "== vm-sa"
if ((swap_sa)); then
	new_sa=vm-runner@$project.iam.gserviceaccount.com
	say "VM service account $vm_sa $broad. The CI identity is root on the VM, so it could use that account."
	say "the VM $vm will be stopped and restarted to switch it to $new_sa with scope logging-write"
	say "workloads on the VM that relied on the access of $vm_sa will lose it"
	say "an ephemeral external IP changes when the VM stops and starts"
	# BOOTSTRAP_TTY is test-only: where the answer is read from.
	tty=${BOOTSTRAP_TTY:-/dev/tty}
	{ : <"$tty"; } 2>/dev/null || die "no terminal to confirm on; run it interactively or pass --allow-broad-vm-sa"
	say "Continue? [y/N]"
	answer=""
	read -r answer <"$tty" || :
	[[ $answer == [yY] ]] || die "stopped, nothing changed. Answer y to switch the VM service account, or pass --allow-broad-vm-sa to keep $vm_sa."
	if out=$(gcloud iam service-accounts describe "$new_sa" --project="$project" --format='value(email)' 2>&1); then
		say "vm-runner present"
	elif [[ $out == *NOT_FOUND* ]]; then
		gcloud iam service-accounts create vm-runner --project="$project" --display-name="VM runner"
		say "vm-runner created"
	else
		die "cannot read service account vm-runner: $out"
	fi
	# vm-runner can take a minute to propagate; set-service-account would fail on a stopped VM.
	attempt=1
	until gcloud iam service-accounts describe "$new_sa" --project="$project" --format='value(email)' >/dev/null 2>&1; do
		((attempt < 3)) || die "service account vm-runner is not visible yet; nothing was stopped. Run the script again in a minute."
		attempt=$((attempt + 1))
		pause
	done
	vm_status=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(status)')
	if [[ $vm_status == RUNNING ]]; then
		vm_stopped=1
		gcloud compute instances stop "$vm" --zone="$zone" --project="$project"
	fi
	gcloud compute instances set-service-account "$vm" --zone="$zone" --project="$project" \
		--service-account="$new_sa" --scopes=logging-write
	if [[ $vm_status == RUNNING ]]; then
		gcloud compute instances start "$vm" --zone="$zone" --project="$project"
		vm_stopped=0
	fi
	say "vm service account created: $new_sa"
	vm_sa=$new_sa
fi

step=apis
say "== apis"
for api in iap oslogin compute; do
	if [[ -n $(gcloud services list --enabled --project="$project" --filter="config.name='$api.googleapis.com'" --format='value(config.name)') ]]; then
		say "api-$api present"
	else
		gcloud services enable "$api.googleapis.com" --project="$project"
		say "api-$api created"
	fi
done

step=network
say "== network"
tags=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(tags.items)')
if [[ ";$tags;" == *";$tag;"* ]]; then
	say "tag present"
else
	gcloud compute instances add-tags "$vm" --zone="$zone" --project="$project" --tags="$tag"
	say "tag created"
fi
if ((fw_exists)); then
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

step=self-login
say "== self-login"
member=user:$account
[[ $account == *.gserviceaccount.com ]] && member=serviceAccount:$account
login_filter="bindings.members='$member' AND (bindings.role='roles/compute.osLogin' OR bindings.role='roles/compute.osAdminLogin')"
holds=$(gcloud projects get-iam-policy "$project" --flatten='bindings[].members' \
	--filter="$login_filter" --format='value(bindings.role)')
[[ -n $holds ]] || holds=$(gcloud compute instances get-iam-policy "$vm" --zone="$zone" --project="$project" \
	--flatten='bindings[].members' --filter="$login_filter" --format='value(bindings.role)')
if [[ -n $holds ]]; then
	say "self-login present"
else
	gcloud compute instances add-iam-policy-binding "$vm" --zone="$zone" --project="$project" \
		--member="$member" --role=roles/compute.osAdminLogin --condition=None
	say "self-login created"
fi

step=metadata
say "== metadata"
# describe has no --filter; read every key,value pair and match here.
meta=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --flatten='metadata.items[]' --format='csv[no-heading](metadata.items.key,metadata.items.value)')
meta=$'\n'${meta^^}$'\n'
if [[ $meta == *$'\nENABLE-OSLOGIN,TRUE\n'* ]]; then
	say "oslogin present"
else
	echo "bootstrap: WARNING OS Login locks out ssh keys kept in instance or project metadata; they stop working once it is on. $account keeps access through its OS Login role"
	gcloud compute instances add-metadata "$vm" --zone="$zone" --project="$project" --metadata=enable-oslogin=TRUE
	say "oslogin created"
fi
if [[ $meta == *$'\nENABLE-GUEST-ATTRIBUTES,TRUE\n'* ]]; then
	say "guest-attributes present"
else
	gcloud compute instances add-metadata "$vm" --zone="$zone" --project="$project" --metadata=enable-guest-attributes=TRUE
	say "guest-attributes created"
fi
# The guest agent publishes host keys at boot; dilu-gcp-ssh pins them and refuses to connect without an ed25519 key.
if keys=$(gcloud compute instances get-guest-attributes "$vm" --zone="$zone" --project="$project" --query-path=hostkeys/ \
	--flatten='queryValue.items[]' --format='value(queryValue.items.key)' 2>&1) && [[ $keys == *ssh-ed25519* ]]; then
	say "hostkeys present"
else
	echo "bootstrap: WARNING no ssh-ed25519 host key is published in guest attributes; reboot the VM once so it publishes one, then run this script again to check"
fi

step=account
say "== account"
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
say "== roles"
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
bind roles/compute.osAdminLogin "compute instances" "$vm" --zone="$zone" --project="$project"
# An unconditional tunnel binding for this account lets it reach every port; warn, never remove it.
# Bound on the project: GA gcloud has no instance-level iap_tunnel policy. ci-deploy can log in only to this VM (OS Login role above).
say "checking the IAP tunnel binding"
tunnel_rows=$(gcloud projects get-iam-policy "$project" \
	--flatten='bindings[].members' \
	--filter="bindings.role='roles/iap.tunnelResourceAccessor' AND bindings.members='serviceAccount:$sa_email'" \
	--format='value(bindings.role,bindings.condition.expression)') || die "cannot read the IAP tunnel policy"
while IFS=$'\t' read -r row_role row_expr; do
	[[ -n $row_role && -z ${row_expr// /} ]] || continue
	echo "bootstrap: WARNING $sa_email has an unconditional roles/iap.tunnelResourceAccessor binding on project $project, which is broader than port 22; remove it yourself once the conditional one works"
done <<<"$tunnel_rows"
cond=(--condition='expression=destination.port == 22,title=ssh-port-22-only')
cond_filter=" AND bindings.condition.expression='destination.port == 22'"
bind roles/iap.tunnelResourceAccessor projects "$project"
cond=(--condition=None)
cond_filter=""
# dilu-gcp-ssh calls only getGuestAttributes (host keys); osAdminLogin carries instances.get for the login.
# No destination.ip condition on the tunnel binding: the VM's internal IP can change when the script restarts it.
vm_role=ciDeployVmRead
vm_perms=compute.instances.getGuestAttributes
if role_perms=$(gcloud iam roles describe "$vm_role" --project="$project" --format='value(includedPermissions.list())' 2>&1); then
	role_perms=${role_perms//;/,}
	role_deleted=$(gcloud iam roles describe "$vm_role" --project="$project" --format='value(deleted)')
	if [[ ${role_deleted^^} == TRUE ]]; then
		gcloud iam roles undelete "$vm_role" --project="$project"
		retry_binds=1
		say "role-$vm_role undeleted"
	fi
	if [[ $role_perms != "$vm_perms" ]]; then
		gcloud iam roles update "$vm_role" --project="$project" --permissions="$vm_perms"
		say "role-$vm_role updated"
	elif [[ ${role_deleted^^} != TRUE ]]; then
		say "role-$vm_role present"
	fi
elif [[ $role_perms == *NOT_FOUND* ]]; then
	gcloud iam roles create "$vm_role" --project="$project" --title="CI deploy VM read" \
		--description="compute.instances.getGuestAttributes, for dilu-gcp-ssh" \
		--permissions="$vm_perms" --stage=GA
	retry_binds=1
	say "role-$vm_role created"
else
	die "cannot read role $vm_role: $role_perms"
fi
bind "projects/$project/roles/$vm_role" "compute instances" "$vm" --zone="$zone" --project="$project"
# Older runs bound broader roles; this script never removes a binding.
if [[ -n $(gcloud compute instances get-iam-policy "$vm" --zone="$zone" --project="$project" --flatten='bindings[].members' \
	--filter="bindings.role='roles/compute.viewer' AND bindings.members='serviceAccount:$sa_email'" --format='value(bindings.role)') ]]; then
	echo "bootstrap: WARNING $sa_email still holds roles/compute.viewer on $vm from an older run; remove it yourself, it is no longer needed"
fi
old_rows=$(gcloud projects get-iam-policy "$project" --flatten='bindings[].members' \
	--filter="bindings.members='serviceAccount:$sa_email' AND (bindings.role='roles/compute.viewer' OR bindings.role='projects/$project/roles/ciDeployProjectGet')" \
	--format='value(bindings.role)') || die "cannot read the project IAM policy"
while IFS=$'\t' read -r old_role _; do
	[[ -n $old_role ]] || continue
	echo "bootstrap: WARNING $sa_email still holds $old_role on project $project from an older run; remove it yourself, it is no longer needed"
done <<<"$old_rows"
[[ -z $vm_sa ]] || bind roles/iam.serviceAccountUser "iam service-accounts" "$vm_sa" --project="$project"

step=key
say "== key"
keys=$(gcloud iam service-accounts keys list --iam-account="$sa_email" --managed-by=user --project="$project" --format='value(name)')
key_file=""
if [[ -n $keys && $new_key == 0 ]]; then
	say "key present"
else
	src=${BASH_SOURCE[0]}
	[[ $src == */* ]] || src=./$src # run as "bash bootstrap.sh" from scripts/gcp
	root=$(cd -- "${src%/*}/../.." && pwd)
	key_file=$root/gcp-sa-key.json
	# A zero-byte file holds nothing to lose; any content is never overwritten.
	[[ ! -s $key_file ]] || die "$key_file already exists; delete the old file first (rm $key_file), then run this again"
	gcloud iam service-accounts keys create "$key_file" --iam-account="$sa_email" --project="$project" ||
		{ rm -f -- "$key_file"; die "could not create the key"; }
	# One line for Bitwarden; the \n escapes inside private_key stay as they are.
	key=$(<"$key_file")
	printf '%s\n' "${key//[$'\r\n']/}" >"$key_file"
	say "key written to $key_file (one line, mode 600)"
	for key in $keys; do
		say "old key ${key##*/}: delete it after Bitwarden holds the new key"
	done
fi

warn_if_vm_not_running
say "next steps:"
if [[ -n $key_file ]]; then
	say "1. open $key_file in the Cloud Shell editor, or download it (Cloud Shell menu > Download); copy its whole content into Bitwarden as GCP_SA_KEY, then delete the file with: rm $key_file"
fi
say "2. add these to Bitwarden: GCP_PROJECT_ID=$project GCP_ZONE=$zone GCP_VM_NAME=$vm"
say "3. test IAP login: run the vm-setup job from main in GitHub Actions"
say "4. remove any 0.0.0.0/0 port 22 rule listed above, once that job passes"
