#!/usr/bin/bash
# Checks scripts/gcp-vm/tailscale.sh and scripts/gcp-vm/feiyi.sh (specs/009-gcp-vm-init, plan "tests/gcp-vm-init.sh").
# ACs 012 to 029, FR-011, plan decisions L2 and L5; invariants I9 to I11. Written first (T006): it fails until
# T003 and T004 land. Both scripts run from copies whose lock, log, env file, key file and /proc paths point at
# scratch files, in a child bash with exported stubs for docker, iptables, ip6tables, ss, systemctl, curl,
# tailscale, flock, timeout, sleep, date, free, swapon, sha256sum, tar, mount and friends. Each stub logs its
# argv to $STUB_LOG (docker also its stdin). Real kernel, Docker and Tailscale behaviour is live only (quickstart).
# Seams the plan leaves open, assumed here (see the report):
#  - paths: /run/gcp-vm-, /var/log/gcp-vm-, /proc/ and /oom_score_adj are rewritten in the copy; a /proc/<pid>/oom_score_adj
#    write lands in the flat file $dir/$id.proc-<pid>.oom_score_adj;
#  - time: the pull and wait loops measure time with `date +%s` or $SECONDS; the stubbed `sleep` advances both;
#  - docker answers are matched by the --format text of inspect (the reference's templates) and by argv;
#  - a tool outside the stub list is reported by command_not_found_handle as NOTFOUND in the stub log: use a builtin
#    or add a stub here (dilu-runner has no grep, sed, awk, cat or mkdir).
# ponytail: text and stub checks. They prove the scripts say and call the right things, not that COS accepts them.
set -uo pipefail
cd "${0%/*}/.." || exit 1

ts=scripts/gcp-vm/tailscale.sh
fy=scripts/gcp-vm/feiyi.sh
max_bytes=98304
# A noexec dir makes [[ -x ]] false for the stand-in tailscaled of AC-030, so take the first dir that can exec.
dir=
for d in "${TMPDIR:-/tmp}" "$PWD" "${HOME:-/}" /var/tmp /dev/shm; do
	[[ -d $d && -w $d ]] || continue
	[[ -n $dir ]] || dir=$d
	: >"$d/.xprobe.$$" && chmod +x "$d/.xprobe.$$" 2>/dev/null
	if [[ -x $d/.xprobe.$$ ]]; then
		dir=$d
		rm -f "$d/.xprobe.$$"
		break
	fi
	rm -f "$d/.xprobe.$$"
done
[[ -n $dir ]] || dir=$PWD
id=gi.$$
stublog=$dir/$id.stub
errf=$dir/$id.err
copy=$dir/$id.sh
envf=$dir/$id.stubs
trap 'command -v rm >/dev/null && rm -f "$dir/$id".*' EXIT

fail=0
cur=""
t() { cur="$1 $2"; }
bad() {
	echo "FAIL $cur: $*"
	fail=1
}

# fake values; none is real. Each is unique so a leak is traceable.
s_pw=fakepaseopassword0123456789xyz
s_codex=fakecodexkey0001
s_gh=fakeghtoken0002
s_ant=fakeanthropic0003
s_turso=faketurso0004
s_ts=tskey-client-FAKE0005-FAKESECRET
s_tags=tag:gcpvm,tag:ci
s_ghuser=fakeuser0006
s_model=fake-model-0007
s_url=http://codex.example.test:20129/v1
secrets_all=("$s_pw" "$s_codex" "$s_gh" "$s_ant" "$s_turso" "$s_ts" "$s_ghuser")

# --- stubs: one file sourced by the child through BASH_ENV ----------------------------------------
IFS= read -r -d '' stubs <<'EOF'
rec() {
	local v
	for v in ${!GCPVM_IN_@}; do printf 'GCPVMLEAK %s\n' "$v" >>"$STUB_LOG"; done
	printf '%s\n' "$*" >>"$STUB_LOG"
}
command_not_found_handle() { printf 'NOTFOUND %s\n' "$1" >>"$STUB_LOG"; return 127; }
authed() { [[ -s $STUB_LOG.authed && $(<"$STUB_LOG.authed") == 1 ]] || [[ -n ${STUB_AUTHED:-} ]]; }
st() { [[ -f $STUB_LOG.$1 ]] && REPLY=$(<"$STUB_LOG.$1") || REPLY=; }
now() { local n=1000; [[ -s $STUB_LOG.clock ]] && n=$(<"$STUB_LOG.clock"); printf "%s" "$n"; }
date() { rec "date $*"; now; echo; }
sleep() {
	rec "sleep $*"
	local n k=${1%%.*}
	n=$(now)
	printf '%s' "$((n + ${k:-0}))" >"$STUB_LOG.clock"
	SECONDS=$((SECONDS + ${k:-0}))
	n=0
	[[ -f $STUB_LOG.n ]] && n=$(<"$STUB_LOG.n")
	n=$((n + 1))
	printf '%s' "$n" >"$STUB_LOG.n"
	((n > 900)) && kill -9 $$
	return 0
}
flock() { rec "flock $*"; return "${STUB_FLOCK_RC:-0}"; }
timeout() { rec "timeout $*"; [[ $1 == -k ]] && shift 2; shift; "$@"; }
cat() { local l; if (($#)); then while IFS= read -r l || [[ -n $l ]]; do printf '%s\n' "$l"; done <"$1"; else while IFS= read -r l || [[ -n $l ]]; do printf '%s\n' "$l"; done; fi; }
tee() { local a=; [[ $1 == -a ]] && { a=1; shift; }; local l; while IFS= read -r l || [[ -n $l ]]; do printf '%s\n' "$l"; [[ -n $a ]] && printf '%s\n' "$l" >>"$1" || printf '%s\n' "$l" >"$1"; done; }
cmp() { rec "cmp $*"; [[ $2 == "$3" || (-f $2 && -f $3 && $(<"$2") == $(<"$3")) ]]; }
id() { echo 0; }
nproc() { echo 2; }
free() { rec "free $*"; printf 'Mem: 1024 400 300 1 300 500\nSwap: %s 0 0\n' "${STUB_SWAP_MB:-2048}"; }
swapon() { rec "swapon $*"; [[ " $* " == *--show* && -n ${STUB_SWAP_ON-1} ]] && echo "/swapfile file 2G 0B -2"; return 0; }
modprobe() { rec "modprobe $*"; return "${STUB_NO_ZRAM:+1}"; }
mountpoint() { rec "mountpoint $*"; return 1; }
mount() { rec "mount $*"; return 0; }
mkdir() { rec "mkdir $*"; }
chmod() { rec "chmod $*"; }
mv() { rec "mv $*"; }
ln() { rec "ln $*"; }
stat() { rec "stat $*"; echo tmpfs; }
umount() { rec "umount $*"; return 0; }
sysctl() { rec "sysctl $*"; return 0; }
ip() { rec "ip $*"; [[ " $* " == *" -6 "* && -n ${STUB_V6:-} ]] && echo "inet6 2001:db8::1/64 scope global"; return 0; }
journalctl() { rec "journalctl $*"; return 0; }
sha256sum() {
	rec "sha256sum $*"
	if [[ -n ${STUB_SHA_BAD:-} ]]; then echo "0000000000000000000000000000000000000000000000000000000000000000  ${1:--}"; else echo "${STUB_SHA:-1111111111111111111111111111111111111111111111111111111111111111}  ${1:--}"; fi
}
tar() { rec "tar $*"; return "${STUB_TAR_RC:-0}"; }
curl() {
	local a in=
	rec "curl $*"
	for a in "$@"; do
		[[ $a == - ]] || continue
		IFS= read -r -d '' in || :
		rec "curl-stdin ${in//$'\n'/ // }"
	done
	[[ -n ${STUB_CURL_FAIL:-} ]] && return 22
	case " $* $in " in
	*codex.example.test*) [[ -n ${STUB_PEER_FAIL:-} ]] && { printf 000; return 7; }; printf 200 ;;
	*pkgs.tailscale.com*mode=json*) printf '{"Version":"1.2.3","Tarballs":{"amd64":"tailscale_1.2.3_amd64.tgz"}}\n' ;;
	*.sha256*) echo "${STUB_SHA:-1111111111111111111111111111111111111111111111111111111111111111}" ;;
	*" -w "*) printf 200 ;;
	esac
	return 0
}
ss() { rec "ss $*"; [[ -n ${STUB_PORT_BUSY:-} ]] && echo "LISTEN 0 4096 0.0.0.0:6768 0.0.0.0:*"; return 0; }
systemctl() {
	rec "systemctl $*"
	case "$*" in
	*"show"*MainPID*) echo "${STUB_PID:-4242}" ;;
	*"show"*NRestarts*) echo 0 ;;
	*"show"*) echo ;;
	*is-active*) [[ -z ${STUB_TSD_DOWN:-} ]] ;;
	esac
	return 0
}
tailscale() {
	rec "tailscale $*"
	case "$*" in
	*"version"*) echo "${STUB_TS_VERSION:-0.0.1}" ;;
	*"up --help"* | *"up -h"*) [[ -n ${STUB_NO_FILE_FORM:-} ]] && echo "usage: tailscale up --auth-key=KEY" || echo "usage: tailscale up --auth-key=KEY|file:PATH" ;;
	*"up "*)
		local a
		for a in "$@"; do
			[[ $a == --auth-key=file:* ]] && printf 'KEYFILE %s\n' "$(<"${a#--auth-key=file:}")" >>"$STUB_LOG.keyfile"
		done
		[[ -z ${STUB_UP_FAIL:-} ]] || { echo "$STUB_UP_FAIL"; return 1; }
		printf 1 >"$STUB_LOG.authed"
		;;
	*"ip -4"* | *"ip"*) authed && echo 100.64.0.9 || return 1 ;;
	*"status --json"* | *"status"*)
		if authed; then echo '{"BackendState":"Running","Self":{"Online":true}}'; else echo "{\"BackendState\":\"${STUB_STATE:-NeedsLogin}\"}"; fi
		;;
	esac
	return 0
}
# fwx FAMILY ARGS: a small iptables for one address family (4 or 6). State lives in $STUB_LOG.fw<6>
# (INPUT rules), .chain<6> (GCPVM_FEIYI) and .chainnew<6> (GCPVM_FEIYI_NEW), one rule per line.
fwx() {
	local fam=$1 sfx= fail=${STUB_FW_FAIL:-} l out= k=0 pos rest c c2 n text found=0
	shift
	[[ $fam == 6 ]] && { sfx=6; fail=${STUB_FW6_FAIL:-}; }
	local f=$STUB_LOG.fw$sfx
	local -a a=("$@")
	[[ ${a[0]:-} == -w ]] && a=("${a[@]:1}")
	local op=${a[0]:-} ch=${a[1]:-} body="${a[*]:2}"
	: >>"$f"
	case $ch in
	GCPVM_FEIYI) c=$STUB_LOG.chain$sfx ;;
	GCPVM_FEIYI_NEW) c=$STUB_LOG.chainnew$sfx ;;
	*) c= ;;
	esac
	[[ -z $c ]] || : >>"$c"
	case $op in
	-N) [[ -z $fail ]] || return 1; [[ ! -s $c ]] || return 1; printf '%s\n' "-N $ch" >"$c" ;;
	-F) [[ -s $c ]] || return 1; printf '%s\n' "-N $ch" >"$c" ;;
	-X)
		[[ -s $c ]] || return 1
		while IFS= read -r l; do [[ $l != *"-j $ch" ]] || return 1; done <"$f"
		: >"$c"
		;;
	-E)
		n=${a[2]}
		c2=$STUB_LOG.chain$sfx
		[[ $n == GCPVM_FEIYI_NEW ]] && c2=$STUB_LOG.chainnew$sfx
		[[ -s $c && ! -s $c2 ]] || return 1
		text=$(<"$c")
		printf '%s\n' "${text//"$ch"/$n}" >"$c2"
		: >"$c"
		while IFS= read -r l; do
			[[ -z $l ]] && continue
			[[ $l != *"-j $ch" ]] || l=${l%"-j $ch"}"-j $n"
			out+=$l$'\n'
		done <"$f"
		printf '%s' "$out" >"$f"
		;;
	-S)
		if [[ $ch == INPUT ]]; then
			echo "-P INPUT ACCEPT"
			while IFS= read -r l; do [[ -z $l ]] || echo "-A INPUT $l"; done <"$f"
		else
			[[ -s $c ]] || return 1
			cat "$c"
		fi
		;;
	-A) [[ -z $fail ]] || return 1; [[ -s $c ]] || return 1; printf '%s\n' "-A $ch $body" >>"$c" ;;
	-C)
		if [[ $ch == INPUT ]]; then
			while IFS= read -r l; do [[ $l != "$body" ]] || return 0; done <"$f"
		elif [[ -s $c ]]; then
			while IFS= read -r l; do [[ $l != "-A $ch $body" ]] || return 0; done <"$c"
		fi
		return 1
		;;
	-D)
		while IFS= read -r l; do
			[[ -z $l ]] && continue
			if [[ $l == "$body" && $found == 0 ]]; then found=1; continue; fi
			out+=$l$'\n'
		done <"$f"
		((found)) || return 1
		printf '%s' "$out" >"$f"
		;;
	-I)
		[[ -z $fail ]] || return 1
		pos=1
		rest=$body
		[[ $rest =~ ^([0-9]+)[[:space:]](.*)$ ]] && { pos=${BASH_REMATCH[1]}; rest=${BASH_REMATCH[2]}; }
		while IFS= read -r l; do
			[[ -z $l ]] && continue
			k=$((k + 1))
			[[ $k != "$pos" ]] || out+=$rest$'\n'
			out+=$l$'\n'
		done <"$f"
		((k >= pos)) || out+=$rest$'\n'
		printf '%s' "$out" >"$f"
		;;
	esac
	return 0
}
iptables() { rec "iptables $*"; fwx 4 "$@"; }
ip6tables() { rec "ip6tables $*"; fwx 6 "$@"; }
docker() {
	rec "docker $*"
	local a fmt= i name=${*: -1} prev= envfile= in
	case "$1" in
	version) [[ -z ${STUB_DOCKER_DOWN:-} ]] && echo 25.0.0 || return 1 ;;
	pull)
		((${STUB_PULL_HANG:-0})) && for ((i = 0; i < 3000000; i++)); do :; done
		[[ -z ${STUB_PULL_FAIL:-} ]] || return 1
		;;
	image)
		case "$2" in
		inspect) echo "${STUB_IMAGE_ID:-sha256:image1}" ;;
		rm) printf 1 >"$STUB_LOG.imgrm" ;;
		esac
		;;
	rm)
		[[ $name == paseo-lite ]] && printf 1 >"$STUB_LOG.legrm"
		[[ $name == feiyi ]] && printf 1 >"$STUB_LOG.nofeiyi"
		;;
	stop)
		[[ $name == paseo-lite ]] && printf 1 >"$STUB_LOG.legstopped"
		;;
	start)
		[[ $name == paseo-lite ]] && { printf 1 >"$STUB_LOG.legstarted"; printf 0 >"$STUB_LOG.legstopped"; }
		;;
	inspect)
		for a in "$@"; do [[ $a == *"{{"* ]] && fmt=$a; done
		if [[ $name == paseo-lite ]]; then
			st legrm
			[[ -n ${STUB_LEGACY:-} && $REPLY != 1 ]] || return 1
			echo abc-legacy
			return 0
		fi
		st fcont
		local have=$REPLY
		st nofeiyi
		[[ ( -n ${STUB_FEIYI:-} || $have == 1 ) && $REPLY != 1 ]] || return 1
		case "$fmt" in
		*Config.Labels*)
			if [[ $fmt =~ index\ \.Config\.Labels\ \"([^\"]+)\" ]] && [[ -f $STUB_LOG.labels ]]; then
				while IFS= read -r a; do [[ $a == "${BASH_REMATCH[1]}="* ]] && echo "${a#*=}"; done <"$STUB_LOG.labels"
			fi
			;;
		*State.Running*) [[ -n ${STUB_RUN_EXITS:-} ]] && echo false || echo true ;;
		*RestartCount*) echo "${STUB_RESTARTS:-0}" ;;
		*State.Status*) [[ -n ${STUB_RUN_EXITS:-} ]] && echo exited || echo running ;;
		*OOMKilled*) echo false ;;
		*.Id*) echo abc-feiyi ;;
		*) echo "status=running restarts=${STUB_RESTARTS:-0}" ;;
		esac
		;;
	run)
		for a in "$@"; do
			[[ $prev == --env-file ]] && envfile=$a
			[[ $prev == --label ]] && printf '%s\n' "$a" >>"$STUB_LOG.labels"
			prev=$a
		done
		if [[ -n $envfile && -e $envfile ]]; then
			cat "$envfile" >"$STUB_LOG.envcopy"
			printf 1 >"$STUB_LOG.envseen"
		fi
		((${STUB_TERM_ON_RUN:-0})) && { kill -TERM $$; return 0; }
		if [[ -n ${STUB_RUN_FAIL:-} ]]; then echo "docker: error response, value ${STUB_RUN_LEAK:-none}" >&2; return 125; fi
		printf 1 >"$STUB_LOG.fcont"
		printf 0 >"$STUB_LOG.nofeiyi"
		echo abcdef123456
		;;
	exec)
		if [[ " $* " == *" -i "* ]]; then
			IFS= read -r -d '' in || :
			rec "stdin ${in//$'\n'/ // }"
		fi
		return "${STUB_EXEC_RC:-0}"
		;;
	esac
	return 0
}
rm() { rec "rm $*"; return 0; }
EOF
printf '%s\n' "$stubs" >"$envf"

# --- running a copy ---------------------------------------------------------------------------------

# make_copy FILE: prints the text with its paths moved to scratch files.
make_copy() {
	local s
	s=$(<"$1")
	s=${s//"/run/gcp-vm-"/$dir/$id.run-gcp-vm-}
	s=${s//"/var/log/gcp-vm-"/$dir/$id.log-gcp-vm-}
	s=${s//"/oom_score_adj"/.oom_score_adj}
	s=${s//"/proc/"/$dir/$id.proc-}
	s=${s//"/var/lib/docker/"/$dir/$id.lib-}
	s=${s//"/etc/systemd/system/"/$dir/$id.unit-}
	s=${s//"/etc/sysctl.d/"/$dir/$id.sysctl-}
	printf '%s' "$s"
}

declare -A IN=()
# run_copy TEXT: header values come from IN (name -> value) as GCPVM_IN_<name>, as the wrapper exports them.
# Sets out (fd 3, stdout), rc, calls[] and logtxt (the script's own log).
run_copy() {
	local text=$1 k f
	for f in "$stublog".n "$stublog".clock "$stublog".envcopy "$stublog".envseen; do : >"$f"; done
	: >"$stublog"
	printf '%s\n' "$text" >"$copy"
	out=$(
		for k in "${!IN[@]}"; do export "GCPVM_IN_$k=${IN[$k]}"; done
		PATH=/nonexistent BASH_ENV=$envf "$BASH" "$copy" 2>"$errf" </dev/null
	)
	rc=$?
	logtxt=""
	for f in "$dir/$id.log-gcp-vm-feiyi.log" "$dir/$id.log-gcp-vm-tailscale.log"; do [[ -f $f ]] && logtxt+=$(<"$f"); done
	mapfile -t calls <"$stublog"
}
joined_calls() { printf '%s\n' "${calls[@]}"; }
idx() { local i; for ((i = 0; i < ${#calls[@]}; i++)); do [[ ${calls[i]} == $1 ]] && { echo "$i"; return; }; done; echo -1; }
call_at() { local i; i=$(idx "$1"); ((i >= 0)) && printf '%s' "${calls[i]}"; return 0; }
count() { local n=0 c; for c in "${calls[@]}"; do [[ $c == $1 ]] && ((n++)); done; echo "$n"; }
has_line() { [[ $out == *"$1"* ]]; }
# no_leak: no sentinel in fd 3, any stub argv, or the stub stdin records; no GCPVM_IN_ name seen by a stub.
no_leak() { # label
	local s c all=$(joined_calls)
	for s in "${secrets_all[@]}"; do
		[[ $out != *"$s"* ]] || bad "$1: a secret reached fd 3 ($s)"
		for c in "${calls[@]}"; do
			[[ $c == stdin* || $c == curl-stdin* ]] && continue
			[[ $c != *"$s"* ]] || bad "$1: a secret is in a stub argv: ${c:0:60}"
		done
	done
	[[ $all != *GCPVMLEAK* ]] || bad "$1: a stub saw a GCPVM_IN_ variable: $(printf '%s' "$all" | while IFS= read -r l; do [[ $l == GCPVMLEAK* ]] && echo "$l"; done)"
}
# only_status: every fd 3 line starts with gcp-vm-<script>:
only_status() { # label script
	local l
	while IFS= read -r l; do
		[[ -z $l || $l == "gcp-vm-$2: "* ]] || bad "$1: fd 3 line is not a status line: ${l:0:60}"
	done <<<"$out"
}
state_reset() {
	local f
	for f in n clock labels legrm legstopped legstarted fcont nofeiyi imgrm envcopy envseen fw chain chainnew fw6 chain6 chainnew6 keyfile authed; do : >"$stublog.$f"; done
	unset STUB_LEGACY STUB_FEIYI STUB_RUN_FAIL STUB_RUN_LEAK STUB_RUN_EXITS STUB_PORT_BUSY STUB_PULL_HANG STUB_PULL_FAIL STUB_TERM_ON_RUN STUB_FW_FAIL STUB_DOCKER_DOWN STUB_RESTARTS STUB_SWAP_ON STUB_AUTHED STUB_NO_FILE_FORM STUB_SHA_BAD STUB_CURL_FAIL STUB_TSD_DOWN STUB_EXEC_RC STUB_FLOCK_RC STUB_TAR_RC STUB_NO_ZRAM STUB_PEER_FAIL STUB_V6 STUB_FW6_FAIL STUB_TS_VERSION
	IN=()
}
# fy_in: the minimal valid feiyi header
fy_in() {
	IN=([CODEX_API_KEY]=$s_codex [GH_TOKEN]=$s_gh [PASEO_PASSWORD]=$s_pw)
}
ts_in() { IN=([TAILSCALE_OAUTH_CLIENT_SECRET]=$s_ts [TAILSCALE_TAGS]=$s_tags); }
export STUB_LOG=$stublog
for f in n fw chain; do : >"$stublog.$f"; done

# --- static rules (AC-012, AC-019, AC-020, AC-026, AC-028; I9, I10) -------------------------------------

re_xtrace='(^|[[:space:];&|(])set[[:space:]]+-[A-Za-z]*x'
parses_clean() { printf '%s' "$1" | "$BASH" -n >/dev/null 2>&1; }

# structure NAME TEXT SCRIPT: only comments, main() and its call at top level; say takes literals only.
structure() {
	local name=$1 text=$2 sc=$3 line first t nmain=0 in=0 last="" re_say_ok
	local -a L
	mapfile -t L <<<"$text"
	for line in "${L[@]}"; do
		t=${line#"${line%%[![:space:]]*}"}
		if [[ $line == 'main() {' ]]; then
			((nmain++))
			in=1
			continue
		fi
		if ((in)); then
			[[ $line == '}' ]] && in=0
			continue
		fi
		[[ -z $t || $t == '#'* ]] && continue
		last=$t
		if [[ $t != 'main "$@"' ]]; then
			echo "FAIL $name: [top-level] statement outside main: ${t:0:40}"
			fail=1
		fi
	done
	((nmain == 1)) || { echo "FAIL $name: [wrapper] need exactly one main() {, found $nmain"; fail=1; }
	[[ $last == 'main "$@"' ]] || { echo "FAIL $name: [wrapper] the last line must be: main \"\$@\""; fail=1; }
	((${#text} < max_bytes)) || { echo "FAIL $name: [size] script is not under $max_bytes bytes"; fail=1; }
	parses_clean "$text" || { echo "FAIL $name: [syntax] bash -n rejects the script"; fail=1; }
	[[ $text =~ $re_xtrace ]] && { echo "FAIL $name: [xtrace] no set -x"; fail=1; }
	for first in BASH_XTRACEFD 'PS4=' 'declare -p' 'export -p' 'trap DEBUG' 'trap - DEBUG' ; do
		[[ $text != *"$first"* ]] || { echo "FAIL $name: [banned] $first"; fail=1; }
	done
	for first in 'umask 077' 'trap '\'''\'' PIPE' "exec 3>&1" "/var/log/gcp-vm-$sc.log" "/run/gcp-vm-$sc.lock" 'flock -n 9' 'exit 75' "gcp-vm-$sc: busy" 'set -euo pipefail' 'errtrace' 'GCPVM_IN_'; do
		[[ $text == *"$first"* ]] || { echo "FAIL $name: [contract] lacks: $first"; fail=1; }
	done
	# order in main (L5, plan VM-side contract): umask and PIPE trap, then header read and unset, then flock
	local pre=${text%%'flock -n 9'*}
	[[ $pre == *'umask 077'* && $pre == *"trap '' PIPE"* && $pre == *'unset '* ]] || { echo "FAIL $name: [order] umask, trap '' PIPE and the GCPVM_IN_ unset must come before flock"; fail=1; }
	# say: literal arguments only, never fails the script, and >&3 only inside say
	local n3=0 rest=$text
	while [[ $rest == *'>&3'* ]]; do ((n3++)); rest=${rest#*'>&3'}; done
	((n3 == 1)) || { echo "FAIL $name: [say] >&3 must appear once, inside say (found $n3)"; fail=1; }
	[[ $text == *'>&3 || true'* ]] || { echo "FAIL $name: [say] say must end >&3 || true"; fail=1; }
	for line in "${L[@]}"; do
		t=${line#"${line%%[![:space:]]*}"}
		[[ $t == say\ * ]] || continue
		t=${t#say }
		# allowed: one quoted literal, optionally with $step, $LINENO or $action
		re_say_ok='^"[^"$`\\]*(\$(step|LINENO|action)[^"$`\\]*)*"$|^([A-Za-z0-9_-]+|\$(step|LINENO|action))( ([A-Za-z0-9_-]+|\$(step|LINENO|action)))*$|^"[^"$`\\]*(\$\{?(step|LINENO|action)\}?[^"$`\\]*)*"$'
		[[ $t =~ $re_say_ok ]] || { echo "FAIL $name: [say] argument is not a literal: ${t:0:50}"; fail=1; }
	done
}

# no_text NAME TEXT WORDS...: the words never appear in the script text
no_text() {
	local name=$1 text=$2 w
	shift 2
	for w in "$@"; do [[ $text != *"$w"* ]] || { echo "FAIL $name: [shape] banned text: $w"; fail=1; }; done
}
# once NAME TEXT STRING: the string appears exactly once
once() {
	local n=0 rest=$2
	while [[ $rest == *"$3"* ]]; do ((n++)); rest=${rest#*"$3"}; done
	((n == 1)) || { echo "FAIL $1: [caps] '$3' must appear once, found $n"; fail=1; }
}
# mutants: the structure checker must refuse each
struct_msgs() { local f=$fail out; fail=0; out=$(structure fixture "$1" "$2"); fail=$f; printf '%s' "$out"; }

fy_text="" ts_text=""
t AC-028 "feiyi.sh exists"
[[ -f $fy ]] || bad "$fy does not exist yet (spec 009 T004)"
t AC-028 "tailscale.sh exists"
[[ -f $ts ]] || bad "$ts does not exist yet (spec 009 T003)"
[[ -f $fy ]] && fy_text=$(<"$fy")
[[ -f $ts ]] && ts_text=$(<"$ts")

if [[ -n $fy_text ]]; then
	t AC-028 "feiyi.sh structure (I9), contract and say rules"
	structure "$fy" "$fy_text" feiyi
	t AC-012 "feiyi.sh caps appear once each, with the budget comment (FR-005, I10)"
	for w in '--memory 640m' '--memory-reservation 512m' '--cpu-shares 1024' '--cpus 1.75' '--oom-score-adj -500' '--pids-limit 320' '--ulimit nproc=640:640'; do once "$fy" "$fy_text" "$w"; done
	[[ $fy_text == *'640 + 160 + 80 = 880 MB of caps on a 1 GB VM'* ]] || bad "feiyi.sh lacks the budget comment"
	[[ $fy_text == *'sudtanj/feiyi:latest'* && $fy_text == *paseo-lite-home* && $fy_text == *paseo-workspace* && $fy_text == *6768* ]] || bad "feiyi.sh lacks the image, the two volumes or the port"
	t AC-019 "feiyi.sh holds no dead knob, swap file, socket mount or argv key (AC-020, AC-026)"
	no_text "$fy" "$fy_text" fallocate /swapfile swappiness docker.sock --authkey TS_EXTRA_ARGS TS_EXIT_NODE TS_ACCEPT_ROUTES TS_DNS64 DNS64_MODE FORCE TS_FORCE_REAUTH INIT_DEBUG PASEO_DOCKER_SOCKET HOST_RESERVE_MB 'MEM_MB' 'CPU_LIMIT' --group-add
	t FR-011 "feiyi.sh passes secrets by --env-file, never -e NAME=value"
	[[ $fy_text == *'--env-file'* ]] || bad "no --env-file"
	[[ $fy_text != *'-e "PASEO_PASSWORD='* && $fy_text != *'-e PASEO_PASSWORD='* && $fy_text != *'-e "CODEX_API_KEY='* ]] || bad "a secret is passed with -e"
	t AC-028 "a stream cut inside main() does not parse"
	cut=${fy_text:0:${#fy_text}/2}
	parses_clean "$cut" && bad "feiyi.sh cut in half still parses"
fi
if [[ -n $ts_text ]]; then
	t AC-028 "tailscale.sh structure (I9), contract and say rules"
	structure "$ts" "$ts_text" tailscale
	t AC-019 "tailscale.sh holds no dead knob or argv key; exit node and routes are always on"
	no_text "$ts" "$ts_text" fallocate /swapfile swappiness docker.sock --authkey TS_EXTRA_ARGS TS_EXIT_NODE TS_ACCEPT_ROUTES TS_DNS64 DNS64_MODE FORCE TS_FORCE_REAUTH INIT_DEBUG TS_BIN_DIR TS_AUTHKEY_FILE
	[[ $ts_text == *--advertise-exit-node* && $ts_text == *--accept-routes* ]] || bad "tailscale.sh lacks --advertise-exit-node or --accept-routes"
	t AC-021 "tailscale.sh verifies the published sha256 before tar"
	pre=${ts_text%%'tar '*}
	[[ $ts_text == *sha256sum* && $pre == *sha256sum* ]] || bad "sha256sum must come before the first tar"
	[[ $ts_text == *'file:'* ]] || bad "the auth key must go through --auth-key=file:"
	[[ $ts_text == *'MemoryHigh=48M'* && $ts_text == *'MemoryMax=80M'* && $ts_text == *'CPUQuota=20%'* && $ts_text == *'OOMScoreAdjust=-900'* ]] || bad "the unit lacks MemoryHigh=48M, MemoryMax=80M, CPUQuota=20% or OOMScoreAdjust=-900"
	t AC-028 "a stream cut inside main() does not parse"
	cut=${ts_text:0:${#ts_text}/2}
	parses_clean "$cut" && bad "tailscale.sh cut in half still parses"
fi

# self-test of the checker: each mutant of a good skeleton is refused
good_sk=$'# c\nmain() {\n\tumask 077\n\ttrap \'\' PIPE\n\tunset GCPVM_IN_X\n\texec 9>/run/gcp-vm-x.lock\n\tflock -n 9 || { echo "gcp-vm-x: busy"; exit 75; }\n\texec 3>&1 >>/var/log/gcp-vm-x.log 2>&1\n\tset -euo pipefail\n\tset -o errtrace\n\tsay() { printf "gcp-vm-x: %s\\n" "$*" >&3 || true; }\n\tsay start\n\tsay "done $step"\n}\nmain "$@"'
t AC-028 "structure checker self-test"
[[ -z $(struct_msgs "$good_sk" x) ]] || bad "the good skeleton fails: $(struct_msgs "$good_sk" x)"
for m in 'main "$@"|echo hi' '\tumask 077|\t:' '\ttrap '\'''\'' PIPE|\t:' 'say start|say "$secret"' 'say start|say $(id)' 'set -euo pipefail|set -eux' '\tflock -n 9|\t:flock'; do
	old=${m%%|*}
	new=${m#*|}
	mut=${good_sk/"$(printf '%b' "$old")"/"$(printf '%b' "$new")"}
	[[ $mut != "$good_sk" ]] || { bad "mutant '$old' did not change the skeleton"; continue; }
	[[ -n $(struct_msgs "$mut" x) ]] || bad "the structure checker accepted the mutant '$old' -> '$new'"
done
mut=$good_sk$'\nsay extra'
[[ -n $(struct_msgs "$mut" x) ]] || bad "a statement after main was accepted"

# --- feiyi.sh behaviour ------------------------------------------------------------------------------

fw_jump='-p tcp --dport 6768 -j GCPVM_FEIYI'
if [[ -f $fy ]]; then
	fyc=$(make_copy "$fy")

	t AC-015 "PASEO_PASSWORD empty, '-', 23 characters: exit non-zero naming the key, no docker or iptables call (L2)"
	for v in '' '-' "${s_pw:0:23}"; do
		state_reset
		fy_in
		IN[PASEO_PASSWORD]=$v
		run_copy "$fyc"
		((rc != 0)) || bad "password '${v:0:5}' (${#v} chars): exit 0"
		[[ $out == *PASEO_PASSWORD* || $logtxt == *PASEO_PASSWORD* ]] || bad "password '${v:0:5}': the failure does not name PASEO_PASSWORD: $out"
		[[ $(idx 'docker*') == -1 && $(idx 'iptables*') == -1 ]] || bad "password '${v:0:5}': a docker or iptables call was made"
		[[ $out != *"$s_pw"* ]] || bad "the password was printed"
	done
	t AC-015 "PASEO_PASSWORD of 24 characters passes the input step"
	state_reset
	fy_in
	IN[PASEO_PASSWORD]=${s_pw:0:24}
	run_copy "$fyc"
	((rc == 0)) || bad "24 characters: exit $rc: $out"
	t AC-015 "CODEX_API_KEY or GH_TOKEN empty or '-': exit non-zero naming it, no docker call"
	for k in CODEX_API_KEY GH_TOKEN; do
		for v in '' '-'; do
			state_reset
			fy_in
			IN[$k]=$v
			run_copy "$fyc"
			((rc != 0)) || bad "$k '$v': exit 0"
			[[ $out == *"$k"* || $logtxt == *"$k"* ]] || bad "$k '$v': the failure does not name the key: $out"
			[[ $(idx 'docker*') == -1 && $(idx 'iptables*') == -1 ]] || bad "$k '$v': a docker or iptables call was made"
		done
	done

	t AC-012 "first run: caps, volumes, env file, firewall before the container, no socket, only status lines"
	state_reset
	fy_in
	IN[GH_USERNAME]=$s_ghuser
	IN[ANTHROPIC_API_KEY]=$s_ant
	IN[CODEX_BASE_URL]=$s_url
	IN[CODEX_MODEL]=$s_model
	IN[PASEO_ZILONG_MCP_URL]=http://zilong.example.test:1/mcp
	IN[FEIYI_BACKUP_TURSO_URL]=libsql://backup.example.test
	IN[FEIYI_BACKUP_TURSO_TOKEN]=$s_turso
	IN[FEIYI_BACKUP_PASSPHRASE]=fakepassphrase0008
	run_copy "$fyc"
	((rc == 0)) || bad "first run exit $rc: $out | $(<"$errf")"
	run_call=$(call_at 'docker run*')
	[[ -n $run_call ]] || bad "no docker run call"
	for p in '--memory 640m' '--memory-reservation 512m' '--cpu-shares 1024' '--cpus 1.75' '--oom-score-adj -500' '--pids-limit 320' '--name feiyi' 'paseo-lite-home' 'paseo-workspace' '--env-file' 'sudtanj/feiyi:latest'; do
		[[ $run_call == *"$p"* ]] || bad "docker run lacks: $p"
	done
	[[ $run_call != *docker.sock* && $run_call != *' -e '*"$s_pw"* ]] || bad "docker.sock or a secret -e in the argv (AC-020)"
	[[ $run_call =~ --memory-swap\ ([0-9]+)m ]] && { ((BASH_REMATCH[1] >= 640 && BASH_REMATCH[1] <= 1152)) || bad "--memory-swap ${BASH_REMATCH[1]}m is outside 640m..1152m"; }
	i_fw=$(idx 'iptables*-N GCPVM_FEIYI*')
	i_pull=$(idx 'docker pull*')
	i_vol=$(idx 'docker volume create*')
	i_run=$(idx 'docker run*')
	((i_fw >= 0 && i_pull >= 0 && i_vol >= 0 && i_fw < i_run && i_pull < i_run && i_vol < i_run)) || bad "order: firewall $i_fw, pull $i_pull, volume $i_vol must all precede docker run $i_run"
	[[ $(count 'docker volume create*') == 2 ]] || bad "want two docker volume create calls"
	envc=$(<"$stublog.envcopy")
	[[ $envc == *"PASEO_PASSWORD=$s_pw"* ]] || bad "the env file lacks the password line"
	[[ $envc == *"PASEO_ZILONG_API_KEY=$s_codex"* ]] || bad "PASEO_ZILONG_API_KEY did not go through the env file"
	[[ $(<"$stublog.envseen") == 1 ]] || bad "the env file did not exist during docker run"
	[[ $(idx 'rm*gcp-vm-feiyi.env.*') != -1 ]] || bad "the env file was never removed (rm call missing)"
	[[ $(idx 'rm*gcp-vm-feiyi.env.*') -gt $i_run ]] || bad "the env file was removed before docker run"
	no_leak "first run"
	only_status "first run" feiyi
	[[ $logtxt != *"$s_pw"* && $logtxt != *"$s_gh"* && $logtxt != *"$s_turso"* ]] || bad "a secret is in the VM log"
	t AC-020 "no Docker socket in any docker argv"
	[[ $(joined_calls) != *docker.sock* ]] || bad "docker.sock appears in a stub call"
	t AC-026 "swap none is reported and no swap file is made"
	state_reset
	fy_in
	STUB_SWAP_ON= run_copy "$fyc"
	((rc == 0)) || bad "swap off: exit $rc"
	[[ $out$logtxt == *'swap none'* ]] || bad "no 'swap none' line"
	[[ $(idx 'fallocate*') == -1 && $(idx 'mkswap*') == -1 && $(idx 'sysctl*swappiness*') == -1 ]] || bad "a swap file or swappiness change was attempted"

	t FR-011 "'-' means unset: GH_USERNAME '-' stays out of the env file, CODEX_MODEL '-' gives no model line"
	state_reset
	fy_in
	IN[GH_USERNAME]=-
	IN[CODEX_BASE_URL]=$s_url
	IN[CODEX_MODEL]=-
	run_copy "$fyc"
	((rc == 0)) || bad "placeholder run exit $rc: $out"
	envc=$(<"$stublog.envcopy")
	[[ $envc != *GH_USERNAME* ]] || bad "GH_USERNAME '-' reached the env file"
	seed=$(call_at 'stdin*')
	if [[ -n $seed ]]; then
		[[ $seed == "stdin $s_url //  // "* ]] || bad "CODEX_MODEL '-' should leave the second seed line empty: ${seed:0:60}"
	else
		bad "no seed script was sent on stdin although CODEX_BASE_URL is set"
	fi
	state_reset
	fy_in
	IN[CODEX_BASE_URL]=$s_url
	IN[CODEX_MODEL]=$s_model
	run_copy "$fyc"
	seed=$(call_at 'stdin*')
	[[ $seed == "stdin $s_url // $s_model // "* ]] || bad "the seed stdin must start with the base URL and the model on two lines: ${seed:0:60}"

	t FR-011 "no GCPVM_IN_ name is visible to the flock stub or any later stub; header names are unset first"
	state_reset
	fy_in
	run_copy "$fyc"
	[[ $(idx 'flock*') != -1 ]] || bad "flock was never called"
	no_leak "flock"
	t FR-011 "a stale env file from a KILLed run is removed at the start"
	state_reset
	fy_in
	printf 'x\n' >"$dir/$id.run-gcp-vm-feiyi.env.99999"
	run_copy "$fyc"
	[[ $(idx 'rm*gcp-vm-feiyi.env.99999*') != -1 ]] || bad "the stale env file was not removed"

	t AC-013 "second run with the same image and secrets: no docker run, container unchanged"
	state_reset
	fy_in
	run_copy "$fyc"
	((rc == 0)) || bad "first run exit $rc"
	run_copy "$fyc"
	((rc == 0)) || bad "second run exit $rc: $out"
	[[ $(idx 'docker run*') == -1 && $(idx 'docker stop*feiyi*') == -1 && $(idx 'docker rm*feiyi*') == -1 ]] || bad "a converged run touched the container"
	[[ $out == *'container unchanged'* ]] || bad "no 'container unchanged' line: $out"
	[[ $out != *'container changed'* ]] || bad "a converged run printed container changed"
	[[ $(idx 'iptables*-I*') == -1 && $(idx 'iptables*-N*') == -1 ]] || bad "a converged run changed the firewall"
	[[ $out == *'firewall unchanged'* ]] || bad "no 'firewall unchanged' line: $out"
	t AC-013 "a changed secret recreates the container"
	IN[ANTHROPIC_API_KEY]=$s_ant
	run_copy "$fyc"
	[[ $(count 'docker run*') == 1 && $out == *'container changed'* ]] || bad "a changed secret should replace the container once (runs $(count 'docker run*')): $out"
	no_leak "changed secret"

	t L2 "firewall: chain made once, jump row 1 when GHR_IN is absent"
	state_reset
	fy_in
	run_copy "$fyc"
	fw=$(<"$stublog.fw")
	chain=$(<"$stublog.chain")
	[[ ${fw%%$'\n'*} == *"$fw_jump"* ]] || bad "no GHR_IN: the feiyi jump must be INPUT row 1, got: ${fw//$'\n'/ | }"
	[[ $chain == *'-i lo -j ACCEPT'* && $chain == *'-i tailscale0 -j ACCEPT'* && $chain == *'-j REJECT'* ]] || bad "the chain lacks lo, tailscale0 or REJECT: ${chain//$'\n'/ | }"
	[[ $(count 'iptables*-N GCPVM_FEIYI*') == 1 ]] || bad "the chain must be created once"
	t L2 "firewall: second run changes nothing"
	run_copy "$fyc"
	[[ $(idx 'iptables*-I *') == -1 && $(idx 'iptables*-N *') == -1 && $(idx 'iptables*-D *') == -1 && $(idx 'iptables*-F *') == -1 ]] || bad "a second run changed the firewall"
	[[ $(<"$stublog.fw") == "$fw" ]] || bad "the INPUT rules moved on a second run"
	t L2 "firewall: GHR_IN is INPUT row 1, the feiyi jump goes to row 2"
	state_reset
	fy_in
	printf '%s\n' '-j GHR_IN' >"$stublog.fw"
	run_copy "$fyc"
	mapfile -t rows <"$stublog.fw"
	[[ ${rows[0]:-} == '-j GHR_IN' && ${rows[1]:-} == *"$fw_jump"* ]] || bad "want GHR_IN row 1 and the feiyi jump row 2, got: ${rows[*]:-none}"
	t L2 "firewall: feiyi first, then the runner puts GHR_IN at row 1; a feiyi re-run moves nothing"
	state_reset
	fy_in
	run_copy "$fyc"
	printf '%s\n%s\n' '-j GHR_IN' "$(<"$stublog.fw")" >"$stublog.fw"
	run_copy "$fyc"
	mapfile -t rows <"$stublog.fw"
	[[ ${rows[0]:-} == '-j GHR_IN' && ${rows[1]:-} == *"$fw_jump"* && ${#rows[@]} == 2 ]] || bad "after runner then feiyi: want GHR_IN row 1, feiyi row 2 and nothing else: ${rows[*]:-none}"
	[[ $out == *'firewall unchanged'* ]] || bad "the re-run did not print 'firewall unchanged': $out"
	[[ $(idx 'iptables*-I *') == -1 && $(idx 'iptables*-D *') == -1 ]] || bad "the re-run moved or inserted a rule"
	t L2 "firewall: stale chain rows out of order are rebuilt; the new jump goes in before the old one is deleted"
	state_reset
	fy_in
	printf '%s\n' '-j GHR_IN' "$fw_jump" >"$stublog.fw"
	printf '%s\n' '-N GCPVM_FEIYI' '-A GCPVM_FEIYI -j REJECT --reject-with icmp-port-unreachable' '-A GCPVM_FEIYI -i lo -j ACCEPT' >"$stublog.chain"
	run_copy "$fyc"
	((rc == 0)) || bad "stale chain: exit $rc: $out"
	mapfile -t rows <"$stublog.fw"
	[[ ${rows[0]:-} == '-j GHR_IN' && ${rows[1]:-} == "$fw_jump" && ${#rows[@]} == 2 ]] || bad "stale chain: want GHR_IN row 1 and one feiyi jump row 2, got: ${rows[*]:-none}"
	want_chain=$'-N GCPVM_FEIYI\n-A GCPVM_FEIYI -i lo -j ACCEPT\n-A GCPVM_FEIYI -i tailscale0 -j ACCEPT\n-A GCPVM_FEIYI -j REJECT --reject-with icmp-port-unreachable'
	[[ $(<"$stublog.chain") == "$want_chain" ]] || bad "stale chain: rows not rebuilt in order: $(<"$stublog.chain")"
	i_ins=$(idx 'iptables*-I INPUT*GCPVM_FEIYI_NEW')
	i_del=$(idx 'iptables*-D INPUT*-j GCPVM_FEIYI')
	i_old=$(idx 'iptables -w -F GCPVM_FEIYI')
	((i_ins >= 0 && i_ins < i_del && i_del < i_old)) || bad "stale chain: want insert new jump ($i_ins), delete old jump ($i_del), then flush the old chain ($i_old)"
	t L2 "firewall: a run died after the old chain was dropped (INPUT jumps only to the _NEW chain): recovered, port never open"
	state_reset
	fy_in
	printf '%s\n' '-j GHR_IN' '-p tcp --dport 6768 -j GCPVM_FEIYI_NEW' >"$stublog.fw"
	printf '%s\n' '-N GCPVM_FEIYI_NEW' '-A GCPVM_FEIYI_NEW -i lo -j ACCEPT' >"$stublog.chainnew"
	run_copy "$fyc"
	((rc == 0)) || bad "partial swap: exit $rc: $out"
	mapfile -t rows <"$stublog.fw"
	[[ ${rows[0]:-} == '-j GHR_IN' && ${rows[1]:-} == "$fw_jump" && ${#rows[@]} == 2 ]] || bad "partial swap: want GHR_IN row 1 and the feiyi jump row 2, got: ${rows[*]:-none}"
	[[ -z $(<"$stublog.chainnew") ]] || bad "partial swap: a _NEW chain is left: $(<"$stublog.chainnew")"
	[[ $(<"$stublog.chain") == *'-i tailscale0 -j ACCEPT'* ]] || bad "partial swap: the feiyi chain was not rebuilt"
	t L2 "firewall: a leftover _NEW chain that INPUT still references is unhooked, then dropped"
	state_reset
	fy_in
	printf '%s\n' '-j GHR_IN' '-p tcp --dport 6768 -j GCPVM_FEIYI_NEW' >"$stublog.fw"
	printf '%s\n' '-N GCPVM_FEIYI_NEW' '-A GCPVM_FEIYI_NEW -i lo -j ACCEPT' >"$stublog.chainnew"
	printf '%s\n' '-N GCPVM_FEIYI' '-A GCPVM_FEIYI -i lo -j ACCEPT' >"$stublog.chain"
	run_copy "$fyc"
	((rc == 0)) || bad "leftover _NEW: exit $rc: $out"
	mapfile -t rows <"$stublog.fw"
	[[ ${rows[0]:-} == '-j GHR_IN' && ${rows[1]:-} == "$fw_jump" && ${#rows[@]} == 2 && -z $(<"$stublog.chainnew") ]] || bad "leftover _NEW: want GHR_IN, one feiyi jump and no _NEW chain, got: ${rows[*]:-none}"
	t L2 "firewall: ip6tables fails on a VM with a global IPv6 address: the step fails before docker run"
	state_reset
	fy_in
	STUB_V6=1 STUB_FW6_FAIL=1 run_copy "$fyc"
	((rc != 0)) || bad "an ip6tables failure with a global IPv6 address exited 0"
	[[ $out == *'failed firewall'* && $(idx 'docker run*') == -1 ]] || bad "want failed firewall and no docker run: $out"
	t L2 "firewall: ip6tables fails on a VM without IPv6: best effort, the run goes on"
	state_reset
	fy_in
	STUB_FW6_FAIL=1 run_copy "$fyc"
	((rc == 0)) || bad "an ip6tables failure without IPv6 failed the run: exit $rc: $out"
	t L2 "firewall: IPv6 chain made on the first run, unchanged on the second"
	state_reset
	fy_in
	STUB_V6=1 run_copy "$fyc"
	STUB_V6=1 run_copy "$fyc"
	[[ $(idx 'ip6tables*-I *') == -1 && $(idx 'ip6tables*-N *') == -1 && $out == *'firewall unchanged'* ]] || bad "the second run changed the IPv6 firewall: $out"
	t L2 "firewall failure exits non-zero before docker run"
	state_reset
	fy_in
	STUB_FW_FAIL=1 run_copy "$fyc"
	((rc != 0)) || bad "a firewall failure exited 0"
	[[ $(idx 'docker run*') == -1 ]] || bad "docker run happened after the firewall failed"

	t AC-016 "legacy present, docker run fails: legacy started, exit 1, legacy kept, env file removed"
	state_reset
	fy_in
	STUB_LEGACY=1 STUB_RUN_FAIL=1 STUB_RUN_LEAK=$s_pw run_copy "$fyc"
	((rc != 0)) || bad "exit 0 after a failed docker run"
	[[ $(<"$stublog.legstarted") == 1 && $(idx 'docker start paseo-lite*') != -1 ]] || bad "the legacy container was not started again"
	[[ $(<"$stublog.legrm") != 1 && $(idx 'docker rm*paseo-lite*') == -1 && $(<"$stublog.imgrm") != 1 ]] || bad "the legacy container or image was removed after a failed start"
	[[ $out == *'failed container line '* ]] || bad "fd 3 lacks 'failed container line <n>' (AC-029): $out"
	[[ $out != *"$s_pw"* && $logtxt != *"$s_pw"* ]] || bad "the docker error leaked the password (it must be redacted)"
	[[ $(idx 'rm*gcp-vm-feiyi.env.*') != -1 ]] || bad "the env file was not removed after the failure"
	no_leak "failed run"
	only_status "failed run" feiyi
	t AC-016 "legacy present, feiyi exits within the 5 s gate: legacy started, exit 1"
	state_reset
	fy_in
	STUB_LEGACY=1 STUB_RUN_EXITS=1 run_copy "$fyc"
	((rc != 0)) || bad "exit 0 although feiyi did not stay up"
	[[ $(<"$stublog.legstarted") == 1 && $(<"$stublog.legrm") != 1 ]] || bad "no rollback: legacy not started or already removed"
	t AC-016 "legacy present, feiyi restarts inside the gate: rollback"
	state_reset
	fy_in
	STUB_LEGACY=1 STUB_RESTARTS=2 run_copy "$fyc"
	((rc != 0)) || bad "exit 0 although feiyi restarted"
	[[ $(<"$stublog.legstarted") == 1 && $(<"$stublog.legrm") != 1 ]] || bad "no rollback after a restart"
	t AC-016 "legacy present, run succeeds: stopped before docker run, removed with its image only after the gate"
	state_reset
	fy_in
	STUB_LEGACY=1 run_copy "$fyc"
	((rc == 0)) || bad "migration exit $rc: $out"
	i_stop=$(idx 'docker stop*paseo-lite*')
	i_run=$(idx 'docker run*')
	i_rm=$(idx 'docker rm*paseo-lite*')
	i_img=$(idx 'docker image rm*')
	((i_stop >= 0 && i_stop < i_run && i_run < i_rm && i_run < i_img)) || bad "order wrong: stop legacy $i_stop, run $i_run, rm legacy $i_rm, image rm $i_img"
	j=-1
	for ((i = i_run; i < i_rm; i++)); do [[ ${calls[i]} == sleep* ]] && j=$i; done
	((j > 0)) || bad "no wait (sleep) between docker run and the legacy removal: the 5 s gate is missing"
	[[ $(<"$stublog.legstarted") != 1 ]] || bad "the legacy container was started during a good migration"
	t AC-016 "TERM mid-migration: legacy started, exit non-zero, legacy kept"
	state_reset
	fy_in
	STUB_LEGACY=1 STUB_TERM_ON_RUN=1 run_copy "$fyc"
	((rc != 0)) || bad "exit 0 after TERM"
	[[ $(<"$stublog.legstarted") == 1 && $(<"$stublog.legrm") != 1 ]] || bad "TERM did not restore the legacy container"
	no_leak "TERM"
	only_status "TERM" feiyi

	t AC-017 "port 6768 busy after the legacy stop: no volume, legacy start attempted, exit 1, legacy kept"
	state_reset
	fy_in
	STUB_LEGACY=1 STUB_PORT_BUSY=1 run_copy "$fyc"
	((rc != 0)) || bad "exit 0 with the port busy"
	[[ $(idx 'docker volume create*') == -1 && $(idx 'docker run*') == -1 ]] || bad "a volume or container was created with the port busy"
	[[ $(idx 'docker start paseo-lite*') != -1 && $(<"$stublog.legrm") != 1 ]] || bad "the legacy start was not attempted or the legacy container was removed"

	t AC-018 "pull never ends: killed at 360 s on the fake clock, container untouched, exit 1, named cause"
	state_reset
	fy_in
	STUB_FEIYI=1 STUB_PULL_HANG=1 run_copy "$fyc"
	((rc != 0)) || bad "exit 0 after a stalled pull"
	[[ $(idx 'docker stop*feiyi*') == -1 && $(idx 'docker rm*feiyi*') == -1 && $(idx 'docker run*') == -1 ]] || bad "the container was touched after a stalled pull"
	[[ $out == *'failed pull'* ]] || bad "fd 3 lacks 'failed pull': $out"
	clk=$(<"$stublog.clock")
	((${clk:-1000} - 1000 >= 360)) || bad "the pull was cut at $((${clk:-1000} - 1000)) s of fake time, want 360"
	t AC-018 "pull fails: container untouched, exit 1"
	state_reset
	fy_in
	STUB_FEIYI=1 STUB_PULL_FAIL=1 run_copy "$fyc"
	((rc != 0)) && [[ $(idx 'docker run*') == -1 && $(idx 'docker stop*feiyi*') == -1 ]] || bad "a failed pull must leave the container alone (rc $rc)"

	t L5 "SIGPIPE: stdout closed after the first line, the run still completes"
	state_reset
	fy_in
	: >"$stublog"
	(
		for k in "${!IN[@]}"; do export "GCPVM_IN_$k=${IN[$k]}"; done
		printf '%s\n' "$fyc" >"$copy"
		PATH=/nonexistent BASH_ENV=$envf "$BASH" "$copy" 2>"$errf" </dev/null
		echo $? >"$stublog.rc"
	) | { IFS= read -r first; }
	mapfile -t calls <"$stublog"
	[[ $(<"$stublog.rc") == 0 ]] || bad "a closed stdout ended the run with exit $(<"$stublog.rc")"
	[[ $(idx 'docker run*') != -1 ]] || bad "the later steps did not run after stdout closed"

	t L5 "the docker preflight and the lock"
	state_reset
	fy_in
	STUB_DOCKER_DOWN=1 run_copy "$fyc"
	((rc != 0)) && [[ $(idx 'docker run*') == -1 && $(idx 'docker stop*') == -1 ]] || bad "docker down must fail with no change (rc $rc)"
	state_reset
	fy_in
	STUB_FLOCK_RC=1 run_copy "$fyc"
	[[ $rc == 75 && $out == *'gcp-vm-feiyi: busy'* && $(idx 'docker*') == -1 ]] || bad "a held lock must exit 75 with 'gcp-vm-feiyi: busy' and no docker call (rc $rc)"
	t AC-029 "the Codex endpoint check never fails the run; zram is best effort"
	state_reset
	fy_in
	IN[CODEX_BASE_URL]=$s_url
	STUB_CURL_FAIL=1 STUB_NO_ZRAM=1 run_copy "$fyc"
	((rc == 0)) || bad "a failing Codex check or missing zram failed the run: exit $rc: $out"
	t L3 "OOM protection is a live /proc write of -900, no systemd drop-in"
	state_reset
	fy_in
	run_copy "$fyc"
	pf=$dir/$id.proc-4242.oom_score_adj
	[[ -f $pf && $(<"$pf") == -900 ]] || bad "no -900 written to the /proc stand-in for MainPID 4242"
fi

# --- tailscale.sh behaviour -----------------------------------------------------------------------------

if [[ -f $ts ]]; then
	tsc=$(make_copy "$ts")
	pre_change=('sysctl*' 'mount*' 'umount*' 'curl*' 'tar*' 'systemctl*restart*' 'systemctl*enable*' 'tailscale up*' 'mkdir*')

	t AC-023 "no key and not logged in (empty or '-'): exit non-zero naming TAILSCALE_OAUTH_CLIENT_SECRET before any sysctl, mount, download or restart"
	for v in '' '-'; do
		state_reset
		IN=([TAILSCALE_OAUTH_CLIENT_SECRET]=$v [TAILSCALE_TAGS]=$s_tags)
		run_copy "$tsc"
		((rc != 0)) || bad "key '$v': exit 0"
		[[ $out == *TAILSCALE_OAUTH_CLIENT_SECRET* || $logtxt == *TAILSCALE_OAUTH_CLIENT_SECRET* ]] || bad "key '$v': the failure does not name TAILSCALE_OAUTH_CLIENT_SECRET: $out"
		for p in "${pre_change[@]}"; do
			[[ $(idx "$p") == -1 ]] || bad "key '$v': a '$p' call ran before the precheck failed: ${calls[$(idx "$p")]}"
		done
	done

	t AC-021 "first run with a key: file: form, key only in the file, exit node and routes on up, status lines only"
	state_reset
	ts_in
	IN[PASEO_PASSWORD]=$s_pw
	IN[CODEX_API_KEY]=$s_codex
	run_copy "$tsc"
	((rc == 0)) || bad "first run exit $rc: $out | $(<"$errf")"
	up_call=$(call_at 'tailscale up *--auth-key*')
	[[ -n $up_call ]] || bad "no tailscale up call with --auth-key"
	[[ $up_call == *--auth-key=file:* ]] || bad "the key must go as --auth-key=file:<path>: $up_call"
	for p in --advertise-exit-node --accept-routes --force-reauth; do
		[[ $up_call == *"$p"* ]] || bad "tailscale up lacks $p"
	done
	[[ $(<"$stublog.keyfile") == "KEYFILE $s_ts?ephemeral=false&preauthorized=true" ]] || bad "the key file did not hold the key with the persistent suffix when up read it"
	key_path=${up_call#*--auth-key=file:}
	key_path=${key_path%% *}
	[[ $key_path =~ \.key\.[0-9]+$ ]] || bad "the key file name must end in .key.<pid>: $key_path"
	i_up=$(idx 'tailscale up *--auth-key*')
	key_rm=0
	for ((i = i_up + 1; i < ${#calls[@]}; i++)); do
		[[ ${calls[i]} == "rm "*"$key_path" ]] && key_rm=1
	done
	((key_rm)) || bad "the key file $key_path was not removed after tailscale up"
	no_leak "tailscale first run"
	only_status "tailscale first run" tailscale
	for w in 100.64.0.9 "$s_tags" gcp-free-tier-vm login.tailscale.com; do
		[[ $out != *"$w"* ]] || bad "fd 3 names $w (AC-027)"
	done
	[[ $logtxt != *"$s_ts"* && $logtxt != *"$s_pw"* ]] || bad "a secret is in the VM log"
	i_sha=$(idx 'sha256sum*')
	i_tar=$(idx 'tar*')
	((i_sha >= 0 && i_tar > i_sha)) || bad "sha256sum ($i_sha) must run before tar ($i_tar)"

	t AC-021 "the tags go to --advertise-tags and the secret is never in argv"
	state_reset
	ts_in
	run_copy "$tsc"
	((rc == 0)) || bad "tags run exit $rc: $out"
	up_call=$(call_at 'tailscale up *--auth-key*')
	[[ $up_call == *" --advertise-tags=$s_tags "* ]] || bad "tailscale up lacks --advertise-tags=$s_tags: $up_call"
	[[ $up_call != *tag:home* ]] || bad "a hard-coded tag is still passed: $up_call"
	[[ $up_call != *"$s_ts"* && $up_call != *ephemeral* ]] || bad "the secret or its attributes are in argv: $up_call"
	no_leak "tags run"

	t AC-021 "a secret that already holds '?' is written to the key file as it is"
	state_reset
	ts_in
	IN[TAILSCALE_OAUTH_CLIENT_SECRET]="$s_ts?ephemeral=true"
	run_copy "$tsc"
	((rc == 0)) || bad "secret with attributes: exit $rc: $out"
	[[ $(<"$stublog.keyfile") == "KEYFILE $s_ts?ephemeral=true" ]] || bad "a secret with attributes was changed: $(<"$stublog.keyfile")"

	t AC-021 "a plain auth key is written to the key file as it is"
	state_reset
	ts_in
	IN[TAILSCALE_OAUTH_CLIENT_SECRET]=tskey-auth-FAKE0006-FAKESECRET
	run_copy "$tsc"
	((rc == 0)) || bad "plain auth key: exit $rc: $out"
	[[ $(<"$stublog.keyfile") == "KEYFILE tskey-auth-FAKE0006-FAKESECRET" ]] || bad "a plain auth key got the OAuth suffix: $(<"$stublog.keyfile")"

	t AC-021 "a secret with missing or invalid tags fails naming TAILSCALE_TAGS before any change"
	for v in '' '-' 'home' 'tag:' 'tag:a,' 'tag:a b' 'tag:a;rm' 'tag:a,home' ',tag:a' 'tag:-a'; do
		state_reset
		ts_in
		IN[TAILSCALE_TAGS]=$v
		run_copy "$tsc"
		((rc != 0)) || bad "tags '$v': exit 0"
		[[ $out == *TAILSCALE_TAGS* ]] || bad "tags '$v': the failure does not name TAILSCALE_TAGS: $out"
		[[ $out != *"$s_ts"* && $out != *"tag:a;rm"* && $out != *"tag:a b"* ]] || bad "tags '$v': a value is in the status line: $out"
		for p in "${pre_change[@]}"; do
			[[ $(idx "$p") == -1 ]] || bad "tags '$v': a '$p' call ran before the precheck failed: ${calls[$(idx "$p")]}"
		done
	done
	state_reset
	ts_in
	unset 'IN[TAILSCALE_TAGS]'
	run_copy "$tsc"
	((rc != 0)) || bad "no TAILSCALE_TAGS at all: exit 0"

	t AC-019 "a logged-in node does not need tags, with or without a secret"
	for v in '' bad-tags; do
		state_reset
		ts_in
		IN[TAILSCALE_TAGS]=$v
		STUB_AUTHED=1 run_copy "$tsc"
		((rc == 0)) || bad "logged in, tags '$v': exit $rc: $out"
		[[ $(idx 'tailscale up *--auth-key*') == -1 ]] || bad "logged in, tags '$v': the node was logged in again"
	done

	t AC-019 "an authenticated node gets tailscale set with the exit node only (routes stay on up), and no up"
	state_reset
	IN=()
	STUB_AUTHED=1 run_copy "$tsc"
	((rc == 0)) || bad "authenticated run exit $rc: $out"
	set_call=$(call_at 'tailscale set *')
	[[ $set_call == *--advertise-exit-node* ]] || bad "tailscale set must carry --advertise-exit-node: ${set_call:-no set call}"
	for ((i = 0; i < ${#calls[@]}; i++)); do
		[[ ${calls[i]} != "tailscale set"*--accept-routes* || ${calls[i]} == *--accept-routes=false* ]] || bad "tailscale set must not turn --accept-routes on (bare, =true or =1): ${calls[i]}"
	done
	[[ $(idx 'tailscale up *--auth-key*') == -1 ]] || bad "an authenticated node was logged in again"

	t AC-030 "update-only: the latest version installed changes nothing and says so; an older one updates; no flag converges in full"
	bd=$dir/$id.lib-tailscale-bin
	changers=('systemctl*restart*' 'systemctl*stop*' 'systemctl*enable*' 'systemctl*daemon-reload*' 'tailscale set*' 'tailscale up*' 'sysctl*' 'mount*' 'mkdir*' 'tar*' 'mv*')
	rm -rf "$bd"
	rm -f "$dir/$id".unit-* "$dir/$id".sysctl-*
	mkdir "$bd"
	: >"$bd/tailscaled"
	chmod +x "$bd/tailscaled"
	state_reset
	IN=([TAILSCALE_UPDATE_ONLY]=1)
	export STUB_TS_VERSION=1.2.3
	STUB_AUTHED=1 run_copy "$tsc"
	((rc == 0)) || bad "update-only, latest installed: exit $rc: $out"
	[[ $out == *'update skipped: already latest'* ]] || bad "update-only, latest installed: no skip line: $out"
	echo "DIAG bd=$bd x=$([[ -x $bd/tailscaled ]] && echo y || echo n) $(ls -ld "$bd" "$bd/tailscaled" 2>&1) id=$(id -u) calls: $(joined_calls | head -12 | tr '\n' ';')"
	for p in "${changers[@]}"; do
		[[ $(idx "$p") == -1 ]] || bad "update-only, latest installed: a '$p' call ran: ${calls[$(idx "$p")]}"
	done
	[[ $(count 'curl*mode=json*') == 1 ]] || bad "update-only, latest installed: the version JSON was fetched $(count 'curl*mode=json*') times"
	compgen -G "$dir/$id.unit-*" >/dev/null && bad "update-only, latest installed: a unit file was written"
	compgen -G "$dir/$id.sysctl-*" >/dev/null && bad "update-only, latest installed: a sysctl file was written"
	no_leak "update-only latest"
	only_status "update-only latest" tailscale

	state_reset
	IN=([TAILSCALE_UPDATE_ONLY]=1)
	export STUB_TS_VERSION=1.2.3 STUB_CURL_FAIL=1
	STUB_AUTHED=1 run_copy "$tsc"
	[[ $rc == 0 && $out == *'update skipped: checked recently'* ]] || bad "update-only, fresh stamp: want exit 0 and the 'checked recently' line, got $rc: $out"
	[[ $(idx 'curl*') == -1 ]] || bad "update-only, fresh stamp: a request was made"

	rm -f "$bd/.last-check"
	state_reset
	IN=([TAILSCALE_UPDATE_ONLY]=1)
	export STUB_TS_VERSION=1.2.3 STUB_CURL_FAIL=1
	STUB_AUTHED=1 run_copy "$tsc"
	[[ $rc == 0 && $out == *'update skipped: cannot determine the latest version'* ]] || bad "update-only, pkgs unreachable: want exit 0 and the skip line, got $rc: $out"
	for p in "${changers[@]}"; do
		[[ $(idx "$p") == -1 ]] || bad "update-only, pkgs unreachable: a '$p' call ran"
	done

	rm -f "$bd/.last-check"
	state_reset
	IN=([TAILSCALE_UPDATE_ONLY]=1)
	STUB_AUTHED=1 run_copy "$tsc"
	((rc == 0)) || bad "update-only, older version: exit $rc: $out"
	[[ $out != *'update skipped'* ]] || bad "update-only, older version: skipped: $out"
	[[ $(idx 'tar*') != -1 && $(idx 'systemctl*stop*') != -1 ]] || bad "update-only, older version: the update did not run"
	[[ $(count 'curl*mode=json*') == 1 ]] || bad "update-only, older version: the version JSON was fetched $(count 'curl*mode=json*') times"
	[[ $(idx 'tailscale set *') != -1 ]] || bad "update-only, older version: the full converge did not follow the update"

	rm -f "$bd/.last-check"
	state_reset
	IN=()
	export STUB_TS_VERSION=1.2.3
	STUB_AUTHED=1 run_copy "$tsc"
	((rc == 0)) || bad "no flag, latest installed: exit $rc: $out"
	[[ $out != *'update skipped'* ]] || bad "no flag: the skip line appeared: $out"
	[[ $(idx 'tailscale set *') != -1 && $(idx 'sysctl*') != -1 ]] || bad "no flag, latest installed: the full converge did not run"

	rm -rf "$bd"
	state_reset
	IN=([TAILSCALE_UPDATE_ONLY]=1)
	STUB_AUTHED=1 run_copy "$tsc"
	((rc == 0)) || bad "update-only, not installed: exit $rc: $out"
	[[ $out != *'update skipped'* && $(idx 'tailscale set *') != -1 ]] || bad "update-only, not installed: the full converge did not run"
	rm -rf "$bd"

	t AC-021 "up without file: support fails closed, the key never goes on a command line"
	state_reset
	ts_in
	STUB_NO_FILE_FORM=1 run_copy "$tsc"
	((rc != 0)) || bad "exit 0 although up lacks file: support"
	[[ $(<"$stublog.keyfile") != *KEYFILE* ]] || bad "up ran without file: support"
	no_leak "no file: support"

	t AC-021b "up fails: fd 3 names a fixed reason class, never the raw output"
	for c in "requested tags [tag:x] are invalid or not permitted|NeedsLogin|tags refused" \
		"backend error: invalid key: unable to validate API key|NeedsLogin|refused the key or OAuth client" \
		"401 Unauthorized|NeedsLogin|refused the key or OAuth client" \
		"failed to connect to local tailscaled; dial unix /run/tailscale/tailscaled.sock: connect: connection refused|NeedsLogin|tailscaled stopped answering" \
		"dial tcp: lookup controlplane.tailscale.com: no such host|NeedsLogin|control plane unreachable" \
		"timeout waiting for Tailscale service to enter a Running state|NeedsMachineAuth|waits for device approval" \
		"timeout waiting for Tailscale service to enter a Running state|NeedsLogin|timed out before Running" \
		"odd failure on secret-tailnet.ts.net|NeedsLogin|exited non-zero, see"; do
		IFS='|' read -r c_out c_state c_why <<<"$c"
		state_reset
		ts_in
		STUB_UP_FAIL=$c_out STUB_STATE=$c_state run_copy "$tsc"
		((rc != 0)) || bad "up failed but exit 0 ($c_why)"
		[[ $out == *"auth failed: "*"$c_why"* ]] || bad "no reason '$c_why' in: $out"
		[[ $out != *"$c_out"* && $out != *ts.net* ]] || bad "raw up output reached fd 3: $out"
		no_leak "up failure: $c_why"
	done

	t AC-021 "sha256 mismatch: exit non-zero, tar never runs"
	state_reset
	ts_in
	STUB_SHA_BAD=1 run_copy "$tsc"
	((rc != 0)) || bad "exit 0 after a sha256 mismatch"
	[[ $(idx 'tar*') == -1 ]] || bad "tar ran on a tarball that failed its sha256 check"
	t AC-021 "a failed update restores the .bak binaries (text rule; the restore itself is live)"
	[[ $ts_text == *.bak* ]] || bad "tailscale.sh has no .bak backup and restore"

	t AC-025 "a failed peer ping only warns; the script reads no CODEX_BASE_URL"
	state_reset
	ts_in
	STUB_PEER_FAIL=1 run_copy "$tsc"
	((rc == 0)) || bad "a failed peer ping must only warn (exit $rc): $out"
	[[ $ts_text != *CODEX_BASE_URL* ]] || bad "tailscale.sh must not read CODEX_BASE_URL: the tailscale run loads no feiyi key"
	no_leak "peer check"

	t L5 "SIGPIPE: stdout closed after the first line, the run still completes"
	state_reset
	ts_in
	: >"$stublog"
	(
		for k in "${!IN[@]}"; do export "GCPVM_IN_$k=${IN[$k]}"; done
		printf '%s\n' "$tsc" >"$copy"
		PATH=/nonexistent BASH_ENV=$envf "$BASH" "$copy" 2>"$errf" </dev/null
		echo $? >"$stublog.rc"
	) | { IFS= read -r first; }
	mapfile -t calls <"$stublog"
	[[ $(<"$stublog.rc") == 0 ]] || bad "a closed stdout ended the run with exit $(<"$stublog.rc")"
	[[ $(idx 'tailscale up*') != -1 ]] || bad "the later steps did not run after stdout closed"

	t L5 "a held lock exits 75 with a busy line and no change"
	state_reset
	ts_in
	STUB_FLOCK_RC=1 run_copy "$tsc"
	[[ $rc == 75 && $out == *'gcp-vm-tailscale: busy'* && $(idx 'tailscale*') == -1 ]] || bad "a held lock must exit 75 with 'gcp-vm-tailscale: busy' (rc $rc)"
	no_leak "busy"
	t L3 "tailscaled gets -900 written live to /proc"
	state_reset
	ts_in
	run_copy "$tsc"
	pf=$dir/$id.proc-4242.oom_score_adj
	[[ -f $pf && $(<"$pf") == -900 ]] || bad "no -900 written to the /proc stand-in for the tailscaled MainPID"
fi

if ((!fail)); then
	echo "ok gcp-vm-init: tailscale.sh and feiyi.sh structure, stubbed runs, secrets, firewall and migration passed"
fi
exit "$fail"
