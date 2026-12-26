#!/usr/bin/bash
# Drives scripts/gcp/bootstrap.sh against a stub gcloud (an exported shell function) and checks its
# logic: usage before any gcloud call, check before create, nothing created when everything is
# present, each item created once and in order when missing, the key written to a file at
# the repo root and never printed, an existing key file never overwritten, nothing deleted. Plan: specs/001-ci-vm-iap S4, AC-018, invariant I13. The stub tests the script's logic,
# not GCP; quickstart V10 runs the real thing twice.
#
# How the stub answers (read it before changing the script's gcloud calls):
#  - It logs every call to fd 9 as "STUBCALL <args>" (the test points fd 9 at the captured output, so
#    a script that redirects stdout or stderr cannot hide a call). The test reads the log from the combined
#    output, so call order and script output stay interleaved.
#  - A call is a write when one of its words is create, enable, add-tags, add-metadata,
#    add-iam-policy-binding, set-iam-policy, update, undelete, patch, stop, start, set-service-account, delete or a remove-* verb.
#  - STUB_PRESENT is a comma list of what already exists: apis, tag, fw, meta, sa, vmrunner, key, oldviewer, oldprojviewer, oldprojrole, hostkeys, crole,
#    osadmin, tunnel. Reads answer from it, using the --format and --filter text of the call to
#    tell which item is asked about (firewall rule, service name, role, tag, metadata key).
#  - Reads print a bare value, as --format=value(...) would. A missing firewall rule or service
#    account makes describe fail with NOT_FOUND; list calls print nothing.
#  - keys create writes STUB_KEY_TEXT to the file path it is given; STUB_KEYS_FAIL=1 writes a partial file and fails.
#  - The script derives its repo root from its own path, so a run of the real script writes
#    gcp-sa-key.json into this repo root (gitignored). Text sources take the root from STUB_TEST_ROOT.
#  - Switches: STUB_VM_SA (default, editor, dedicated), STUB_VM_STATUS (default RUNNING), STUB_ANSWER (the line
#    the prompt reads; unset means end of input), STUB_NO_ACCT, STUB_NO_AUTH, STUB_NO_VM, STUB_SETSA_FAIL.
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
tok="FAKEBODY-$RANDOM-$RANDOM-$RANDOM-ZZ"
STUB_KEY_TOKEN=$tok
kt=service kp=private
STUB_KEY_TEXT='{'$'\n''  "type": "'$kt'_account",'$'\n''  "'${kp}'_key_id": "FAKEID'$RANDOM'",'$'\n''  "'${kp}'_key": "FAKE-BEGIN\n'$tok'\nFAKE-END\n",'$'\n''  "client_email": "fake"'$'\n''}'
STUB_KEY_LINE=${STUB_KEY_TEXT//$'\n'/}
STUB_ACCOUNT="owner${at}example.test"
STUB_SA_EMAIL="ci-deploy${at}placeholder-project.example.test"
tmp=${TMPDIR:-/tmp}
[[ -d $tmp && -w $tmp ]] || tmp=$PWD
STUB_MKTEMP_DIR=$tmp
key_root=$PWD
key_file=$key_root/gcp-sa-key.json
STUB_TEST_ROOT=$key_root
[[ ! -s $key_file ]] || { echo "FAIL $key_file already holds a key; the tests would overwrite it. Move it away first."; exit 1; }
export STUB_KEY_TEXT STUB_KEY_LINE STUB_KEY_TOKEN STUB_ACCOUNT STUB_SA_EMAIL STUB_MKTEMP_DIR STUB_TEST_ROOT
export TMPDIR=$tmp

all_present=apis,tag,fw,meta,sa,key,osadmin,tunnel,crole,hostkeys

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
			add-iam-policy-binding | remove-iam-policy-binding | set-iam-policy | update | undelete | patch | stop | start | set-service-account)
			is_write=1
			;;
		esac
		prev2=$prev
		prev=$w
	done
	[[ ${args[0]:-} == config ]] && is_write=0
	local q="$fmt $filt $a"

	if ((is_write)); then
		if [[ $a == *add-iam-policy-binding* && ${STUB_BIND_FAILS:-0} -gt 0 ]]; then
			STUB_BIND_FAILS=$((STUB_BIND_FAILS - 1))
			echo "ERROR: (gcloud) NOT_FOUND: principal not found yet" >&2
			return 1
		fi
		if [[ $a == *" instances stop "* && ${STUB_STOP_FAIL:-0} == 1 ]]; then
			echo "ERROR: (gcloud) stop failed" >&2
			return 1
		fi
		if [[ $a == *set-service-account* && ${STUB_SETSA_FAIL:-0} == 1 ]]; then
			echo "ERROR: (gcloud) set-service-account failed" >&2
			return 1
		fi
		[[ $a == *"service-accounts create vm-runner"* ]] && echo 1 >"$STUB_MKTEMP_DIR/vmr-created"
		if [[ $a == *" keys create "* ]]; then
			for ((i = 0; i < ${#args[@]}; i++)); do
				if [[ ${args[i]} == create && ${args[i - 1]:-} == keys ]]; then
					file=${args[i + 1]:-}
					break
				fi
			done
			if [[ ${STUB_KEYS_FAIL:-0} == 1 ]]; then
				[[ -n $file ]] && printf '%s' "{\"partial" >"$file"
				echo "ERROR: (gcloud) key creation failed" >&2
				return 1
			fi
			[[ -n $file && $file != --* ]] && printf '%s\n' "$STUB_KEY_TEXT" >"$file"
			echo "Created key [STUBKEYID] of type [json] as [KEYFILE] for [account]" >&2
		fi
		return 0
	fi

	case $a in
	*" config "*) echo placeholder-project ;;
	*" auth "*) [[ -n ${STUB_NO_AUTH:-} ]] || printf '%s\n' "$STUB_ACCOUNT" ;;
	*" projects describe "*) echo placeholder-project ;;
	*get-iam-policy*)
		local r short member="serviceAccount:$STUB_SA_EMAIL" asked=0
		if [[ $q == *"user:"* ]]; then
			[[ -z ${STUB_NO_ACCT:-} ]] && echo roles/compute.osLogin
			return 0
		fi
		if [[ $q == *roles/owner* ]]; then
			if [[ ${STUB_ROLES_FAIL:-0} == 1 ]]; then
				echo "ERROR: (gcloud.projects.get-iam-policy) PERMISSION_DENIED" >&2
				return 1
			fi
			[[ ${STUB_VM_SA:-} == editor ]] && echo roles/editor
			return 0
		fi
		if [[ $fmt == *bindings.role,bindings.condition* ]]; then
			has tunnel && printf 'roles/iap.tunnelResourceAccessor\t%s\n' "${STUB_TUNNEL_EXPR-destination.port == 22}"
			return 0
		fi
		if [[ $q == *ciDeployProjectGet* && $q == *roles/compute.viewer* ]]; then
			has oldprojviewer && echo roles/compute.viewer
			has oldprojrole && echo projects/placeholder-project/roles/ciDeployProjectGet
			return 0
		fi
		if [[ $q == *ciDeployVmRead* ]]; then
			has crole && echo projects/placeholder-project/roles/ciDeployVmRead
			return 0
		fi
		for r in roles/compute.viewer:oldviewer roles/compute.osAdminLogin:osadmin roles/iap.tunnelResourceAccessor:tunnel roles/iam.serviceAccountUser:sauser; do
			short=${r#*:}
			r=${r%:*}
			if [[ $q == *"$r"* ]]; then
				asked=1
				has "$short" && printf '%s\t%s\n' "$r" "$member"
			fi
		done
		if ((!asked)); then
			for r in roles/compute.osAdminLogin:osadmin roles/iap.tunnelResourceAccessor:tunnel; do
				has "${r#*:}" && printf '%s\t%s\n' "${r%:*}" "$member"
			done
		fi
		;;
	*" roles describe "*)
		if [[ ${STUB_ROLE_ERR:-0} == 1 ]]; then
			echo "ERROR: (gcloud.iam.roles.describe) PERMISSION_DENIED: no access" >&2
			return 1
		fi
		if ! has crole; then
			echo "ERROR: (gcloud.iam.roles.describe) NOT_FOUND: role not found" >&2
			return 1
		fi
		case $fmt in
		*deleted*) [[ ${STUB_ROLE_STATE:-} == deleted ]] && echo True ;;
		*) [[ ${STUB_ROLE_STATE:-} == drift ]] && echo "compute.instances.get;compute.instances.getGuestAttributes" || echo compute.instances.getGuestAttributes ;;
		esac
		;;
	*" roles list "*)
		has crole && echo projects/placeholder-project/roles/ciDeployVmRead
		;;
	*get-guest-attributes*)
		if [[ ${STUB_HK_FAIL:-0} == 1 ]]; then
			echo "ERROR: (gcloud.compute.instances.get-guest-attributes) 404 The guest attribute does not exist" >&2
			return 1
		fi
		has hostkeys && printf 'ssh-ed25519\nssh-rsa\n'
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
			case $fmt in
			*sourceRanges*) [[ ${STUB_FW_BAD:-} == ranges ]] && echo 0.0.0.0/0 || echo 35.235.240.0/20 ;;
			*allowed*) [[ ${STUB_FW_BAD:-} == allowed ]] && echo tcp:22,tcp:80 || echo tcp:22 ;;
			*targetTags*) [[ ${STUB_FW_BAD:-} == tags ]] && echo other-tag || echo iap-ssh ;;
			*disabled*) [[ ${STUB_FW_BAD:-} == disabled ]] && echo True || echo False ;;
			*direction*) [[ ${STUB_FW_BAD:-} == direction ]] && echo EGRESS || echo INGRESS ;;
			*network*) [[ ${STUB_FW_BAD:-} == network ]] && echo https://example.test/global/networks/other || echo https://example.test/global/networks/default ;;
			*) echo allow-ssh-from-iap-default ;;
			esac
		else
			echo "ERROR: (gcloud.compute.firewall-rules.describe) NOT_FOUND: resource not found" >&2
			return 1
		fi
		;;
	*firewall-rules*" list "*)
		if [[ $q == *0.0.0.0/0* || $q == *tcp:0-65535* ]]; then
			if [[ ${STUB_OPEN_FAIL:-0} == 1 ]]; then
				echo "ERROR: (gcloud.compute.firewall-rules.list) boom" >&2
				return 1
			fi
			[[ ${STUB_OPEN_RULE:-0} == 1 ]] && printf 'open-ssh-placeholder\t%s\t0.0.0.0/0\n' "${STUB_OPEN_ALLOWED:-tcp:22}"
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
		local at=@
		if [[ $a == *vm-runner@* ]]; then
			if [[ -n ${STUB_VMR_FAILS:-} ]]; then
				printf x >>"$STUB_MKTEMP_DIR/vmr-count"
				local seen=$(<"$STUB_MKTEMP_DIR/vmr-count")
				if ((${#seen} <= STUB_VMR_FAILS)); then
					echo "ERROR: (gcloud.iam.service-accounts.describe) NOT_FOUND: not found" >&2
					return 1
				fi
				echo "vm-runner${at}placeholder-project.iam.gserviceaccount.com"
				return 0
			fi
			if has vmrunner || [[ -s $STUB_MKTEMP_DIR/vmr-created ]]; then
				echo "vm-runner${at}placeholder-project.iam.gserviceaccount.com"
			else
				echo "ERROR: (gcloud.iam.service-accounts.describe) NOT_FOUND: not found" >&2
				return 1
			fi
		elif [[ ${STUB_SA_ERR:-0} == 1 ]]; then
			echo "ERROR: (gcloud.iam.service-accounts.describe) PERMISSION_DENIED: no access" >&2
			return 1
		elif has sa; then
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
		[[ -z ${STUB_NO_VM:-} ]] || return 0
		case "$fmt $filt" in
		*status*) echo "${STUB_VM_STATUS:-RUNNING}" ;;
		*tags*) has tag && echo "${STUB_TAGS:-iap-ssh}" ;;
		*enable-oslogin* | *enable-guest-attributes*) has meta && echo TRUE ;;
		*metadata*) has meta && printf 'startup-script,x\nenable-oslogin,TRUE\nenable-guest-attributes,true\n' ;;
		*serviceAccounts*)
			local at=@
			case ${STUB_VM_SA:-} in
			default) echo "1234-compute${at}developer.gserviceaccount.com" ;;
			dedicated | editor) echo "vm-runner${at}placeholder-project.example.test" ;;
			esac
			;;
		*network*) echo default ;;
		*) echo "$vmname" ;;
		esac
		;;
	*" instances "*list*) echo "$vmname" ;;
	*org-policies* | *constraints/*)
		if [[ ${STUB_ORG:-} == fail ]]; then
			echo "ERROR: PERMISSION_DENIED on the policy" >&2
			return 1
		fi
		[[ ${STUB_ORG:-} == enforced ]] && echo True
		;;
	*) : ;;
	esac
	return 0
}
export -f gcloud
STUB_RM=$(command -v rm)
# tee in bash: the runner image has no tee. Copies stderr to the capture and to $1.
err_tee() { local l; while IFS= read -r l || [[ -n $l ]]; do printf '%s\n' "$l"; printf '%s\n' "$l" >>"$1"; done; }
export STUB_RM
STUB_RM_LOG=$tmp/rm-log
export STUB_RM_LOG
# logs each call; the runner image has no rm, so the check reads the log. Without a real rm the
# files are emptied, which the script treats as absent.
rm() {
	local a
	printf '%s\n' "$*" >>"$STUB_RM_LOG"
	if [[ -n $STUB_RM ]]; then
		"$STUB_RM" "$@"
	else
		for a in "$@"; do [[ $a == -* || ! -f $a ]] || : >"$a"; done
	fi
}
export -f rm

# run_bootstrap SOURCE PRESENT OPEN ARGS...: SOURCE is a path, or "text:<script text>".
# Sets out (everything), sout (script output without stub log lines), rc, calls[] (stub log).
run_bootstrap() {
	local src=$1 present=$2 open=$3
	shift 3
	local stdin=/dev/null
	: >"$tmp/vmr-created"
	: >"$tmp/stderr.txt"
	: >"$tmp/rm-log"
	# the key file starts empty, or holds $prekey when a test sets it
	printf '%s' "${prekey-}" >"$key_file"
	if [[ -n ${STUB_ANSWER+set} ]]; then
		stdin=$tmp/stub-answer
		printf '%s\n' "$STUB_ANSWER" >"$stdin"
	fi
	if [[ $src == text:* ]]; then
		out=$(cd "$tmp" && STUB_PRESENT=$present STUB_OPEN_RULE=$open BOOTSTRAP_TTY=${STUB_TTY:-$stdin} PATH=/nonexistent "$BASH" -c "${src#text:}" bootstrap-under-test "$@" 2> >(err_tee "$tmp/stderr.txt") 9>&1 <"$stdin")
	else
		out=$(cd "${run_cwd:-$tmp}" && STUB_PRESENT=$present STUB_OPEN_RULE=$open BOOTSTRAP_TTY=${STUB_TTY:-$stdin} PATH=/nonexistent "$BASH" "$src" "$@" 2> >(err_tee "$tmp/stderr.txt") 9>&1 <"$stdin")
	fi
	rc=$?
	errtxt=$(<"$tmp/stderr.txt")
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
			add-iam-policy-binding | remove-iam-policy-binding | set-iam-policy | update | undelete | patch | stop | start | set-service-account) return 0 ;;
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
	*" roles create "*) echo crole ;;
	*" roles undelete "* | *" roles update "*) echo crole ;;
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
	[[ $out != *"$STUB_KEY_TOKEN"* && $out != *FAKE-BEGIN* ]] || bad "$1: the key text appears on stdout or stderr"
}
# check_key_written NAME: a run that created a key wrote it as one line, escapes intact, to
# gcp-sa-key.json in the repo root, and printed no part of it.
check_key_written() { # name
	local -a lines
	mapfile -t lines <"$key_file"
	if ((${#lines[@]} == 1)); then
		[[ ${lines[0]} == "$STUB_KEY_LINE" ]] || bad "$1: $key_file should hold the key as one line with the escapes intact"
	else
		bad "$1: $key_file should hold exactly one line, has ${#lines[@]}"
	fi
	no_key_leak "$1"
	[[ $sout == *"key written to $key_file (one line, mode 600)"* ]] || bad "$1: the written key file path is not reported"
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
	local -a cases=("" "p" "p z" "|z" "p|" "p z vm extra" "p z vm --enable-oslogin" "p z vm --bogus" "p z --new-key" "--new-key" "p z vm --new-key extra")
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
	local empty
	for empty in 0 1 2; do
		local -a three=(p z vm)
		three[empty]=""
		run_bootstrap "$src" "$all_present" 0 "${three[@]}"
		((rc == 2 && ${#calls[@]} == 0)) || bad "$name: an empty positional $empty should give usage, exit 2 and no gcloud call, got rc=$rc"
	done
}

check_all_present() { # name source
	local name=$1 src=$2 w n
	run_bootstrap "$src" "$all_present" 1 placeholder-project placeholder-zone placeholder-vm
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
		run_bootstrap "$src" "$present" 1 placeholder-project placeholder-zone placeholder-vm
		for c in "${calls[@]}"; do
			[[ " $c " == *" delete "* || $c == *remove-* ]] && bad "$name: made a delete call [present=$present]: $c"
		done
		drop_keyfile
	done
}

check_all_missing() { # name source
	local name=$1 src=$2 w c cat seen="" last=0 idx p sup
	run_bootstrap "$src" "" 0 placeholder-project placeholder-zone placeholder-vm
	((rc == 0)) || bad "$name: all missing should exit 0, got $rc"
	w=$(write_calls)
	check_key_written "$name all missing"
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
	for cat in fw sa key tag; do
		((${cnt[$cat]:-0} == 1)) || bad "$name: all missing, expected exactly 1 $cat create, saw ${cnt[$cat]:-0}"
	done
	((${cnt[meta]:-0} >= 1 && ${cnt[meta]:-0} <= 2)) || bad "$name: all missing, expected 1 or 2 metadata calls, saw ${cnt[meta]:-0}"
	for p in iap oslogin compute; do
		((  $(count_sub "$joined" "$p.googleapis.com") == 1)) || bad "$name: API $p should be enabled once"
	done
	for p in projects/placeholder-project/roles/ciDeployVmRead roles/compute.osAdminLogin roles/iap.tunnelResourceAccessor; do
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
		crole) k=roles ;;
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
		run_bootstrap "$src" "${item%%:*}" 0 placeholder-project placeholder-zone placeholder-vm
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
	for r in osadmin tunnel crole; do
		run_bootstrap "$src" "apis,tag,fw,meta,sa,key,$r" 0 placeholder-project placeholder-zone placeholder-vm
		((rc == 0)) || bad "$name: only role $r present should exit 0, got $rc"
		w=$(write_calls)
		case $r in
		osadmin) [[ $w != *roles/compute.osAdminLogin* ]] || bad "$name: osAdminLogin is bound and was bound again" ;;
		crole) [[ $w != *"iam roles create"* && $w != *ciDeployVmRead* ]] || bad "$name: the VM read role is present and was created or bound again" ;;
		tunnel) [[ $w != *roles/iap.tunnelResourceAccessor* ]] || bad "$name: tunnelResourceAccessor is bound and was bound again" ;;
		esac
		[[ $w != *keys\ create* ]] || bad "$name: the account has a key and a second one was created"
		[[ $w != *service-accounts\ create* ]] || bad "$name: the account exists and was created again"
		drop_keyfile
	done
	# account present, no key yet: only the key is created
	run_bootstrap "$src" "apis,tag,fw,meta,sa,osadmin,tunnel,crole,hostkeys" 0 placeholder-project placeholder-zone placeholder-vm
	w=$(write_calls)
	[[ $w == *keys\ create* ]] || bad "$name: account without a key should get one"
	(($(count_sub "$w" "keys create") == 1)) || bad "$name: exactly one key should be created"
	[[ $w != *service-accounts\ create* ]] || bad "$name: the account exists and was created again"
	check_key_written "$name no key yet"
	drop_keyfile
}

check_new_key() { # name source
	local name=$1 src=$2 w c p="" found=0
	run_bootstrap "$src" "$all_present" 0 placeholder-project placeholder-zone placeholder-vm --new-key
	((rc == 0)) || bad "$name: --new-key should exit 0, got $rc"
	w=$(write_calls)
	(($(count_sub "$w" "keys create") == 1)) || bad "$name: --new-key should create exactly one key, saw: ${w//$'\n'/ ; }"
	[[ $(count_sub "$w" $'\n') -le 0 && $w == *keys\ create* ]] || bad "$name: --new-key should make no write call except the key: ${w//$'\n'/ ; }"
	check_key_written "$name --new-key"
	[[ $sout == *KEYIDEXISTING0001* ]] || bad "$name: the existing key IDs are not listed for deletion"
	for c in "${calls[@]}"; do
		if [[ $c =~ keys\ create\ ([^[:space:]]+) ]]; then
			p=${BASH_REMATCH[1]}
			found=1
		fi
	done
	((found)) && [[ $p == "$key_file" ]] || bad "$name: key file should be $key_file, got [$p]"
	drop_keyfile
}

check_key_file_exists() { # name source
	local name=$1 src=$2 old="old key content, not to be lost" present
	for present in "$all_present" ""; do
		prekey=$old run_bootstrap "$src" "$present" 0 placeholder-project placeholder-zone placeholder-vm --new-key
		((rc != 0)) || bad "$name: an existing $key_file should stop the run [present=$present]"
		[[ $(write_calls) != *keys\ create* ]] || bad "$name: keys create was called although $key_file exists [present=$present]"
		[[ $(<"$key_file") == "$old" ]] || bad "$name: the existing $key_file was changed [present=$present]"
		[[ $out == *"delete the old file"* && $out == *"rm $key_file"* ]] || bad "$name: the message should tell the owner to delete the old file first"
		no_key_leak "$name existing file"
	done
	prekey=$old run_bootstrap "$src" "$all_present" 0 placeholder-project placeholder-zone placeholder-vm
	((rc == 0)) || bad "$name: an existing $key_file is no reason to stop when no key is created, got $rc"
	[[ $(<"$key_file") == "$old" ]] || bad "$name: a run that creates no key changed $key_file"
}

check_key_create_fails() { # name source
	local name=$1 src=$2
	STUB_KEYS_FAIL=1 run_bootstrap "$src" "$all_present" 0 placeholder-project placeholder-zone placeholder-vm --new-key
	((rc != 0)) || bad "$name: a failed keys create should fail the run"
	[[ $(<"$tmp/rm-log") == *"$key_file"* ]] || bad "$name: the partial key file should be removed"
	[[ ! -s $key_file ]] || bad "$name: the partial key file is still there"
	[[ $out == *"could not create the key"* ]] || bad "$name: a failed keys create should say so"
	no_key_leak "$name failed create"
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

# prompt_state: sets prompted (the Continue? line was printed) and early (a write call came before it).
prompt_state() {
	local line
	prompted=0 early=0
	while IFS= read -r line; do
		if [[ $line == *"Continue? [y/N]"* ]]; then
			prompted=1
		elif [[ $line == "STUBCALL "* ]] && ((!prompted)) && is_write "${line#STUBCALL }"; then
			early=1
		fi
	done <<<"$out"
}

check_vm_sa_swap() { # name source
	local name=$1 src=$2 v ans w c idx p_create p_stop p_set p_start p_bind
	local prompted early
	local -a pa=(placeholder-project placeholder-zone placeholder-vm)
	local new=vm-runner${at}placeholder-project.iam.gserviceaccount.com

	# a broad account and a yes: create vm-runner once, stop, set the account, start, bind it
	for v in default editor; do
		for ans in y Y; do
			STUB_VM_SA=$v STUB_ANSWER=$ans run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
			((rc == 0)) || bad "$name: [$v] answer [$ans] should pass, got $rc"
			w=$(write_calls)
			(($(count_sub "$w" "service-accounts create vm-runner") == 1)) || bad "$name: [$v] vm-runner should be created once"
			(($(count_sub "$w" "instances stop placeholder-vm") == 1)) || bad "$name: [$v] the running VM should be stopped once"
			(($(count_sub "$w" "instances set-service-account placeholder-vm") == 1)) || bad "$name: [$v] the VM account should be set once"
			(($(count_sub "$w" "instances start placeholder-vm") == 1)) || bad "$name: [$v] the VM should be started once"
			[[ $w == *"--service-account=$new"* && $w == *--scopes=logging-write* ]] || bad "$name: [$v] set-service-account needs --service-account=$new and --scopes=logging-write"
			[[ $w == *"service-accounts add-iam-policy-binding $new "*roles/iam.serviceAccountUser* ]] || bad "$name: [$v] serviceAccountUser should be bound on $new"
			[[ $w != *developer.gserviceaccount.com* ]] || bad "$name: [$v] the old default account was bound"
			idx=0 p_create=0 p_stop=0 p_set=0 p_start=0 p_bind=0
			for c in "${calls[@]}"; do
				((idx++))
				[[ $c == *"service-accounts create vm-runner"* ]] && p_create=$idx
				[[ $c == *"instances stop "* ]] && p_stop=$idx
				[[ $c == *"instances set-service-account "* ]] && p_set=$idx
				[[ $c == *"instances start "* ]] && p_start=$idx
				[[ $c == *"service-accounts add-iam-policy-binding $new "* ]] && p_bind=$idx
			done
			((p_create && p_create < p_stop && p_stop < p_set && p_set < p_start && p_start < p_bind)) ||
				bad "$name: [$v] order should be create vm-runner, stop, set account, start, bind (got $p_create $p_stop $p_set $p_start $p_bind)"
			[[ $sout == *"$new"* && $sout == *logging-write* && $sout == *stopped* && $sout == *"Continue? [y/N]"* ]] ||
				bad "$name: [$v] the prompt should name $new, logging-write and the stop"
			prompt_state
			((prompted)) || bad "$name: [$v] no Continue? prompt"
			((!early)) || bad "$name: [$v] something was written before the prompt"
			[[ $sout != *"is stopped"* ]] || bad "$name: [$v] a good run should not say the VM is stopped"
		done
	done
	# vm-runner already exists: not created again, the swap still happens
	STUB_VM_SA=default STUB_ANSWER=y run_bootstrap "$src" "$all_present,vmrunner" 0 "${pa[@]}"
	w=$(write_calls)
	[[ $w != *"service-accounts create vm-runner"* ]] || bad "$name: vm-runner exists and was created again"
	[[ $w == *"instances set-service-account"* ]] || bad "$name: vm-runner exists, the VM should still be switched"
	# a stopped VM is switched and left stopped
	STUB_VM_SA=default STUB_ANSWER=y STUB_VM_STATUS=TERMINATED run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc == 0)) || bad "$name: a stopped VM should pass, got $rc"
	w=$(write_calls)
	[[ $w == *"instances set-service-account"* ]] || bad "$name: a stopped VM should still be switched"
	[[ $w != *"instances stop"* && $w != *"instances start"* ]] || bad "$name: a stopped VM must not be stopped or started"
	# anything but y or Y aborts with no write at all
	for ans in n N "" yes no maybe; do
		STUB_VM_SA=default STUB_ANSWER=$ans run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
		((rc != 0)) || bad "$name: answer [$ans] should abort"
		[[ -z $(write_calls) ]] || bad "$name: answer [$ans] aborted but wrote: $(write_calls)"
		[[ $sout == *"Continue? [y/N]"* && $sout == *--allow-broad-vm-sa* ]] || bad "$name: answer [$ans] should show the prompt and name --allow-broad-vm-sa"
	done
	STUB_VM_SA=default run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: end of input should abort"
	[[ -z $(write_calls) ]] || bad "$name: end of input aborted but wrote: $(write_calls)"
	# no prompt and no stop, set or start when the account is fine or the flag is given
	for v in dedicated none flag; do
		case $v in
		dedicated) STUB_VM_SA=dedicated run_bootstrap "$src" "$all_present" 0 "${pa[@]}" ;;
		none) run_bootstrap "$src" "$all_present" 0 "${pa[@]}" ;;
		flag) STUB_VM_SA=default run_bootstrap "$src" "$all_present" 0 "${pa[@]}" --allow-broad-vm-sa ;;
		esac
		((rc == 0)) || bad "$name: [$v] should pass without a prompt, got $rc"
		w=$(write_calls)
		[[ $w != *"instances stop"* && $w != *"instances start"* && $w != *set-service-account* && $w != *"service-accounts create"* ]] ||
			bad "$name: [$v] the VM account must not change: ${w//$'\n'/ ; }"
		[[ $sout != *"Continue?"* ]] || bad "$name: [$v] should not prompt"
	done
	# a failure while the VM is stopped names the start command; a failure after the restart does not
	STUB_VM_SA=default STUB_ANSWER=y STUB_SETSA_FAIL=1 run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: a failed set-service-account should fail the run"
	[[ $out == *"is stopped"* && $out == *"gcloud compute instances start placeholder-vm --zone=placeholder-zone --project=placeholder-project"* ]] ||
		bad "$name: a failure with the VM stopped should print the exact start command"
	[[ $(write_calls) != *"instances start"* ]] || bad "$name: the VM was started after the account change failed"
	STUB_VM_SA=default STUB_ANSWER=y STUB_SETSA_FAIL=1 STUB_VM_STATUS=TERMINATED run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	[[ $out != *"is stopped"* ]] || bad "$name: the script did not stop the VM, so it must not say it is stopped"
	STUB_VM_SA=default STUB_ANSWER=y STUB_BIND_FAILS=1 run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: a failed later bind should fail the run"
	[[ $out != *"is stopped"* ]] || bad "$name: the VM was restarted, so it must not say it is stopped"
	# the account is never switched before every preflight check passes
	for v in noauth novm org rolesfail; do
		case $v in
		noauth) STUB_NO_AUTH=1 STUB_VM_SA=default STUB_ANSWER=y run_bootstrap "$src" "$all_present" 0 "${pa[@]}" ;;
		novm) STUB_NO_VM=1 STUB_VM_SA=default STUB_ANSWER=y run_bootstrap "$src" "$all_present" 0 "${pa[@]}" ;;
		org) STUB_ORG=enforced STUB_VM_SA=default STUB_ANSWER=y run_bootstrap "$src" "$all_present" 0 "${pa[@]}" ;;
		rolesfail) STUB_ROLES_FAIL=1 STUB_VM_SA=editor STUB_ANSWER=y run_bootstrap "$src" "$all_present" 0 "${pa[@]}" ;;
		esac
		((rc != 0)) || bad "$name: preflight [$v] should fail the run"
		[[ -z $(write_calls) ]] || bad "$name: preflight [$v] failed but wrote: $(write_calls)"
		[[ $sout != *"Continue?"* ]] || bad "$name: preflight [$v] failed but the prompt was shown"
	done
	drop_keyfile
}

check_self_login() { # name source
	local name=$1 src=$2 w c idx p_bind p_meta n
	local -a pa=(placeholder-project placeholder-zone placeholder-vm)
	run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	[[ -z $(write_calls) ]] || bad "$name: the account holds a login role, but it wrote: $(write_calls)"
	[[ $sout == *"self-login present"* ]] || bad "$name: the account holds a login role; expected 'self-login present'"
	STUB_NO_ACCT=1 run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc == 0)) || bad "$name: a missing self-login should be fixed, got $rc"
	w=$(write_calls)
	(($(count_sub "$w" "--member=user:$STUB_ACCOUNT") == 1)) || bad "$name: expected one login binding for user:$STUB_ACCOUNT, saw: ${w//$'\n'/ ; }"
	[[ $w == *"compute instances add-iam-policy-binding placeholder-vm"*"--member=user:$STUB_ACCOUNT"*"--role=roles/compute.osAdminLogin"* ]] ||
		bad "$name: the login role should be roles/compute.osAdminLogin on the VM"
	[[ $sout == *"self-login created"* ]] || bad "$name: expected 'self-login created'"
	STUB_NO_ACCT=1 run_bootstrap "$src" "" 0 "${pa[@]}"
	idx=0 p_bind=0 p_meta=0
	for c in "${calls[@]}"; do
		((idx++))
		[[ $c == *"--member=user:$STUB_ACCOUNT"* ]] && p_bind=$idx
		[[ $c == *add-metadata*enable-oslogin=TRUE* ]] && ((!p_meta)) && p_meta=$idx
	done
	((p_bind && p_meta && p_bind < p_meta)) || bad "$name: the login binding ($p_bind) must come before OS Login is enabled ($p_meta)"
	# OS Login is always turned on, with the warning first
	run_bootstrap "$src" "" 0 "${pa[@]}"
	[[ $(write_calls) == *enable-oslogin=TRUE* ]] || bad "$name: OS Login should be enabled without any flag"
	[[ $sout == *"OS Login locks out"* ]] || bad "$name: the OS Login warning is missing"
	run_bootstrap "$src" "$all_present" 0 "${pa[@]}" --enable-oslogin
	((rc == 2)) || bad "$name: --enable-oslogin is gone and should be a usage error, got $rc"
	drop_keyfile
}

check_next_steps() { # name source
	local name=$1 src=$2 s
	run_bootstrap "$src" "$all_present" 0 placeholder-project placeholder-zone placeholder-vm --new-key
	for s in "key written to $key_file" "Cloud Shell editor" "Download" "rm $key_file" GCP_SA_KEY GCP_PROJECT_ID GCP_ZONE GCP_VM_NAME \
		"run the vm-setup job from main" 0.0.0.0/0; do
		[[ $sout == *"$s"* ]] || bad "$name: the next steps should mention [$s]"
	done
	check_key_written "$name next steps"
	drop_keyfile
}

# --- checks for behaviour only the real script has (hardening: H1, M1 to M5, reviewer findings) -------

check_real_extras() { # name source
	local name=$1 src=$2 w v n open_ok
	local -a pa=(placeholder-project placeholder-zone placeholder-vm)

	# H1: the VM's own service account must not be broad
	for v in default editor; do
		STUB_VM_SA=$v run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
		((rc != 0)) || bad "$name: VM service account [$v] should stop the run"
		[[ -z $(write_calls) ]] || bad "$name: VM service account [$v]: it wrote something before stopping"
		[[ $sout == *--allow-broad-vm-sa* ]] || bad "$name: VM service account [$v]: the message should name --allow-broad-vm-sa"
		STUB_VM_SA=$v run_bootstrap "$src" "$all_present" 0 "${pa[@]}" --allow-broad-vm-sa
		((rc == 0)) || bad "$name: VM service account [$v] with --allow-broad-vm-sa should pass, got $rc"
		[[ $sout == *WARNING* ]] || bad "$name: VM service account [$v] with --allow-broad-vm-sa should warn"
	done
	STUB_VM_SA=dedicated run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc == 0)) || bad "$name: a dedicated VM service account should pass, got $rc"
	w=$(write_calls)
	(($(count_sub "$w" roles/iam.serviceAccountUser) == 1)) || bad "$name: serviceAccountUser on the VM service account should be bound once"
	run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	[[ $sout == *"vm service account absent"* ]] || bad "$name: no VM service account should print 'vm service account absent'"

	check_self_login "$name" "$src"
	check_vm_sa_swap "$name" "$src"
	check_next_steps "$name" "$src"

	# run as "bash scripts/gcp/bootstrap.sh" from the repo root, the key still lands in the root
	run_cwd=$key_root run_bootstrap "scripts/gcp/bootstrap.sh" "$all_present" 0 "${pa[@]}" --new-key
	check_key_written "$name relative path"
	drop_keyfile

	# M3: an existing firewall rule is compared and never changed
	for v in ranges allowed tags disabled direction network; do
		STUB_FW_BAD=$v run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
		((rc != 0)) || bad "$name: a firewall rule with the wrong $v should stop the run"
		[[ -z $(write_calls) ]] || bad "$name: a firewall rule with the wrong $v: it wrote something"
	done

	# a failed owner/editor lookup must not read as "not broad"
	STUB_VM_SA=dedicated STUB_ROLES_FAIL=1 run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: a failed project IAM policy read should stop the run"
	[[ -z $(write_calls) ]] || bad "$name: a failed project IAM policy read: it wrote something"

	# an unconditional tunnel binding is warned about, never removed
	STUB_TUNNEL_EXPR="" run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	[[ $sout == *"unconditional roles/iap.tunnelResourceAccessor"* ]] || bad "$name: an unconditional tunnel binding should be warned about"
	[[ $(write_calls) != *remove* ]] || bad "$name: an unconditional tunnel binding was removed"
	run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	[[ $sout != *"unconditional roles/iap"* ]] || bad "$name: a conditional tunnel binding should not be warned about"

	# M4, M5, S1: tunnel binding with a port condition; the VM read role (getGuestAttributes only) on the instance only
	run_bootstrap "$src" "" 0 "${pa[@]}"
	w=$(write_calls)
	local line proj_role=0
	while IFS= read -r line; do
		[[ $line == "projects add-iam-policy-binding"* ]] || continue
		[[ $line == *roles/compute.viewer* || $line == *ciDeploy* ]] && proj_role=1
	done <<<"$w"
	((!proj_role)) || bad "$name: no compute.viewer or CI custom role may be bound on the project"
	[[ $w == *"projects add-iam-policy-binding placeholder-project"*roles/iap.tunnelResourceAccessor*"destination.port == 22"* ]] || bad "$name: the IAP tunnel binding needs a destination.port == 22 condition"
	[[ $w == *"compute instances add-iam-policy-binding placeholder-vm"*projects/placeholder-project/roles/ciDeployVmRead* ]] || bad "$name: the VM read role should be bound on the instance"
	[[ $w != *roles/compute.viewer* && $w != *ciDeployProjectGet* && $w != *compute.projects.get* ]] || bad "$name: compute.viewer and the project-get role are gone"
	(($(count_sub "$w" "iam roles create") == 1)) || bad "$name: the VM read role should be created once"
	[[ $w == *"--permissions=compute.instances.getGuestAttributes --stage"* ]] || bad "$name: the custom role should hold only compute.instances.getGuestAttributes"

	# S1: an old compute.viewer binding is warned about, never removed; host keys are checked
	run_bootstrap "$src" "$all_present,oldviewer" 0 "${pa[@]}"
	[[ $sout == *"still holds roles/compute.viewer"* ]] || bad "$name: an old compute.viewer binding should be warned about"
	[[ $(write_calls) != *remove* ]] || bad "$name: an old compute.viewer binding was removed"
	run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	[[ $sout != *"still holds roles/compute.viewer"* ]] || bad "$name: no old binding, but a warning was printed"
	[[ $sout == *"hostkeys present"* && $sout != *"host key is published"* ]] || bad "$name: published host keys should print 'hostkeys present' and no warning"
	run_bootstrap "$src" "apis,tag,fw,meta,sa,key,osadmin,tunnel,crole" 0 "${pa[@]}"
	((rc == 0)) || bad "$name: no published host keys should warn, not fail, got $rc"
	[[ $sout == *"reboot the VM once"* ]] || bad "$name: empty host keys should tell the owner to reboot the VM"
	STUB_HK_FAIL=1 run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc == 0)) || bad "$name: a failed host key read should warn, not fail, got $rc"
	[[ $sout == *"reboot the VM once"* ]] || bad "$name: a failed host key read should tell the owner to reboot the VM"

	# role convergence: a deleted role is undeleted, a drifted role is updated, both bind with retry
	local base_present="apis,tag,fw,meta,sa,key,osadmin,tunnel,hostkeys"
	STUB_ROLE_STATE=deleted run_bootstrap "$src" "$base_present,crole" 0 "${pa[@]}"
	((rc == 0)) || bad "$name: a deleted role should be undeleted, got rc=$rc"
	w=$(write_calls)
	(($(count_sub "$w" "iam roles undelete ciDeployVmRead") == 1)) || bad "$name: a deleted role should be undeleted once"
	[[ $w != *"iam roles create"* && $w != *"iam roles update"* ]] || bad "$name: a deleted role was created or updated instead of undeleted"
	[[ $sout == *"undeleted"* ]] || bad "$name: a deleted role should print 'undeleted'"
	STUB_ROLE_STATE=drift run_bootstrap "$src" "$base_present,crole" 0 "${pa[@]}"
	((rc == 0)) || bad "$name: a drifted role should be updated, got rc=$rc"
	w=$(write_calls)
	(($(count_sub "$w" "iam roles update ciDeployVmRead") == 1)) || bad "$name: a drifted role should be updated once"
	[[ $w == *"--permissions=compute.instances.getGuestAttributes"* && $w != *"iam roles create"* && $w != *"roles undelete"* ]] || bad "$name: role drift should converge with update only"
	[[ $sout == *"role-ciDeployVmRead updated"* ]] || bad "$name: role drift should print 'updated'"
	run_bootstrap "$src" "$base_present,crole" 0 "${pa[@]}"
	[[ -z $(write_calls) && $sout == *"role-ciDeployVmRead present"* ]] || bad "$name: a role in the expected state should change nothing"
	STUB_ROLE_ERR=1 run_bootstrap "$src" "$base_present,crole" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: an unreadable role should fail the run"
	[[ $(write_calls) != *"iam roles"* ]] || bad "$name: an unreadable role was created or changed"
	STUB_BIND_FAILS=2 BOOTSTRAP_RETRY_PAUSE=0 run_bootstrap "$src" "$base_present" 0 "${pa[@]}"
	((rc == 0)) || bad "$name: the bind after a new role should be retried, got rc=$rc"
	n=0
	for v in "${calls[@]}"; do [[ $v == *add-iam-policy-binding*ciDeployVmRead* ]] && ((n++)); done
	((n == 3)) || bad "$name: expected 3 attempts to bind the new role, saw $n"
	STUB_BIND_FAILS=5 BOOTSTRAP_RETRY_PAUSE=0 run_bootstrap "$src" "$base_present" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: a role bind that keeps failing should fail the run"

	# leftover project-level bindings from older runs are warned about, never removed
	run_bootstrap "$src" "$all_present,oldprojviewer,oldprojrole" 0 "${pa[@]}"
	[[ $sout == *"still holds roles/compute.viewer on project"* ]] || bad "$name: a project-level compute.viewer binding should be warned about"
	[[ $sout == *"still holds projects/placeholder-project/roles/ciDeployProjectGet on project"* ]] || bad "$name: a project-level ciDeployProjectGet binding should be warned about"
	[[ $(write_calls) != *remove* && $(write_calls) != *delete* ]] || bad "$name: a leftover project binding was removed"
	run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	[[ $sout != *"on project placeholder-project from an older run"* ]] || bad "$name: no leftover project binding, but a warning was printed"

	# reviewer 2, 3 and L6: the open-rule list and its numeric parsing
	STUB_OPEN_FAIL=1 run_bootstrap "$src" "$all_present" 1 "${pa[@]}"
	((rc != 0)) || bad "$name: a failing port 22 rule list should fail the run"
	for v in all tcp tcp:22 tcp:0-65535 tcp:20-30 tcp:22-22 "tcp:80,tcp:22-25" "udp:5,tcp:22"; do
		STUB_OPEN_ALLOWED=$v run_bootstrap "$src" "$all_present" 1 "${pa[@]}"
		[[ $sout == *open-ssh-placeholder* ]] || bad "$name: allowed [$v] covers port 22 and should be listed"
	done
	for v in tcp:2222 tcp:8022 udp:22 tcp:80-443 tcp:23-30 icmp "tcp:80,tcp:2200-2300"; do
		STUB_OPEN_ALLOWED=$v run_bootstrap "$src" "$all_present" 1 "${pa[@]}"
		[[ $sout != *open-ssh-placeholder* ]] || bad "$name: allowed [$v] does not cover port 22 and should not be listed"
	done

	# reviewer 4 and L7: tags match exactly
	STUB_TAGS="iap-ssh-old;other" run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	[[ $(write_calls) == *add-tags* ]] || bad "$name: the tag iap-ssh-old is not iap-ssh; the tag should be added"
	STUB_TAGS="other;iap-ssh" run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	[[ -z $(write_calls) ]] || bad "$name: the tag is in the list; nothing should be added"

	# reviewer 5: only NOT_FOUND creates the account; a new account's first bind is retried
	STUB_SA_ERR=1 run_bootstrap "$src" "apis,tag,fw,meta" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: an unreadable service account should fail the run"
	[[ $(write_calls) != *service-accounts\ create* ]] || bad "$name: the account was created after a non-NOT_FOUND error"
	STUB_BIND_FAILS=2 BOOTSTRAP_RETRY_PAUSE=0 run_bootstrap "$src" "apis,tag,fw,meta" 0 "${pa[@]}"
	((rc == 0)) || bad "$name: two failed first binds on a new account should be retried, got rc=$rc"
	n=0
	for v in "${calls[@]}"; do [[ $v == *add-iam-policy-binding*roles/compute.osAdminLogin* ]] && ((n++)); done
	((n == 3)) || bad "$name: expected 3 attempts at the first bind, saw $n"
	STUB_BIND_FAILS=5 BOOTSTRAP_RETRY_PAUSE=0 run_bootstrap "$src" "apis,tag,fw,meta" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: a first bind that keeps failing should fail the run"
	STUB_BIND_FAILS=1 BOOTSTRAP_RETRY_PAUSE=0 run_bootstrap "$src" "apis,tag,fw,meta,sa" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: a bind on an existing account is not retried"

	# nits: org policy
	STUB_ORG=enforced run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: an enforced key-creation policy should stop the run"
	[[ -z $(write_calls) ]] || bad "$name: an enforced key-creation policy: it wrote something"
	STUB_ORG=fail run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc == 0)) || bad "$name: an unreadable key policy should not stop the run, got $rc"
	[[ $sout == *"key policy not checked"* ]] || bad "$name: an unreadable key policy should print 'key policy not checked'"
	drop_keyfile

	# review fixes
	local start_cmd="gcloud compute instances start placeholder-vm --zone=placeholder-zone --project=placeholder-project"
	# a VM left stopped by an earlier run is reported, after the preflight and at the end
	STUB_VM_SA=default STUB_ANSWER=y STUB_VM_STATUS=TERMINATED run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc == 0)) || bad "$name: a stopped VM with a broad account should pass, got $rc"
	[[ $sout == *"WARNING VM placeholder-vm is TERMINATED; start it with: $start_cmd"* ]] || bad "$name: a stopped VM should be reported with the start command"
	(($(count_sub "$sout" "WARNING VM placeholder-vm is TERMINATED") == 2)) || bad "$name: the stopped-VM warning should show after preflight and at the end"
	# the VM is marked stopped before the stop call, so a failed stop names the start command
	STUB_VM_SA=default STUB_ANSWER=y STUB_STOP_FAIL=1 run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: a failed stop should fail the run"
	[[ $out == *"is stopped or stopping"* && $out == *"$start_cmd"* ]] || bad "$name: a failed stop should print the start command"
	# vm-runner must be visible before the VM is stopped
	: >"$tmp/vmr-count"
	STUB_VMR_FAILS=3 STUB_VM_SA=default STUB_ANSWER=y BOOTSTRAP_RETRY_PAUSE=0 run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc == 0)) || bad "$name: vm-runner that appears on the third describe should pass, got $rc"
	(($(count_sub "$(write_calls)" "instances stop placeholder-vm") == 1)) || bad "$name: vm-runner appeared late, the VM should be stopped once"
	: >"$tmp/vmr-count"
	STUB_VMR_FAILS=99 STUB_VM_SA=default STUB_ANSWER=y BOOTSTRAP_RETRY_PAUSE=0 run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	: >"$tmp/vmr-count"
	((rc != 0)) || bad "$name: a vm-runner that never appears should fail the run"
	[[ $(write_calls) != *"instances stop"* && $out != *"is stopped"* ]] || bad "$name: vm-runner never appeared, but the VM was stopped"
	# the answer comes from the terminal, not stdin; no terminal means no run
	printf 'n\n' >"$tmp/stub-tty"
	STUB_VM_SA=default STUB_ANSWER=y STUB_TTY=$tmp/stub-tty run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: a y on stdin must not confirm when the terminal says n"
	[[ -z $(write_calls) ]] || bad "$name: a y on stdin confirmed the swap: $(write_calls)"
	STUB_VM_SA=default STUB_ANSWER=y STUB_TTY=$tmp/no-such-tty run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: no terminal should fail the run"
	[[ $out == *"no terminal to confirm on; run it interactively or pass --allow-broad-vm-sa"* && -z $(write_calls) ]] || bad "$name: no terminal should say so and write nothing"
	# the prompt warns about the ephemeral IP
	STUB_VM_SA=default STUB_ANSWER=n run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	[[ $sout == *"ephemeral external IP changes when the VM stops and starts"* ]] || bad "$name: the prompt should warn about the ephemeral IP"
	# a firewall rule that does not match dies before anything is stopped or changed
	STUB_VM_SA=default STUB_ANSWER=y STUB_FW_BAD=ranges run_bootstrap "$src" "$all_present" 0 "${pa[@]}"
	((rc != 0)) || bad "$name: a mismatching firewall rule should fail the run"
	[[ -z $(write_calls) ]] || bad "$name: a mismatching firewall rule was found after writes: $(write_calls)"
}
# --- self-test: the checks against a reference bootstrap and broken variants -------------------------

read -r -d '' good_src <<'EOF'
set -euo pipefail
umask 077
usage() { echo "usage: bootstrap.sh PROJECT_ID ZONE VM [--new-key]" >&2; exit 2; }
(($# >= 3)) || usage
project=$1 zone=$2 vm=$3
shift 3
[[ -n $project && -n $zone && -n $vm && $vm != -* ]] || usage
newkey=0
for a in "$@"; do
	case $a in
	--new-key) newkey=1 ;;
	--allow-broad-vm-sa) ;;
	*) usage ;;
	esac
done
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
vm_role=ciDeployVmRead
if [[ -n $(gcloud iam roles list --project="$project" --filter="name:$vm_role" --format='value(name)') ]]; then
	echo "bootstrap: role present"
else
	gcloud iam roles create "$vm_role" --project="$project" --permissions=compute.instances.get,compute.instances.getGuestAttributes
	echo "bootstrap: role created"
fi
bind "projects/$project/roles/$vm_role" "compute instances" "$vm" --zone="$zone" --project="$project"
bind roles/compute.osAdminLogin "compute instances" "$vm" --zone="$zone" --project="$project"
bind roles/iap.tunnelResourceAccessor "iap web" --resource-type=iap_tunnel --instance="$vm" --zone="$zone" --project="$project"
keys=$(gcloud iam service-accounts keys list --iam-account="$sa_email" --managed-by=user --format='value(name)')
if [[ -z $keys || $newkey == 1 ]]; then
	key_file=$STUB_TEST_ROOT/gcp-sa-key.json
	[[ ! -s $key_file ]] || { echo "bootstrap: $key_file already exists; delete the old file first (rm $key_file)" >&2; exit 1; }
	gcloud iam service-accounts keys create "$key_file" --iam-account="$sa_email" || { rm -f -- "$key_file"; echo "bootstrap: could not create the key" >&2; exit 1; }
	key=$(<"$key_file")
	printf '%s\n' "${key//[$'\r\n']/}" >"$key_file"
	echo "bootstrap: key written to $key_file (one line, mode 600)"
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
	check_key_file_exists "$1" "$2"
	check_key_create_fails "$1" "$2"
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
	exists) check_key_file_exists "$1" "text:$2" ;;
	keyfail) check_key_create_fails "$1" "text:$2" ;;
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
[[ -f $script ]] && check_real_extras "$script" "$PWD/$script"
real_msgs=("${msgs[@]}")

expect_clean "reference bootstrap" "$good_src"
mut "calls gcloud before checking arguments" "called gcloud before" usage '(($# >= 3)) || usage' 'gcloud config get-value project >/dev/null
(($# >= 3)) || usage'
mut "exits 1 on bad arguments" "should exit 2" usage 'exit 2; }' 'exit 1; }'
mut "creates the account without checking" "made write calls" present 'if gcloud iam service-accounts describe "$sa_email" --project="$project" >/dev/null 2>&1; then' 'if false; then'
mut "always creates a key" "made write calls" present 'if [[ -z $keys || $newkey == 1 ]]; then' 'if true; then'
mut "never creates a key" "exactly one key" newkey 'if [[ -z $keys || $newkey == 1 ]]; then' 'if false; then'
mut "prints the key to stdout" "appears on stdout or stderr" newkey '	echo "bootstrap: key written' '	echo "$key"
	echo "bootstrap: key written'
mut "prints the key to stderr" "appears on stdout or stderr" newkey '	echo "bootstrap: key written' '	echo "$key" >&2
	echo "bootstrap: key written'
mut "writes the key on several lines" "exactly one line" newkey '	printf '"'"'%s\n'"'"' "${key//[$'"'"'\r\n'"'"']/}" >"$key_file"
' ''
mut "overwrites an existing key file" "keys create was called" exists '	[[ ! -s $key_file ]] ||' '	true ||'
mut "writes the key outside the root" "key file should be" newkey 'key_file=$STUB_TEST_ROOT/gcp-sa-key.json' 'key_file=$TMPDIR/gcp-sa-key.json'
mut "leaves a partial key file" "partial key file" keyfail '{ rm -f -- "$key_file"; echo' '{ echo'
mut "deletes the open rule" "delete call" delete 'done < <(gcloud compute firewall-rules list --project="$project" --filter="allowed[].ports:22 AND sourceRanges:0.0.0.0/0" --format='"'"'value(name)'"'"')' 'gcloud compute firewall-rules delete "$rule"
done < <(gcloud compute firewall-rules list --project="$project" --filter="allowed[].ports:22 AND sourceRanges:0.0.0.0/0" --format='"'"'value(name)'"'"')'
mut "does not list the open rule" "must be listed" present 'echo "bootstrap: WARNING rule $rule opens port 22 to the internet; delete it yourself: gcloud compute firewall-rules delete $rule"' 'true'
mut "binds the VM read role twice" "bound once" missing 'bind "projects/$project/roles/$vm_role" "compute instances" "$vm" --zone="$zone" --project="$project"' 'bind "projects/$project/roles/$vm_role" "compute instances" "$vm" --zone="$zone" --project="$project"
bind "projects/$project/roles/$vm_role" "compute instances" "$vm" --zone="$zone" --project="$project"'
mut "skips the OS Login warning" "lock-out warning" missing 'echo "bootstrap: WARNING enabling OS Login locks out ssh keys kept in metadata; check you have access first"' 'true'
mut "warns about OS Login after the change" "lock-out warning" missing 'echo "bootstrap: WARNING enabling OS Login locks out ssh keys kept in metadata; check you have access first"' 'true
trap "echo OS Login lock warning" EXIT'
mut "key written world-readable" "umask 077" text 'umask 077' 'umask 022'
mut "no strict mode" "set -euo pipefail" text 'set -euo pipefail' 'set -u'
mut "key in the working directory" "key file should be" newkey 'key_file=$STUB_TEST_ROOT/gcp-sa-key.json' 'key_file=./gcp-sa-key.json'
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
[[ -z $STUB_RM || -s $key_file ]] || "$STUB_RM" -f -- "$key_file"
((fail)) || echo "ok bootstrap: usage, check-before-create, idempotency, key handling and no-delete passed against the stub"
exit "$fail"
