#!/usr/bin/bash
# Drives scripts/gcp/bootstrap.sh against a stub gcloud (an exported shell function) and checks its
# logic: usage before any gcloud call, check before create, nothing created when everything is
# present, each item created once and in order when missing, the key never printed, nothing
# deleted. Plan: specs/001-ci-vm-iap S4, AC-018, invariant I13. The stub tests the script's logic,
# not GCP; quickstart V10 runs the real thing twice.
#
# How the stub answers (read it before changing the script's gcloud calls):
#  - It logs every call to fd 9 as "STUBCALL <args>" (the test points fd 9 at the captured output, so
#    a script that redirects stdout or stderr cannot hide a call). The test reads the log from the combined
#    output, so call order and script output stay interleaved.
#  - A call is a write when one of its words is create, enable, add-tags, add-metadata,
#    add-iam-policy-binding, set-iam-policy, update, patch, delete or a remove-* verb.
#  - STUB_PRESENT is a comma list of what already exists: apis, tag, fw, meta, sa, key, viewer,
#    osadmin, tunnel. Reads answer from it, using the --format and --filter text of the call to
#    tell which item is asked about (firewall rule, service name, role, tag, metadata key).
#  - Reads print a bare value, as --format=value(...) would. A missing firewall rule or service
#    account makes describe fail with NOT_FOUND; list calls print nothing.
# The script must run on bash builtins and gcloud alone: it runs here with an empty PATH.
#
# ponytail: the stub knows the gcloud verbs the plan names. A different but valid call shape may
# need a line in the stub; keep the stub honest rather than loosening the assertions.
set -uo pipefail
shopt -s nullglob
cd "${0%/*}/.." || exit 1

script=scripts/gcp/bootstrap.sh
fail=0
msgs=()
bad() { msgs+=("FAIL $1"); }

at=@
STUB_KEY_TEXT="FAKEKEYTEXT-$RANDOM-$RANDOM-$RANDOM-ZZ"
STUB_ACCOUNT="owner${at}example.test"
STUB_SA_EMAIL="ci-deploy${at}placeholder-project.example.test"
tmp=${TMPDIR:-/tmp}
[[ -d $tmp && -w $tmp ]] || tmp=$PWD
export STUB_KEY_TEXT STUB_ACCOUNT STUB_SA_EMAIL
export TMPDIR=$tmp

all_present=apis,tag,fw,meta,sa,key,viewer,osadmin,tunnel

gcloud() {
	local -a args=("$@")
	local a=" $* " fmt="" filt="" i w prev="" prev2="" file="" is_write=0 vmname=placeholder-vm
	printf 'STUBCALL %s\n' "$*" >&9
	has() { [[ ,${STUB_PRESENT:-}, == *",$1,"* ]]; }
	for ((i = 0; i < ${#args[@]}; i++)); do
		w=${args[i]}
		case $w in
		--format=*) fmt=${w#--format=} ;;
		--filter=*) filt=${w#--filter=} ;;
		--format) fmt=${args[i + 1]:-} ;;
		--filter) filt=${args[i + 1]:-} ;;
		create | enable | disable | delete | add-tags | remove-tags | add-metadata | remove-metadata | \
			add-iam-policy-binding | remove-iam-policy-binding | set-iam-policy | update | patch)
			is_write=1
			;;
		esac
		prev2=$prev
		prev=$w
	done
	[[ ${args[0]:-} == config ]] && is_write=0
	local q="$fmt $filt $a"

	if ((is_write)); then
		if [[ $a == *" keys create "* ]]; then
			for ((i = 0; i < ${#args[@]}; i++)); do
				if [[ ${args[i]} == create && ${args[i - 1]:-} == keys ]]; then
					file=${args[i + 1]:-}
					break
				fi
			done
			[[ -n $file && $file != --* ]] && printf '%s\n' "$STUB_KEY_TEXT" >"$file"
			echo "Created key [STUBKEYID] of type [json] as [KEYFILE] for [account]" >&2
		fi
		return 0
	fi

	case $a in
	*" config "*) echo placeholder-project ;;
	*" auth "*) printf '%s\n' "$STUB_ACCOUNT" ;;
	*" projects describe "*) echo placeholder-project ;;
	*get-iam-policy*)
		local r short member="serviceAccount:$STUB_SA_EMAIL" asked=0
		for r in compute.viewer:viewer compute.osAdminLogin:osadmin iap.tunnelResourceAccessor:tunnel iam.serviceAccountUser:sauser; do
			short=${r#*:}
			r=roles/${r%:*}
			if [[ $q == *"$r"* ]]; then
				asked=1
				has "$short" && printf '%s\t%s\n' "$r" "$member"
			fi
		done
		if ((!asked)); then
			for r in compute.viewer:viewer compute.osAdminLogin:osadmin iap.tunnelResourceAccessor:tunnel; do
				has "${r#*:}" && printf 'roles/%s\t%s\n' "${r%:*}" "$member"
			done
		fi
		;;
	*" services "*)
		local s
		for s in iap oslogin compute; do
			[[ $q == *"$s.googleapis.com"* ]] || continue
			has apis && echo "$s.googleapis.com"
			return 0
		done
		has apis && printf '%s\n' iap.googleapis.com oslogin.googleapis.com compute.googleapis.com
		;;
	*firewall-rules*" describe "*)
		if has fw; then
			echo allow-ssh-from-iap-default
		else
			echo "ERROR: (gcloud.compute.firewall-rules.describe) NOT_FOUND: resource not found" >&2
			return 1
		fi
		;;
	*firewall-rules*" list "*)
		if [[ $q == *0.0.0.0/0* || $q == *tcp:0-65535* ]]; then
			[[ ${STUB_OPEN_RULE:-0} == 1 ]] && printf 'open-ssh-placeholder\ttcp:22\t0.0.0.0/0\n'
		elif [[ $q == *allow-ssh-from-iap* ]]; then
			has fw && printf 'allow-ssh-from-iap-default\ttcp:22\t35.235.240.0/20\n'
		else
			has fw && printf 'allow-ssh-from-iap-default\ttcp:22\t35.235.240.0/20\n'
			[[ ${STUB_OPEN_RULE:-0} == 1 ]] && printf 'open-ssh-placeholder\ttcp:22\t0.0.0.0/0\n'
		fi
		;;
	*service-accounts*keys*" list "*)
		has key && printf 'KEYIDEXISTING0001\n'
		;;
	*service-accounts*" describe "*)
		if has sa; then
			printf '%s\n' "$STUB_SA_EMAIL"
		else
			echo "ERROR: (gcloud.iam.service-accounts.describe) NOT_FOUND: not found" >&2
			return 1
		fi
		;;
	*service-accounts*" list "*)
		has sa && printf '%s\n' "$STUB_SA_EMAIL"
		;;
	*" instances "*describe*)
		case $fmt in
		*tags*) has tag && echo iap-ssh ;;
		*enable-oslogin*) has meta && echo TRUE ;;
		*enable-guest-attributes*) has meta && echo TRUE ;;
		*metadata*) has meta && echo "enable-oslogin=TRUE enable-guest-attributes=TRUE" ;;
		*serviceAccounts*) : ;;
		*network*) echo default ;;
		*) echo "$vmname" ;;
		esac
		;;
	*" instances "*list*) echo "$vmname" ;;
	*org-policies* | *constraints/*) echo "constraint: constraints/iam.disableServiceAccountKeyCreation" ;;
	*) : ;;
	esac
	return 0
}
export -f gcloud

# run_bootstrap SOURCE PRESENT OPEN ARGS...: SOURCE is a path, or "text:<script text>".
# Sets out (everything), sout (script output without stub log lines), rc, calls[] (stub log).
run_bootstrap() {
	local src=$1 present=$2 open=$3
	shift 3
	if [[ $src == text:* ]]; then
		out=$(cd "$tmp" && STUB_PRESENT=$present STUB_OPEN_RULE=$open PATH=/nonexistent "$BASH" -c "${src#text:}" bootstrap-under-test "$@" 2>&1 9>&1)
	else
		out=$(cd "$tmp" && STUB_PRESENT=$present STUB_OPEN_RULE=$open PATH=/nonexistent "$BASH" "$src" "$@" 2>&1 9>&1)
	fi
	rc=$?
	calls=()
	sout=""
	local l
	while IFS= read -r l || [[ -n $l ]]; do
		if [[ $l == "STUBCALL "* ]]; then calls+=("${l#STUBCALL }"); else sout+="$l"$'\n'; fi
	done <<<"$out"
}

is_write() { # call text
	local w
	for w in $1; do
		case $w in
		create | enable | disable | delete | add-tags | remove-tags | add-metadata | remove-metadata | \
			add-iam-policy-binding | remove-iam-policy-binding | set-iam-policy | update | patch) return 0 ;;
		esac
	done
	return 1
}
category() { # call text -> echo category
	local c=" $1 "
	[[ $c == " config "* ]] && return
	is_write "$1" || return
	case $c in
	*" keys create "*) echo key ;;
	*" firewall-rules create "*) echo fw ;;
	*" service-accounts create "*) echo sa ;;
	*" services enable "*) echo apis ;;
	*" add-tags "*) echo tag ;;
	*" add-metadata "*) echo meta ;;
	*" add-iam-policy-binding "*) echo bind ;;
	*) echo other ;;
	esac
}
count_sub() { # text sub
	local t=$1 n=0
	while [[ $t == *"$2"* ]]; do
		((n++))
		t=${t#*"$2"}
	done
	printf '%s' "$n"
}
write_calls() { # prints write calls, one per line
	local c
	for c in "${calls[@]}"; do
		[[ $c == config\ * ]] && continue
		is_write "$c" && printf '%s\n' "$c"
	done
}
no_key_leak() { # name
	[[ $out != *"$STUB_KEY_TEXT"* ]] || bad "$1: the key text appears on stdout or stderr"
}
drop_keyfile() { # truncate the key file the stub wrote, whatever its name
	local c p
	for c in "${calls[@]}"; do
		if [[ $c =~ keys\ create\ ([^[:space:]]+) ]]; then
			p=${BASH_REMATCH[1]}
			[[ -f $p ]] && : >"$p"
		fi
	done
}

# --- the checks, as functions so the self-test can run them against good and bad scripts ----------

check_usage() { # name source
	local name=$1 src=$2 args
	local -a cases=("" "vm" "|zone" "vm|" "vm zone project --new-key extra" "--new-key")
	for args in "${cases[@]}"; do
		local -a argv=()
		if [[ $args == *"|"* ]]; then
			argv=("${args%%|*}" "${args#*|}")
		else
			read -r -a argv <<<"$args"
		fi
		run_bootstrap "$src" "$all_present" 0 "${argv[@]}"
		((rc == 2)) || bad "$name: usage case [$args] should exit 2, got $rc"
		((${#calls[@]} == 0)) || bad "$name: usage case [$args] called gcloud before checking arguments (${calls[0]:-})"
		[[ $sout == *[Uu]sage* ]] || bad "$name: usage case [$args] printed no usage text"
	done
}

check_all_present() { # name source
	local name=$1 src=$2 w n
	run_bootstrap "$src" "$all_present" 1 placeholder-vm placeholder-zone placeholder-project
	((rc == 0)) || bad "$name: all present should exit 0, got $rc"
	w=$(write_calls)
	[[ -z $w ]] || bad "$name: all present, but it made write calls: ${w//$'\n'/ ; }"
	((${#calls[@]} > 0)) || bad "$name: all present, but it made no gcloud call at all"
	[[ $sout != *created* ]] || bad "$name: all present, but the output says created"
	n=$(count_sub "$sout" "bootstrap: ")
	((n >= 5)) || bad "$name: expected a 'bootstrap: <step> present' line per step, found $n bootstrap lines"
	[[ $sout == *present* ]] || bad "$name: all present, but no step is reported as present"
	[[ $sout == *open-ssh-placeholder* ]] || bad "$name: an open port 22 rule exists and must be listed"
	no_key_leak "$name all present"
	drop_keyfile
}

check_never_deletes() { # name source
	local name=$1 src=$2 present c
	for present in "" "$all_present" "apis,tag,fw"; do
		run_bootstrap "$src" "$present" 1 placeholder-vm placeholder-zone placeholder-project
		for c in "${calls[@]}"; do
			[[ " $c " == *" delete "* || $c == *remove-* ]] && bad "$name: made a delete call [present=$present]: $c"
		done
		drop_keyfile
	done
}

check_all_missing() { # name source
	local name=$1 src=$2 w c cat seen="" last=0 idx p sup
	run_bootstrap "$src" "" 0 placeholder-vm placeholder-zone placeholder-project
	((rc == 0)) || bad "$name: all missing should exit 0, got $rc"
	w=$(write_calls)
	no_key_leak "$name all missing"
	local joined=$w
	local -A first=() cnt=()
	idx=0
	for c in "${calls[@]}"; do
		((idx++))
		cat=$(category "$c")
		[[ -n $cat ]] || continue
		cnt[$cat]=$((${cnt[$cat]:-0} + 1))
		[[ -n ${first[$cat]:-} ]] || first[$cat]=$idx
	done
	for cat in fw sa key tag meta; do
		((${cnt[$cat]:-0} == 1)) || bad "$name: all missing, expected exactly 1 $cat create, saw ${cnt[$cat]:-0}"
	done
	for p in iap oslogin compute; do
		((  $(count_sub "$joined" "$p.googleapis.com") == 1)) || bad "$name: API $p should be enabled once"
	done
	for p in roles/compute.viewer roles/compute.osAdminLogin roles/iap.tunnelResourceAccessor; do
		(($(count_sub "$joined" "$p") == 1)) || bad "$name: role $p should be bound once, saw $(count_sub "$joined" "$p")"
	done
	(($(count_sub "$joined" "enable-oslogin=TRUE") == 1)) || bad "$name: enable-oslogin=TRUE should be set once"
	(($(count_sub "$joined" "enable-guest-attributes=TRUE") == 1)) || bad "$name: enable-guest-attributes=TRUE should be set once"
	[[ $joined == *iap-ssh* ]] || bad "$name: the VM should be tagged iap-ssh"
	[[ $joined == *35.235.240.0/20* ]] || bad "$name: the firewall rule should allow the IAP range 35.235.240.0/20"
	[[ $joined == *tcp:22* ]] || bad "$name: the firewall rule should allow tcp:22 only"

	# documented order: apis, tag and rule, metadata, service account, bindings, key
	local -a order=(apis fw sa bind key)
	local prev=0 o
	for o in "${order[@]}"; do
		if [[ -z ${first[$o]:-} ]]; then
			bad "$name: no $o call in an all-missing run"
			continue
		fi
		((first[$o] >= prev)) || bad "$name: $o happens before an earlier step (order: apis, tag/rule, metadata, account, bindings, key)"
		prev=${first[$o]}
	done
	[[ -z ${first[tag]:-} || -z ${first[apis]:-} ]] || ((first[tag] > first[apis])) || bad "$name: tagging the VM should come after enabling APIs"
	[[ -z ${first[meta]:-} || -z ${first[fw]:-} ]] || ((first[meta] > first[fw])) || bad "$name: metadata (step 4) should come after the firewall rule (step 3)"
	[[ -z ${first[meta]:-} || -z ${first[tag]:-} ]] || ((first[meta] > first[tag])) || bad "$name: metadata (step 4) should come after tagging (step 3)"
	[[ -z ${first[sa]:-} || -z ${first[meta]:-} ]] || ((first[sa] > first[meta])) || bad "$name: the service account (step 5) should come after metadata (step 4)"

	# check before create: every write call has an earlier describe, list or policy read of its kind
	idx=0
	local k found j
	for c in "${calls[@]}"; do
		((idx++))
		cat=$(category "$c")
		[[ -n $cat && $cat != other ]] || continue
		case $cat in
		key) k=keys ;;
		fw) k=firewall-rules ;;
		sa) k=service-accounts ;;
		apis) k=services ;;
		tag | meta) k=instances ;;
		bind) k=get-iam-policy ;;
		esac
		found=0
		for ((j = 0; j < idx - 1; j++)); do
			sup=${calls[j]}
			is_write "$sup" && continue
			if [[ $sup == *"$k"* && ( $sup == *describe* || $sup == *list* || $sup == *get-iam-policy* ) ]]; then
				found=1
				break
			fi
		done
		((found)) || bad "$name: $cat write has no earlier describe/list/get-iam-policy of $k: $c"
	done

	# the OS Login lock-out warning comes before the metadata change
	local before="" line warned=0
	while IFS= read -r line; do
		if [[ $line == STUBCALL*add-metadata* ]]; then break; fi
		[[ $line == STUBCALL* ]] && continue
		if [[ $line == *[Oo][Ss]\ [Ll]ogin* && $line == *[Ll]ock* ]]; then warned=1; fi
	done <<<"$out"
	((warned)) || bad "$name: no OS Login lock-out warning before the metadata change"
	drop_keyfile
}

check_partial() { # name source: with one item present, only that item is skipped
	local name=$1 src=$2 item cat w want
	for item in "apis:apis" "tag:tag" "fw:fw" "meta:meta"; do
		run_bootstrap "$src" "${item%%:*}" 0 placeholder-vm placeholder-zone placeholder-project
		((rc == 0)) || bad "$name: only ${item%%:*} present should exit 0, got $rc"
		w=$(write_calls)
		for want in fw tag meta sa key bind; do
			[[ ${item%%:*} == "$want" ]] && continue
			local seen=0 c
			for c in "${calls[@]}"; do [[ $(category "$c") == "$want" ]] && seen=1; done
			((seen)) || bad "$name: only ${item%%:*} present, but nothing was done for $want"
		done
		if [[ ${item%%:*} == fw ]]; then
			[[ $w != *"firewall-rules create"* ]] || bad "$name: the firewall rule is present and was created again"
		elif [[ ${item%%:*} == tag ]]; then
			[[ $w != *add-tags* ]] || bad "$name: the tag is present and was added again"
		elif [[ ${item%%:*} == meta ]]; then
			[[ $w != *add-metadata* ]] || bad "$name: the metadata is present and was set again"
		elif [[ ${item%%:*} == apis ]]; then
			[[ $w != *googleapis.com* ]] || bad "$name: the APIs are enabled and were enabled again"
		fi
		drop_keyfile
	done
	local r
	for r in viewer osadmin tunnel; do
		run_bootstrap "$src" "apis,tag,fw,meta,sa,key,$r" 0 placeholder-vm placeholder-zone placeholder-project
		((rc == 0)) || bad "$name: only role $r present should exit 0, got $rc"
		w=$(write_calls)
		case $r in
		viewer) [[ $w != *roles/compute.viewer* ]] || bad "$name: viewer role is bound and was bound again" ;;
		osadmin) [[ $w != *roles/compute.osAdminLogin* ]] || bad "$name: osAdminLogin is bound and was bound again" ;;
		tunnel) [[ $w != *roles/iap.tunnelResourceAccessor* ]] || bad "$name: tunnelResourceAccessor is bound and was bound again" ;;
		esac
		[[ $w != *keys\ create* ]] || bad "$name: the account has a key and a second one was created"
		[[ $w != *service-accounts\ create* ]] || bad "$name: the account exists and was created again"
		drop_keyfile
	done
	# account present, no key yet: only the key is created
	run_bootstrap "$src" "apis,tag,fw,meta,sa,viewer,osadmin,tunnel" 0 placeholder-vm placeholder-zone placeholder-project
	w=$(write_calls)
	[[ $w == *keys\ create* ]] || bad "$name: account without a key should get one"
	(($(count_sub "$w" "keys create") == 1)) || bad "$name: exactly one key should be created"
	[[ $w != *service-accounts\ create* ]] || bad "$name: the account exists and was created again"
	no_key_leak "$name no key yet"
	drop_keyfile
}

check_new_key() { # name source
	local name=$1 src=$2 w c p="" found=0
	run_bootstrap "$src" "$all_present" 0 placeholder-vm placeholder-zone placeholder-project --new-key
	((rc == 0)) || bad "$name: --new-key should exit 0, got $rc"
	w=$(write_calls)
	(($(count_sub "$w" "keys create") == 1)) || bad "$name: --new-key should create exactly one key, saw: ${w//$'\n'/ ; }"
	[[ $(count_sub "$w" $'\n') -le 0 && $w == *keys\ create* ]] || bad "$name: --new-key should make no write call except the key: ${w//$'\n'/ ; }"
	no_key_leak "$name --new-key"
	[[ $sout == *ci-deploy-key-* ]] || bad "$name: the key file path is not printed"
	[[ $sout == *KEYIDEXISTING0001* ]] || bad "$name: the existing key IDs are not listed for deletion"
	for c in "${calls[@]}"; do
		if [[ $c =~ keys\ create\ ([^[:space:]]+) ]]; then
			p=${BASH_REMATCH[1]}
			found=1
		fi
	done
	((found)) && [[ $p == "$tmp"/ci-deploy-key-*.json ]] || bad "$name: key file should be \${TMPDIR:-/tmp}/ci-deploy-key-<pid>.json, got [$p]"
	if ((found)) && [[ -f $p ]]; then
		[[ $(<"$p") == "$STUB_KEY_TEXT" ]] || bad "$name: the key file was not left holding the key"
	fi
	drop_keyfile
}

check_text() { # name text
	local name=$1 text=$2 line t n=0 earlier=0 saw_set=0 saw_umask=0
	local -a L
	mapfile -t L <<<"$text"
	for line in "${L[@]}"; do
		((n++))
		t=${line#"${line%%[![:space:]]*}"}
		[[ $t == '#'* || -z $t ]] && continue
		[[ $t =~ ^set[[:space:]]+-[Eeu]*e[Eeu]*u[Eeu]*o[[:space:]]+pipefail ]] && saw_set=1
		[[ $t =~ ^umask[[:space:]]+077([[:space:]]|$) ]] && saw_umask=1
		[[ $t == echo* || $t == printf* ]] && continue
		if [[ $t == *gcloud* && $t =~ (^|[[:space:]])delete([[:space:]]|$) ]]; then
			bad "$name:$n a gcloud delete call; the bootstrap never deletes"
		fi
		if [[ $t == *gcloud* && ( $t == *describe* || $t == *' list '* || $t == *get-iam-policy* ) ]]; then earlier=1; fi
		if [[ $t == *gcloud* && $t =~ (^|[[:space:]])create([[:space:]]|$) ]] && ((!earlier)); then
			bad "$name:$n a create call with no earlier describe, list or policy read"
		fi
	done
	((saw_set)) || bad "$name: missing set -euo pipefail"
	((saw_umask)) || bad "$name: missing umask 077 (the key file must not be group or world readable)"
}

# --- self-test: the checks against a reference bootstrap and broken variants -------------------------

read -r -d '' good_src <<'EOF'
set -euo pipefail
umask 077
usage() { echo "usage: bootstrap.sh VM ZONE [PROJECT_ID] [--new-key]" >&2; exit 2; }
(($# >= 2 && $# <= 4)) || usage
vm=$1 zone=$2
shift 2
[[ -n $vm && -n $zone ]] || usage
project="" newkey=0
for a in "$@"; do
	case $a in
	--new-key) newkey=1 ;;
	-*) usage ;;
	*) [[ -z $project ]] || usage; project=$a ;;
	esac
done
[[ -n $project ]] || project=$(gcloud config get-value project)
sa_email="ci-deploy@$project.example.test"
net=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(networkInterfaces[0].network)')
for api in iap oslogin compute; do
	if [[ -n $(gcloud services list --enabled --project="$project" --filter="config.name:$api.googleapis.com" --format='value(config.name)') ]]; then
		echo "bootstrap: api-$api present"
	else
		gcloud services enable "$api.googleapis.com" --project="$project"
		echo "bootstrap: api-$api created"
	fi
done
tags=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(tags.items)')
if [[ $tags == *iap-ssh* ]]; then
	echo "bootstrap: tag present"
else
	gcloud compute instances add-tags "$vm" --zone="$zone" --project="$project" --tags=iap-ssh
	echo "bootstrap: tag created"
fi
if [[ -n $(gcloud compute firewall-rules list --project="$project" --filter="name=allow-ssh-from-iap-$net" --format='value(name)') ]]; then
	echo "bootstrap: firewall present"
else
	gcloud compute firewall-rules create "allow-ssh-from-iap-$net" --project="$project" --network="$net" --allow=tcp:22 --source-ranges=35.235.240.0/20 --target-tags=iap-ssh
	echo "bootstrap: firewall created"
fi
while IFS= read -r rule; do
	[[ -n $rule ]] || continue
	echo "bootstrap: WARNING rule $rule opens port 22 to the internet; delete it yourself: gcloud compute firewall-rules delete $rule"
done < <(gcloud compute firewall-rules list --project="$project" --filter="allowed[].ports:22 AND sourceRanges:0.0.0.0/0" --format='value(name)')
echo "bootstrap: WARNING enabling OS Login locks out ssh keys kept in metadata; check you have access first"
o=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(metadata.items.enable-oslogin)')
g=$(gcloud compute instances describe "$vm" --zone="$zone" --project="$project" --format='value(metadata.items.enable-guest-attributes)')
if [[ $o == TRUE && $g == TRUE ]]; then
	echo "bootstrap: metadata present"
else
	gcloud compute instances add-metadata "$vm" --zone="$zone" --project="$project" --metadata=enable-oslogin=TRUE,enable-guest-attributes=TRUE
	echo "bootstrap: metadata created"
fi
if gcloud iam service-accounts describe "$sa_email" --project="$project" >/dev/null 2>&1; then
	echo "bootstrap: account present"
else
	gcloud iam service-accounts create ci-deploy --project="$project"
	echo "bootstrap: account created"
fi
bind() { # role, command group, then the resource arguments (valid gcloud shape: group verb RESOURCE flags)
	local role=$1 group=$2
	shift 2
	local -a words
	read -r -a words <<<"$group"
	if [[ -n $(gcloud "${words[@]}" get-iam-policy "$@" --flatten='bindings[].members' --filter="bindings.role=$role AND bindings.members=serviceAccount:$sa_email" --format='value(bindings.role)') ]]; then
		echo "bootstrap: $role present"
	else
		gcloud "${words[@]}" add-iam-policy-binding "$@" --member="serviceAccount:$sa_email" --role="$role"
		echo "bootstrap: $role created"
	fi
}
bind roles/compute.viewer projects "$project"
bind roles/compute.osAdminLogin "compute instances" "$vm" --zone="$zone" --project="$project"
bind roles/iap.tunnelResourceAccessor "iap web" --resource-type=iap_tunnel --instance="$vm" --zone="$zone" --project="$project"
keys=$(gcloud iam service-accounts keys list --iam-account="$sa_email" --managed-by=user --format='value(name)')
if [[ -z $keys || $newkey == 1 ]]; then
	file=${TMPDIR:-/tmp}/ci-deploy-key-$$.json
	gcloud iam service-accounts keys create "$file" --iam-account="$sa_email"
	echo "bootstrap: key created, written to $file"
else
	echo "bootstrap: key present"
fi
for k in $keys; do echo "bootstrap: existing key $k (delete after Bitwarden is updated)"; done
EOF

st_fail=0
run_all() { # name source text
	msgs=()
	check_usage "$1" "$2"
	check_all_present "$1" "$2"
	check_never_deletes "$1" "$2"
	check_all_missing "$1" "$2"
	check_partial "$1" "$2"
	check_new_key "$1" "$2"
	check_text "$1" "$3"
}
expect_clean() { # name text
	run_all "$1" "text:$2" "$2"
	if ((${#msgs[@]})); then
		echo "FAIL self-test: $1 should pass but got:"
		printf '  %s\n' "${msgs[@]}"
		st_fail=1
	fi
}
expect_flag() { # name text needle check
	msgs=()
	case $4 in
	usage) check_usage "$1" "text:$2" ;;
	present) check_all_present "$1" "text:$2" ;;
	delete) check_never_deletes "$1" "text:$2" ;;
	missing) check_all_missing "$1" "text:$2" ;;
	partial) check_partial "$1" "text:$2" ;;
	newkey) check_new_key "$1" "text:$2" ;;
	text) check_text "$1" "$2" ;;
	esac
	if [[ "${msgs[*]:-}" != *"$3"* ]]; then
		echo "FAIL self-test: $1 should be flagged by the $4 check ($3), got: ${msgs[*]:-nothing}"
		st_fail=1
	fi
}
mut() { # name needle check old new
	local t=${good_src/"$4"/"$5"}
	if [[ $t == "$good_src" ]]; then
		echo "FAIL self-test: $1 mutation did not change the reference (bad test)"
		st_fail=1
		return
	fi
	expect_flag "$1" "$t" "$2" "$3"
}

if [[ -f $script ]]; then
	real_text=$(<"$script")
	run_all "$script" "$PWD/$script" "$real_text"
else
	bad "$script does not exist yet"
fi
real_msgs=("${msgs[@]}")

expect_clean "reference bootstrap" "$good_src"
mut "calls gcloud before checking arguments" "called gcloud before" usage '(($# >= 2 && $# <= 4)) || usage' 'gcloud config get-value project >/dev/null
(($# >= 2 && $# <= 4)) || usage'
mut "exits 1 on bad arguments" "should exit 2" usage 'exit 2; }' 'exit 1; }'
mut "creates the account without checking" "made write calls" present 'if gcloud iam service-accounts describe "$sa_email" --project="$project" >/dev/null 2>&1; then' 'if false; then'
mut "always creates a key" "made write calls" present 'if [[ -z $keys || $newkey == 1 ]]; then' 'if true; then'
mut "never creates a key" "exactly one key" newkey 'if [[ -z $keys || $newkey == 1 ]]; then' 'if false; then'
mut "prints the key" "key text appears" missing 'echo "bootstrap: key created, written to $file"' 'echo "bootstrap: key created, written to $file"; printf "%s\n" "$(<"$file")"'
mut "deletes the open rule" "delete call" delete 'done < <(gcloud compute firewall-rules list --project="$project" --filter="allowed[].ports:22 AND sourceRanges:0.0.0.0/0" --format='"'"'value(name)'"'"')' 'gcloud compute firewall-rules delete "$rule"
done < <(gcloud compute firewall-rules list --project="$project" --filter="allowed[].ports:22 AND sourceRanges:0.0.0.0/0" --format='"'"'value(name)'"'"')'
mut "does not list the open rule" "must be listed" present 'echo "bootstrap: WARNING rule $rule opens port 22 to the internet; delete it yourself: gcloud compute firewall-rules delete $rule"' 'true'
mut "binds the viewer role twice" "bound once" missing 'bind roles/compute.viewer projects "$project"' 'bind roles/compute.viewer projects "$project"
bind roles/compute.viewer projects "$project"'
mut "skips the OS Login warning" "lock-out warning" missing 'echo "bootstrap: WARNING enabling OS Login locks out ssh keys kept in metadata; check you have access first"' 'true'
mut "warns about OS Login after the change" "lock-out warning" missing 'echo "bootstrap: WARNING enabling OS Login locks out ssh keys kept in metadata; check you have access first"' 'true
trap "echo OS Login lock warning" EXIT'
mut "key written world-readable" "umask 077" text 'umask 077' 'umask 022'
mut "no strict mode" "set -euo pipefail" text 'set -euo pipefail' 'set -u'
mut "key in the working directory" "key file should be" newkey 'file=${TMPDIR:-/tmp}/ci-deploy-key-$$.json' 'file=./ci-deploy-key-$$.json'
mut "tags before the APIs are enabled" "after enabling APIs" missing 'for api in iap oslogin compute; do' 'gcloud compute instances add-tags "$vm" --zone="$zone" --project="$project" --tags=iap-ssh
for api in iap oslogin compute; do'
mut "creates the rule on every run" "made write calls" present 'if [[ -n $(gcloud compute firewall-rules list --project="$project" --filter="name=allow-ssh-from-iap-$net" --format='"'"'value(name)'"'"') ]]; then' 'if false; then'
mut "opens the rule to the world" "tcp:22 only" missing '--allow=tcp:22' '--allow=tcp:0-65535'
mut "uses an external command" "should exit 0" present 'umask 077' 'umask 077
ls >/dev/null'

# the stub, on its own: writes are detected, config is not a write, the key file is written
msgs=()
run_bootstrap "text:gcloud config set project x; gcloud compute instances add-tags a --tags=t" "" 0
((${#calls[@]} == 2)) || { echo "FAIL self-test: stub did not log both calls"; st_fail=1; }
[[ -z $(category "${calls[0]}") ]] || { echo "FAIL self-test: config set counted as a write"; st_fail=1; }
[[ $(category "${calls[1]}") == tag ]] || { echo "FAIL self-test: add-tags not seen as a tag write"; st_fail=1; }
run_bootstrap "text:gcloud iam service-accounts keys create \"\$1/k.json\" --iam-account=x" "" 0 "$tmp"
[[ -f $tmp/k.json && $(<"$tmp/k.json") == "$STUB_KEY_TEXT" ]] || { echo "FAIL self-test: stub did not write the key file"; st_fail=1; }
[[ -f $tmp/k.json ]] && : >"$tmp/k.json"
run_bootstrap "text:gcloud iam service-accounts describe x" "" 0
((rc == 1)) || { echo "FAIL self-test: missing account should make describe fail"; st_fail=1; }
run_bootstrap "text:gcloud iam service-accounts describe x" "sa" 0
((rc == 0)) || { echo "FAIL self-test: present account should make describe pass"; st_fail=1; }
run_bootstrap "text:ls" "" 0
((rc == 127)) || { echo "FAIL self-test: an external command should not run with an empty PATH (rc=$rc)"; st_fail=1; }

# text checks on their own
msgs=()
check_text t $'set -euo pipefail\numask 077\ngcloud x create y'
[[ "${msgs[*]:-}" == *"no earlier describe"* ]] || { echo "FAIL self-test: check_text missed a create with no read"; st_fail=1; }
msgs=()
check_text t $'set -euo pipefail\numask 077\ngcloud x describe y\ngcloud x create y\necho "gcloud x delete y"'
((${#msgs[@]} == 0)) || { echo "FAIL self-test: check_text flagged a clean script: ${msgs[*]}"; st_fail=1; }
msgs=()
check_text t $'set -euo pipefail\numask 077\ngcloud x list\ngcloud x delete y'
[[ "${msgs[*]:-}" == *"never deletes"* ]] || { echo "FAIL self-test: check_text missed a delete"; st_fail=1; }

msgs=("${real_msgs[@]}")
if ((${#msgs[@]})); then
	printf '%s\n' "${msgs[@]}"
	fail=1
fi
((st_fail)) && fail=1
((fail)) || echo "ok bootstrap: usage, check-before-create, idempotency, key handling and no-delete passed against the stub"
exit "$fail"
