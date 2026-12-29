#!/usr/bin/bash
# Checks scripts/gcp-vm/runner.sh and scripts/gcp-vm/boot.sh (specs/002-vm-gh-runner S5). ACs 001 to 009, 021,
# 026, 027 (argv half); invariants I3 to I9, I15, I18, I20. Both scripts run from copies whose lock,
# log, swap, state and swappiness paths point at scratch files, in a child bash with exported stubs for
# docker, iptables, swapon, mkswap, fallocate, dd, journalctl, flock, timeout, sleep, df, chmod, mkdir,
# mv and getent. Each stub logs its argv (docker also its stdin) to $STUB_LOG. Real kernel locking is
# proven live (Q2), not here.
# Seams the plan leaves open, assumed here (see the report): the wait clock is reached through the
# stubbed `sleep` (it returns at once and counts), docker inspect answers are matched by the template
# text of --format, and boot.sh keeps its paths and wait limit in plain variables at the top of main.
# ponytail: text and stub checks. They prove the script says and calls the right things, not that COS
# accepts them.
set -uo pipefail
cd "${0%/*}/.." || exit 1

runner=scripts/gcp-vm/runner.sh
boot=scripts/gcp-vm/boot.sh
max_bytes=65536
dir=${TMPDIR:-/tmp}
[[ -d $dir && -w $dir ]] || dir=$PWD
id=vr.$$
stublog=$dir/$id.stub
runlog=$dir/$id.log
lockf=$dir/$id.lock
swapf=$dir/$id.swap
swappf=$dir/$id.swappiness
memf=$dir/$id.meminfo
statef=$dir/$id.state
copy=$dir/$id.sh
envf=$dir/$id.env
trap 'command -v rm >/dev/null && rm -f "$dir/$id".*' EXIT

fail=0
cur=""
t() { cur="$1 $2"; }
bad() {
	echo "FAIL $cur: $*"
	fail=1
}

# fake values; none is a real token, repository or digest
tok=FAKEREGTOKEN0123456789
repo=example-owner/example-runner-repo
dig=$(printf 'a%.0s' {1..64})
fw_a="-i docker0 -d 169.254.169.254 -p udp --dport 53 -j ACCEPT"
fw_b="-i docker0 -d 169.254.169.254 -p tcp --dport 53 -j ACCEPT"
fw_c="-i docker0 -d 169.254.169.254 -j REJECT"
fw_d="-i docker0 -d 10"".0.0.0/8 -j REJECT"
fw_e="-i docker0 -d 172"".16.0.0/12 -j REJECT"
fw_f="-i docker0 -d 192"".168.0.0/16 -j REJECT"
fw_g="-i docker0 -m conntrack --ctstate NEW -j REJECT"
fw_h="-i docker0 -d 100.64.0.0/10 -j REJECT"
# the TCP twin of each reject, and the whole set in the order it must be appended: 12 in GHR_FW, 2 in GHR_IN
rst() { local r=${1/ -m conntrack/ -p tcp -m conntrack}; [[ $r != "$1" ]] || r=${1/ -j REJECT/ -p tcp -j REJECT}; echo "$r --reject-with tcp-reset"; }
fw_all=("$fw_a" "$fw_b")
for p in "$fw_c" "$fw_d" "$fw_e" "$fw_f" "$fw_h" "$fw_g"; do fw_all+=("$(rst "$p")" "$p"); done

# --- stubs: one file sourced by the child through BASH_ENV --------------------------------------
IFS= read -r -d '' stubs <<'EOF'
rec() { [[ $1 != flock* && -n ${RUNNER_REG_TOKEN:-}${RUNNER_REPO:-} ]] && printf "ENVLEAK\n" >>"$STUB_LOG"; printf "%s\n" "$*" >>"$STUB_LOG"; }
docker() {
	rec "docker $*"
	case "$1" in
	run)
		if [[ " $* " == *" -i "* ]]; then
			local in
			IFS= read -r -d '' in || :
			rec "stdin ${in//$'\n'/ // }"
		fi
		[[ " $* " == *" --name gh-runner-diag "* ]] && { printf 1 >"$STUB_LOG.diag"; printf "%s\n" "${STUB_DIAG:-done}"; return "${STUB_DIAG_RC:-0}"; }
		[[ -n ${STUB_FAIL_RUN:-} && " $* " == *" --name gh-runner "* ]] && return 1
		[[ -n ${STUB_NO_REG:-} && " $* " == *" --entrypoint "* ]] && return 1
		[[ -n ${STUB_FAIL_REG:-} && " $* " == *" register"* ]] && { printf "line%s\n" {1..20} >&2; printf "cause: %s %s\n" "$STUB_TOK" "$STUB_REPO" >&2; return 1; }
		[[ " $* " == *" -d "* ]] && printf 1 >"$STUB_LOG.new"
		return 0
		;;
	stop) [[ -z ${STUB_STOP_FAIL:-} ]] || return 1; printf 1 >"$STUB_LOG.stopped" ;;
	ps)
		[[ -z ${STUB_PS_FAIL:-} ]] || return 124
		[[ -n ${STUB_CONTAINER:-} ]] || return 0
		if [[ ${STUB_RUNNING:-true} == false || -s $STUB_LOG.stopped ]]; then echo exited
		elif [[ -n ${STUB_RESTARTING:-} ]]; then echo restarting
		else echo running; fi
		;;
	rename)
		[[ "$2 $3" == "gh-runner gh-runner-old" ]] && printf 1 >"$STUB_LOG.ren"
		[[ "$2 $3" == "gh-runner-old gh-runner" ]] && : >"$STUB_LOG.ren"
		[[ -n ${STUB_RENAME_RACE:-} && "$2" == gh-runner ]] && return 1
		return 0
		;;
	version) [[ -z ${STUB_DOCKER_DOWN:-} ]] && echo 25.0.0 || return 1 ;;
	pull) [[ -z ${STUB_FAIL_PULL:-} ]] || return 1 ;;
	image)
		[[ $2 == inspect ]] && { [[ -n ${STUB_IMAGE:-} ]] || return 1; }
		;;
	volume)
		[[ $2 == inspect ]] && { [[ -n ${STUB_VOLS:-} ]] || return 1; }
		;;
	top)
		[[ -n ${STUB_TOP_FAIL:-} || (-n ${STUB_HEALTH_FAIL:-} && -s $STUB_LOG.new) ]] && return 1
		local n=0 cmd=Runner.Listener
		[[ -s $STUB_LOG.n ]] && n=$(<"$STUB_LOG.n")
		((n < ${STUB_SLOW_START:-0})) && cmd=entrypoint.sh
		printf 'PID CMD\n1 %s\n%s\n' "$cmd" "${STUB_BUSY:+2 Runner.Worker}" ;;
	inspect)
		[[ "$*" == *State.Status* ]] && { echo "${STUB_STATE:-running, exit 0, oom false, restarts 0}"; return 0; }
		local have_new=0 have_old=0
		[[ -n ${STUB_CONTAINER:-} ]] && have_new=1
		[[ -n ${STUB_OLD:-} ]] && have_old=1
		[[ -n ${STUB_OLD_ONLY:-} || -s $STUB_LOG.ren ]] && { have_new=0; have_old=1; }
		if [[ "$*" == *gh-runner-old* ]]; then ((have_old)) || return 1; else ((have_new)) || return 1; fi
		case "$*" in
		*RestartPolicy*) echo "${STUB_POLICY:-unless-stopped 0}" ;;
		*Labels*) echo "${STUB_LABEL:-$STUB_REV}" ;;
		*State.Restarting*) echo "${STUB_RUNNING:-true} ${STUB_RESTARTING:-false}" ;;
		*State.Running*) echo "${STUB_RUNNING:-true}" ;;
		*Image*) echo "${STUB_CONTAINER_IMAGE:-$STUB_IMAGE_REF}" ;;
		*) echo "${STUB_CONTAINER_IMAGE:-$STUB_IMAGE_REF} ${STUB_LABEL:-$STUB_REV} ${STUB_POLICY:-unless-stopped 0} ${STUB_RUNNING:-true}" ;;
		esac
		;;
	exec)
		case "$*" in
		*memory.peak*) [[ -n ${STUB_PEAK:-} ]] && echo "$STUB_PEAK"; return "${STUB_MEM_RC:-0}" ;;
		*memory.swap.peak*) [[ -n ${STUB_SWAP_PEAK:-} ]] && echo "$STUB_SWAP_PEAK"; return "${STUB_MEM_RC:-0}" ;;
		*memory.events*) [[ -n ${STUB_OOM:-} ]] && echo "$STUB_OOM"; return "${STUB_MEM_RC:-0}" ;;
		esac
		return "${STUB_EXEC_RC:-0}"
		;;
	logs) printf '%s\n' "${STUB_LOGS:-stub log line}"; return "${STUB_LOGS_RC:-0}" ;;
	esac
	return 0
}
ip6tables() {
	rec "ip6tables $*"
	[[ -z ${STUB_NO_IP6:-} ]] || return 127
	[[ " $* " != *" -C "* ]]
}
iptables() {
	rec "iptables $*"
	[[ -n ${STUB_NO_IPTABLES:-} ]] && return 127
	[[ -n ${STUB_NO_CHAIN:-} ]] && return 1
	if [[ -n ${STUB_PKTS:-} && " $* " == *" -v "* ]]; then
		local k=4
		[[ -s $STUB_LOG.diag ]] && k=7
		local head="Chain x"
		[[ " $* " == *" OUTPUT "* ]] && head="Chain OUTPUT (policy DROP $k packets, 0 bytes)"
		printf "%s\n" "$head" "pkts bytes target" "$k 0 REJECT" "$k 0 REJECT" "$k 0 REJECT"
		return 0
	fi
	if [[ " $* " == *" -t mangle "* ]]; then
		if [[ " $* " == *" -I "* ]]; then
			[[ -z ${STUB_DROP_FAIL:-} ]] || return 1
			printf 1 >"$STUB_LOG.ts"
			return 0
		fi
		[[ -z ${STUB_DROP_FAIL:-} ]] || return 1
		[[ -s $STUB_LOG.ts ]] && return 0
		[[ -n ${STUB_RULES:-} || -s $STUB_LOG.fw ]] || return 1
		[[ -z ${STUB_MISSING:-} || "$*" != *"$STUB_MISSING"* ]]
		return
	fi
	local fixed=0 have=0
	[[ -s $STUB_LOG.fw ]] && fixed=1
	[[ -n ${STUB_RULES:-} ]] && have=1
	((fixed)) && have=1
	[[ " $* " == *" -I "* && "$*" == *"-j GHR_"* ]] && printf 1 >"$STUB_LOG.fw"
	case " $* " in
	*" -S "*)
		if [[ "$*" == "-w -S" ]]; then
			[[ -z ${STUB_LIST_FAIL:-} ]] || return 1
			((have)) && printf "%s\n" "-A GHR_FW -j REJECT"
			return 0
		fi
		((have)) || return 0
		case "$*" in
		*DOCKER-USER*)
			printf '%s\n' "-N DOCKER-USER"
			[[ -n ${STUB_BAD_ORDER:-} && $fixed == 0 ]] && printf '%s\n' "-A DOCKER-USER -j RETURN"
			printf '%s\n' "-A DOCKER-USER -j GHR_FW"
			;;
		*INPUT*) printf '%s\n' "-P INPUT ACCEPT" "-A INPUT -j GHR_IN" ;;
		esac
		;;
	*" -C "*)
		((have)) || return 1
		((fixed)) || [[ -z ${STUB_MISSING:-} || "$*" != *"$STUB_MISSING"* ]] || return 1
		;;
	esac
	return 0
}
swapon() { rec "swapon $*"; [[ " $* " == *--show* ]] && { [[ -n ${STUB_SWAP_ON:-} ]] && echo "${STUB_SWAP_NAME:-$STUB_SWAPFILE}"; return 0; }; [[ -z ${STUB_SWAPON_FAIL:-} ]]; }
mkswap() { rec "mkswap $*"; return "${STUB_MKSWAP_RC:-0}"; }
swapoff() { rec "swapoff $*"; case "$*" in *.new*) return "${STUB_SWAPOFF_NEW_RC:-0}" ;; esac; return "${STUB_SWAPOFF_RC:-0}"; }
stat() { rec "stat $*"; case "$*" in *.new*) echo "${STUB_NEW_BYTES:-2147483648}" ;; *) echo "${STUB_SWAP_BYTES:-2147483648}" ;; esac; }
rm() { rec "rm $*"; }
fallocate() { rec "fallocate $*"; [[ -z ${STUB_FALLOCATE_FAIL:-} ]]; }
dd() { rec "dd $*"; return "${STUB_DD_RC:-0}"; }
journalctl() { rec "journalctl $*"; case "$*" in *vacuum*) echo "Vacuuming done, freed ${STUB_FREED:-0B} of archived journals" ;; *) [[ -n ${STUB_BOOT_REV:-} ]] && echo "vm-boot: rev $STUB_BOOT_REV" ;; esac; return 0; }
flock() { rec "flock $*"; return "${STUB_FLOCK_RC:-0}"; }
timeout() { rec "timeout $*"; [[ $1 == -k ]] && shift 2; shift; "$@"; }
sleep() { rec "sleep $*"; SECONDS=$((SECONDS + $1)); local n=0; [[ -f $STUB_LOG.n ]] && n=$(<"$STUB_LOG.n"); ((n++)); printf '%s' "$n" >"$STUB_LOG.n"; ((n > 600)) && kill -9 $$; return 0; }
df() { rec "df $*"; printf 'Filesystem 1K-blocks Used Available Use%% Mounted\nx 1 1 %s 1%% /\n' "${STUB_DF_KB:-20000000}"; }
chmod() { rec "chmod $*"; }
mkdir() { rec "mkdir $*"; }
mv() { rec "mv $*"; }
getent() { rec "getent $*"; [[ -z ${STUB_NO_DNS:-} ]] && echo "140.82.0.1 github.com"; }
EOF
printf '%s\n' "$stubs" >"$envf"

# --- structure rules (AC-001, AC-002, AC-004, I7, I9) --------------------------------------------

re_xtrace='(^|[[:space:];&|(])set[[:space:]]+-[A-Za-z]*x'
re_env='(^|[[:space:];&|(]|\$\()(printenv|env)([[:space:];|&)]|$)'
re_net='(^|[[:space:];&|(]|\$\()(curl|wget)([[:space:];|&)]|$)|https?://'
parses_clean() { printf '%s' "$1" | "$BASH" -n >/dev/null 2>&1; }

# structure NAME TEXT PREFIX: PREFIX is vm-runner or vm-boot (the line prefix the script prints).
structure() {
	local name=$1 text=$2 pfx=$3 line first="" last="" nmain=0 top=0 in=0 t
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
		[[ $t =~ ^BOOT_REV=[0-9]+$ ]] && continue
		last=$t
		[[ $t == 'main "$@"' ]] || { ((top++)); echo "FAIL $name: [top-level] statement outside main: ${t:0:40}"; fail=1; }
	done
	((nmain == 1)) || { echo "FAIL $name: [wrapper] need exactly one main() {, found $nmain"; fail=1; }
	[[ $last == 'main "$@"' ]] || { echo "FAIL $name: [wrapper] the last line must be: main \"\$@\""; fail=1; }
	((${#text} < max_bytes)) || { echo "FAIL $name: [size] script is not under $max_bytes bytes"; fail=1; }
	parses_clean "$text" || { echo "FAIL $name: [syntax] bash -n rejects the script"; fail=1; }
	[[ $text =~ $re_xtrace ]] && { echo "FAIL $name: [xtrace] no set -x"; fail=1; }
	[[ $text =~ $re_env ]] && { echo "FAIL $name: [env] no env or printenv"; fail=1; }
	[[ $text =~ $re_net ]] && { echo "FAIL $name: [network] no curl, wget or URL"; fail=1; }
	[[ $text == *"$pfx:"* ]] || { echo "FAIL $name: [prefix] lines start with '$pfx:'"; fail=1; }
}

# truncated copies: every cut inside main must fail bash -n (AC-004, I7)
trunc_check() { # name text
	local name=$1 text=$2 n=${#2} off k lo hi
	local pre=${text%%$'\nmain() {\n'*}
	[[ $pre == "$text" ]] && { echo "FAIL $name: [trunc] no main() { found"; fail=1; return; }
	lo=$((${#pre} + 11))
	hi=$((n - 12))
	((hi > lo)) || return
	RANDOM=17
	for ((k = 0; k < 40; k++)); do
		off=$((lo + (RANDOM * 32768 + RANDOM) % (hi - lo)))
		if parses_clean "${text:0:off}"; then
			echo "FAIL $name: [trunc] a copy cut at byte $off (inside main) parses"
			fail=1
			return
		fi
	done
}

# --- running a copy -------------------------------------------------------------------------------

# make_copy FILE: prints the text with its paths moved to scratch files.
make_copy() {
	local s
	s=$(<"$1")
	s=${s//"/run/vm-runner.lock"/$lockf}
	s=${s//"/var/log/vm-runner.log"/$runlog}
	s=${s//"/mnt/stateful_partition/swapfile"/$swapf}
	s=${s//"/proc/sys/vm/swappiness"/$swappf}
	s=${s//"/proc/meminfo"/$memf}
	s=${s//"/var/lib/vm-runner/docker"/$statef}
	s=${s//"/run/ghr-fw.lock"/$dir/$id.fwlock}
	printf '%s' "$s"
}

# run_copy TEXT [stdin]: sets out (fd 3), logtxt, rc, calls[]; token and repository come on stdin lines 1
# and 2 as the wrapper exports them, so the copy gets them as RUNNER_REG_TOKEN and RUNNER_REPO.
run_copy() {
	local text=$1
	: >"$stublog"
	: >"$stublog.n"
	: >"$stublog.fw"
	: >"$stublog.ren"
	: >"$stublog.new"
	: >"$stublog.diag"
	: >"$stublog.stopped"
	: >"$stublog.ts"
	: >"$runlog"
	printf '%s\n' "$text" >"$copy"
	out=$(PATH=/nonexistent BASH_ENV=$envf RUNNER_REG_TOKEN=${RT-$tok} RUNNER_REPO=${RR-$repo} "$BASH" "$copy" 2>&1 </dev/null)
	rc=$?
	logtxt=$(<"$runlog")
	mapfile -t calls <"$stublog"
}
joined_calls() { printf '%s\n' "${calls[@]}"; }
# idx GLOB: index of the first call matching GLOB, or -1
idx() {
	local i
	for ((i = 0; i < ${#calls[@]}; i++)); do [[ ${calls[i]} == $1 ]] && { echo "$i"; return; }; done
	echo -1
}
count() { local n=0 c; for c in "${calls[@]}"; do [[ $c == $1 ]] && ((n++)); done; echo "$n"; }
has_line() { [[ $out == *"$1"* ]]; }

present() { export STUB_IMAGE=1 STUB_VOLS=1 STUB_CONTAINER=1 STUB_RULES=1 STUB_SWAP_ON=1; }
absent() { unset STUB_IMAGE STUB_VOLS STUB_CONTAINER STUB_RULES STUB_SWAP_ON STUB_POLICY STUB_LABEL STUB_RUNNING STUB_CONTAINER_IMAGE STUB_MISSING; }

# --- the files ------------------------------------------------------------------------------------

if [[ ! -f $runner ]]; then
	t AC-004 "runner.sh exists"
	bad "$runner does not exist yet (plan S5, task T019)"
fi
if [[ ! -f $boot ]]; then
	t AC-009 "boot.sh exists"
	bad "$boot does not exist yet (plan S5, task T020)"
fi

export STUB_LOG=$stublog STUB_SWAPFILE=$swapf STUB_TOK=$tok STUB_REPO=$repo
img_ref="ghcr.io/sudtanj/gh-runner@sha256:$dig"
rev=1
boot_rev_expected=1
runner_text=""
if [[ -f $runner ]]; then
	runner_text=$(<"$runner")
	[[ $runner_text =~ ghcr\.io/sudtanj/gh-runner@sha256:([0-9a-f]{64}) ]] && img_ref=${BASH_REMATCH[0]}
	[[ $runner_text =~ CONFIG_REV=[\"\']?([0-9A-Za-z._-]+) ]] && rev=${BASH_REMATCH[1]}
	[[ $runner_text =~ BOOT_REV_EXPECTED=[\"\']?([0-9]+) ]] && boot_rev_expected=${BASH_REMATCH[1]}
fi
export STUB_IMAGE_REF=$img_ref STUB_REV=$rev

if [[ -f $runner ]]; then
	t AC-004 "runner.sh structure"
	structure "$runner" "$runner_text" vm-runner
	trunc_check "$runner" "$runner_text"
	for p in 'umask 077' 'exec 9>' 'flock -n 9' 'exit 75' 'vm-runner: busy' 'exec 3>&1 >>/var/log/vm-runner.log 2>&1' 'set -euo pipefail' 'trap ' 'say start' 'say ok'; do
		[[ $runner_text == *"$p"* ]] || bad "runner.sh lacks: $p"
	done
	[[ $runner_text == *ERR* && $runner_text == *LINENO* && $runner_text == *failed* ]] || bad "the ERR trap must print: vm-runner: failed <step> line <n>"
	[[ ${runner_text%%'flock -n 9'*} == *'umask 077'* ]] || bad "umask 077 must come before the lock"

	t AC-002 "image reference form (I9): digest only, no tag, no latest"
	n_ref=0
	while [[ $runner_text =~ ghcr\.io/sudtanj/gh-runner([^[:space:]\"\'\)]*) ]]; do
		((n_ref++))
		[[ ${BASH_REMATCH[1]} =~ ^@sha256:[0-9a-f]{64}$ ]] || bad "image reference ghcr.io/sudtanj/gh-runner${BASH_REMATCH[1]:0:30} is not @sha256:<64 lowercase hex>"
		runner_text_rest=${runner_text#*"${BASH_REMATCH[0]}"}
		runner_text=$runner_text_rest
	done
	runner_text=$(<"$runner")
	((n_ref >= 1)) || bad "no ghcr.io/sudtanj/gh-runner@sha256:<digest> reference found"
	[[ $runner_text != *':latest'* ]] || bad "a :latest tag appears"

	t AC-002 "the all-zero placeholder digest is gone once task T012 is marked done"
	if [[ -f specs/002-vm-gh-runner/tasks.md && $(<specs/002-vm-gh-runner/tasks.md) == *'- [x] T012 '* && $img_ref == *"sha256:$(printf '0%.0s' {1..64})" ]]; then
		bad "tasks.md marks T012 done but runner.sh still holds the placeholder digest"
	fi

	t AC-001 "docker is checked and answers before any other step"
	pre=${runner_text%%'docker version'*}
	[[ $pre != "$runner_text" ]] || bad "runner.sh never calls docker version"
	for w in iptables swapon fallocate 'docker pull' 'docker run' 'docker volume'; do
		[[ $pre != *"$w"* ]] || bad "'$w' appears before docker version"
	done
	[[ $runner_text == *'vm-runner: docker missing'* && $runner_text == *'vm-runner: docker not answering'* ]] || bad "missing the messages: docker missing, docker not answering"
fi

# --- behaviour: the first run, the order, the token only on stdin ----------------------------------

if [[ -f $runner ]]; then
	text=$(make_copy "$runner")
	unset STUB_IMAGE STUB_VOLS STUB_CONTAINER STUB_RULES STUB_SWAP_ON STUB_BUSY STUB_DOCKER_DOWN STUB_NO_IPTABLES STUB_NO_CHAIN
	unset STUB_FAIL_RUN STUB_FAIL_PULL STUB_NO_REG STUB_POLICY STUB_LABEL STUB_RUNNING STUB_CONTAINER_IMAGE STUB_MISSING
	unset STUB_SWAPON_FAIL STUB_FALLOCATE_FAIL STUB_FLOCK_RC STUB_EXEC_RC STUB_PEAK STUB_SWAP_PEAK STUB_OOM STUB_MEM_RC STUB_SWAPOFF_RC STUB_SWAPOFF_NEW_RC STUB_DD_RC STUB_MKSWAP_RC STUB_NEW_BYTES STUB_SWAP_BYTES STUB_SWAP_NAME STUB_NO_DNS STUB_BOOT_REV STUB_STOP_FAIL STUB_PS_FAIL STUB_DROP_FAIL STUB_LIST_FAIL STUB_NO_IP6 STUB_RESTARTING STUB_FREED STUB_DF_KB
	printf '20\n' >"$swappf"
	meminfo() { printf "MemAvailable: %s kB\nSwapTotal: %s kB\nSwapFree: %s kB\n" "$1" "$2" "$3" >"$memf"; }
	meminfo 500000 2097152 2097152

	t AC-001 "docker not answering: stops before any other call, exit 1"
	STUB_DOCKER_DOWN=1 run_copy "$text"
	((rc != 0 && rc != 75 && rc != 2)) || bad "exit $rc, want a failure"
	has_line "vm-runner: docker not answering" || bad "no 'vm-runner: docker not answering' in: $out"
	for w in 'iptables*' 'swapon*' 'fallocate*' 'docker pull*' 'docker run*' 'docker volume*' 'mkswap*'; do
		[[ $(idx "$w") == -1 ]] || bad "a '$w' call after docker failed"
	done

	t AC-006 "bad token and repository values exit 2 with no call after docker version (I4)"
	long101=$(printf 'a%.0s' {1..101})
	for v in 'short' 'has space in it' $'new\nline' 'quo"te12345' "quo'te12345" 'semi;colon123' 'dollar$VAR123' "$(printf 'A%.0s' {1..201})" 'é0123456789'; do
		RT=$v run_copy "$text"
		[[ $rc == 2 ]] || bad "token '${v:0:12}' exit $rc, want 2"
		has_line "vm-runner: bad token format" || bad "no 'vm-runner: bad token format' for '${v:0:12}'"
		[[ $out != *"$v"* || -z $v ]] || bad "the bad token value was printed"
		for ((i = 0; i < ${#calls[@]}; i++)); do
			[[ ${calls[i]} == 'docker version'* || ${calls[i]} == 'flock'* ]] || bad "token '${v:0:12}': call after docker version: ${calls[i]}"
		done
	done
	for v in '' ' ' 'owner/re po' $'owner/re\npo' 'owner/..' '../repo' 'owner' 'owner/repo/x' 'owner/"x' "$long101/r" "r/$long101" 'owner/répo'; do
		RR=$v run_copy "$text"
		[[ $rc == 2 ]] || bad "repository '${v:0:20}' exit $rc, want 2"
		has_line "vm-runner: bad repository format" || bad "no 'vm-runner: bad repository format' for '${v:0:20}'"
		for ((i = 0; i < ${#calls[@]}; i++)); do
			[[ ${calls[i]} == 'docker version'* || ${calls[i]} == 'flock'* ]] || bad "repository '${v:0:20}': call after docker version: ${calls[i]}"
		done
	done
	t AC-006 "an empty token needs no repository, a valid token needs one"
	RT= RR= STUB_IMAGE=1 STUB_VOLS=1 STUB_CONTAINER=1 STUB_RULES=1 STUB_SWAP_ON=1 run_copy "$text"
	[[ $rc == 0 ]] || bad "empty token and empty repository exit $rc: $out"

	t AC-003 "first run: each create once, in order, ends ok"
	run_copy "$text"
	[[ $rc == 0 ]] || bad "first run exit $rc: $out"
	[[ $out == *'vm-runner: ok' ]] || bad "first run should end with 'vm-runner: ok': $out"
	has_line "vm-runner: start" || bad "no 'vm-runner: start' line"
	i_ver=$(idx 'docker version*')
	i_swap=$(idx 'fallocate*')
	i_fw=$(idx 'iptables*-I*')
	i_pull=$(idx 'timeout*docker pull*')
	i_vol1=$(idx 'docker volume create gh-runner-state*')
	i_vol2=$(idx 'docker volume create gh-runner-work*')
	i_reg=$(idx 'docker run*register*')
	i_run=$(idx 'docker run -d*--name gh-runner *')
	i_iso=$(idx 'docker exec gh-runner*')
	first_call=""
	for c in "${calls[@]}"; do
		[[ $c == flock* ]] && continue
		first_call=$c
		break
	done
	[[ $first_call == 'docker version'* ]] || bad "docker version is not the first call after the lock, got: $first_call"
	for pair in "swap:$i_swap" "firewall:$i_fw" "pull:$i_pull" "volume state:$i_vol1" "volume work:$i_vol2" "register:$i_reg" "run:$i_run" "isolation:$i_iso"; do
		((${pair#*:} > 0)) || bad "first run made no ${pair%%:*} call"
	done
	((i_swap < i_fw && i_fw < i_pull && i_pull < i_vol1 && i_vol1 < i_vol2 && i_vol2 < i_reg && i_reg < i_run && i_run < i_iso)) || bad "step order wrong: swap $i_swap fw $i_fw pull $i_pull vols $i_vol1 $i_vol2 register $i_reg run $i_run isolation $i_iso"
	[[ $(count 'docker volume create*') == 2 ]] || bad "want 2 volume creates, got $(count 'docker volume create*')"
	[[ $(count 'docker run -d*') == 1 ]] || bad "want one run -d, got $(count 'docker run -d*')"
	[[ $(count 'docker pull*') == 1 ]] || bad "want one pull"
	[[ $(count 'timeout 420 docker pull'*) == 1 ]] || [[ $(count 'timeout*420*docker pull*') == 1 ]] || bad "the pull must run under timeout 420"
	[[ $(count 'docker rm*') == 0 || $(count 'docker rm gh-runner-old*') == 0 ]] || bad "first run removed a container that was never there"

	t AC-005 "the token is only on stdin of the registration container (I3)"
	all=$(joined_calls)
	i=0
	for ((i = 0; i < ${#calls[@]}; i++)); do
		c=${calls[i]}
		if [[ $c == stdin* ]]; then
			[[ $c == "stdin $tok // $repo"* ]] || bad "stdin is not 'token, repository': ${c:0:20}"
		else
			[[ $c != *"$tok"* ]] || bad "the token is in a stub call: ${c:0:60}"
			[[ $c != *"$repo"* ]] || bad "the repository is in a stub call: ${c:0:60}"
		fi
	done
	[[ $(count 'stdin*') == 1 ]] || bad "want one stdin record (the registration), got $(count 'stdin*')"
	[[ $all != *ENVLEAK* ]] || bad "RUNNER_REG_TOKEN or RUNNER_REPO was still in the environment at a stub call"
	[[ $out != *"$tok"* && $logtxt != *"$tok"* ]] || bad "the token reached fd 3 or the log"
	[[ $out != *"$repo"* ]] || bad "the repository reached fd 3"
	[[ $all != *RUNNER_REG_TOKEN* ]] || bad "the token is passed as an -e variable"
	[[ $(idx 'docker run*register*') != -1 ]] || bad "no registration run"
	reg_call=${calls[$(idx 'docker run*register*')]:-}
	for p in '--rm' ' -i ' '--user 0' 'RUNNER_ALLOW_RUNASROOT=1' 'LD_LIBRARY_PATH=/no-libicu' '--cap-drop ALL' '--cap-add CHOWN' '--security-opt no-new-privileges' '--memory 256m' '--pids-limit 128' 'gh-runner-state:/state' "$img_ref register"; do
		[[ " $reg_call " == *"$p"* ]] || bad "registration argv lacks: $p"
	done
	t AC-027 "the run container has no root user and no RUNNER_ALLOW_RUNASROOT"
	run_call=${calls[$(idx 'docker run -d*')]:-}
	[[ $run_call != *'--user 0'* && $run_call != *RUNNER_ALLOW_RUNASROOT* ]] || bad "root settings leaked into the run container"
	[[ $run_call == *'gh-runner-state:/state:ro'* ]] || bad "the state mount must be :ro"
fi

# --- behaviour: converged VM, drift, restore, busy, registration, swap, journal -----------------

if [[ -f $runner ]]; then
	forbidden_when_converged=('docker stop*' 'docker rm*' 'docker rename*' 'docker pull*' 'docker volume create*' 'docker run -d*' 'docker start*' 'iptables*-I*' 'iptables*-D*' 'iptables*-A *' 'iptables* -F *' 'iptables* -N *' 'swapon [!-]*' 'swapoff*' 'rm *' 'mkswap*' 'fallocate*' 'dd *')

	t AC-003 "converged VM, empty token: every step unchanged, no create or replace call (I5)"
	present
	RT= RR= run_copy "$text"
	[[ $rc == 0 ]] || bad "exit $rc: $out"
	for p in "${forbidden_when_converged[@]}"; do
		[[ $(idx "$p") == -1 ]] || bad "converged run made a '$p' call: ${calls[$(idx "$p")]}"
	done
	[[ $(count 'docker run*') -le 1 ]] || bad "more than the one throwaway registration check ran"
	[[ $out != *' changed'* ]] || bad "a step printed changed on a converged VM: $out"
	[[ $out == *unchanged* ]] || bad "no 'unchanged' line"
	[[ $out == *'vm-runner: ok' ]] || bad "run did not end ok"
	[[ $(idx 'journalctl*vacuum*') != -1 ]] || bad "the journal vacuum must run every time"
	[[ $out == *'journal unchanged'* ]] || bad "freed 0B must print 'journal unchanged'"
	t AC-003 "running it twice gives the same calls (I6)"
	first=$(joined_calls)
	RT= RR= run_copy "$text"
	[[ $(joined_calls) == "$first" ]] || bad "a second converged run made different calls"

	t AC-003 "journal vacuum that freed space prints changed"
	STUB_FREED=12.0M RT= RR= run_copy "$text"
	[[ $out == *'journal changed'* ]] || bad "freed 12.0M should print 'journal changed'"

	t AC-009 "converged VM: iptables is only asked with -C, never inserted (I5)"
	[[ $(count 'iptables*-C*') -ge 8 ]] || bad "want 8 iptables -C checks, got $(count 'iptables*-C*')"

	t AC-003 "a matching but stopped container is only started (I20)"
	STUB_RUNNING=false RT= RR= run_copy "$text"
	[[ $rc == 0 ]] || bad "exit $rc: $out"
	[[ $(count 'docker start gh-runner*') == 1 ]] || bad "want one docker start gh-runner"
	[[ $(idx 'docker run -d*') == -1 && $(idx 'docker stop*') == -1 && $(idx 'docker rename*') == -1 ]] || bad "a stopped matching container was replaced"

	t AC-003 "a drifted digest, label or restart policy replaces the container once, stop-rename-run-remove (I20)"
	for drift in "STUB_CONTAINER_IMAGE=ghcr.io/sudtanj/gh-runner@sha256:$(printf 'c%.0s' {1..64})" "STUB_LABEL=0-old" "STUB_POLICY=always 0" "STUB_POLICY=no 0" "STUB_POLICY=on-failure 5"; do
		(
			export "$drift"
			RT= RR= run_copy "$text"
			[[ $rc == 0 ]] || bad "drift $drift: exit $rc: $out"
			[[ $(count 'docker run -d*--name gh-runner *') == 1 ]] || bad "drift $drift: want one run -d, got $(count 'docker run -d*--name gh-runner *')"
			a=$(idx 'docker stop gh-runner*')
			b=$(idx 'docker rename gh-runner gh-runner-old*')
			c=$(idx 'docker run -d*--name gh-runner *')
			d=$(idx 'docker rm gh-runner-old*')
			((a >= 0 && a < b && b < c && c < d)) || bad "drift $drift: order stop $a rename $b run $c rm $d"
			[[ $out == *'container changed'* ]] || bad "drift $drift: no 'container changed'"
			exit "$fail"
		) || fail=1
	done

	t AC-003 "a replacement that fails after the old container stopped restores it"
	STUB_LABEL=0-old STUB_FAIL_RUN=1 RT= RR= run_copy "$text"
	((rc != 0 && rc != 75)) || bad "exit $rc, want a failure"
	a=$(idx 'docker rename gh-runner gh-runner-old*')
	b=$(idx 'docker rename gh-runner-old gh-runner*')
	c=$(idx 'docker start gh-runner*')
	((a >= 0 && b > a && c > b)) || bad "restore order wrong: rename away $a, rename back $b, start $c"
	[[ $out == *'restored previous container'* ]] || bad "no 'restored previous container'"
	[[ $out == *'vm-runner: failed '* ]] || bad "the failure line 'vm-runner: failed <step> line <n>' is missing"
	[[ $(idx 'docker rm gh-runner-old*') == -1 ]] || bad "the old container was removed although the new one failed"

	t AC-003 "a running job delays replacement, then exit 75; the container is not stopped"
	STUB_LABEL=0-old STUB_BUSY=1 RT= RR= run_copy "$text"
	[[ $rc == 75 ]] || bad "exit $rc, want 75"
	[[ $out == *'vm-runner: busy running a job'* ]] || bad "no 'vm-runner: busy running a job'"
	[[ $(count 'sleep*') -ge 2 ]] || bad "no waiting before giving up"
	[[ $(idx 'docker stop*') == -1 && $(idx 'docker run -d*') == -1 ]] || bad "a busy runner was stopped or replaced"

	t AC-003 "a failed stop restores the old container without removing it (rollback covers the stop)"
	STUB_LABEL=0-old STUB_STOP_FAIL=1 RT= RR= run_copy "$text"
	((rc != 0 && rc != 75)) || bad "exit $rc, want a failure"
	[[ $(idx 'docker start gh-runner*') != -1 ]] || bad "the old container was not started again"
	[[ $(idx 'docker rm -f gh-runner') == -1 && $(idx 'docker rename*') == -1 ]] || bad "a failed stop removed or renamed the old container"
	[[ $out == *'restored previous container'* ]] || bad "no 'restored previous container'"

	t AC-003 "a failed isolation check after a replacement removes the new container and restores the old one"
	STUB_LABEL=0-old STUB_EXEC_RC=1 RT= RR= run_copy "$text"
	((rc != 0 && rc != 75)) || bad "exit $rc, want a failure"
	a=$(idx 'docker rename gh-runner gh-runner-old*')
	b=$(idx 'docker run -d*--name gh-runner *')
	c=$(idx 'docker rm -f gh-runner')
	d=$(idx 'docker rename gh-runner-old gh-runner*')
	e=$(idx 'docker start gh-runner*')
	((a >= 0 && b > a && c > b && d > c && e > d)) || bad "rollback order: rename $a run $b rm new $c rename back $d start $e"
	[[ $(idx 'docker rm gh-runner-old*') == -1 ]] || bad "the old container was removed although isolation failed"
	[[ $out == *'isolation failed'* && $out == *'restored previous container'* ]] || bad "messages missing: $out"

	t AC-003 "the isolation checks wait for the listener, and the wait is bounded by time"
	STUB_SLOW_START=3 STUB_LABEL=0-old RT= RR= run_copy "$text"
	a=$(idx 'docker exec gh-runner*')
	n=0
	for ((i = 0; i < a; i++)); do [[ ${calls[i]} == 'sleep 2' ]] && ((n++)); done
	[[ $rc == 0 && $n == 3 ]] || bad "listener after 3 waits: rc $rc, $n waits before the checks"
	STUB_SLOW_START=1000 STUB_LABEL=0-old RT= RR= run_copy "$text"
	a=$(idx 'docker exec gh-runner*')
	n=0
	for ((i = 0; i < a; i++)); do [[ ${calls[i]} == 'sleep 2' ]] && ((n++)); done
	((rc == 0 && n >= 40 && n <= 45)) || bad "a listener that never starts: rc $rc, $n waits of 2 s, want about 90 s"
	[[ $(idx 'timeout 10 docker top gh-runner') != -1 ]] || bad "the wait's docker top must run under timeout 10"

	t AC-003 "a failed isolation check reports exit code, container state and only known log messages"
	leaky=example-owner/example-owner-repo
	logs="vm-runner-image: metadata or host reachable, or firewall not ready
2030-01-01 00:00:00Z: Listening for Jobs at https://github.com/$leaky
2030-01-01 00:00:00Z: Running job: secret-deploy
dir /home/runner/_work/${leaky##*/} token $tok
connect 192.0.2.7:443 failed"
	STUB_LOGS=$logs STUB_STATE="restarting, exit 1, oom false, restarts 2" STUB_EXEC_RC=137 STUB_LABEL=0-old RT= RR=$leaky run_copy "$text"
	[[ $out == *'isolation failed (exit 137): no output'* ]] || bad "no exit code: $out"
	[[ $out == *'vm-runner: container state: restarting, exit 1, oom false, restarts 2'* ]] || bad "no container state: $out"
	[[ $out == *'vm-runner: log: vm-runner-image: metadata or host reachable'* && $out == *'vm-runner: log: Listening for Jobs'$'\n'* ]] || bad "log lines missing: $out"
	for p in -repo example-owner "$tok" secret-deploy 192.0.2.7 github.com; do
		[[ $out != *"$p"* ]] || bad "log content reached fd 3 ($p): $out"
	done
	a=$(idx 'timeout 10 docker logs*')
	((a >= 0 && a < $(idx 'docker rm -f gh-runner'))) || bad "the logs must be read under timeout 10, before the container is removed"
	[[ $(idx 'timeout 10 docker inspect --format {{.State.Status}}*') != -1 ]] || bad "the state must be read under timeout 10"
	STUB_LOGS_RC=1 STUB_EXEC_RC=1 STUB_LABEL=0-old RT= RR= run_copy "$text"
	[[ $(count 'docker rm -f gh-runner') == 1 && $(count 'docker rename gh-runner-old gh-runner') == 1 ]] || bad "unreadable logs must not roll back twice: $out"

	t AC-003 "a failed isolation check names the failing probe checks from a confined throwaway container"
	STUB_LOGS="vm-runner-image: probe failed: gateway-ssh 124" STUB_DIAG=$'metadata4 0\ngateway-ssh 124\nnoise 192.0.2.7\ndone' \
		STUB_EXEC_RC=1 STUB_LABEL=0-old RT= RR= run_copy "$text"
	for p in 'probe check failed: metadata4 0' 'probe check failed: gateway-ssh 124' 'log: vm-runner-image: probe failed: gateway-ssh 124'; do
		[[ $out == *"vm-runner: $p"* ]] || bad "missing '$p': $out"
	done
	[[ $out != *192.0.2.7* && $out != *'all passed'* && $out != *unreadable* ]] || bad "wrong diagnosis output: $out"
	a=$(idx 'docker run --rm --name gh-runner-diag*')
	diag_call=${calls[a]:-}
	for p in '--cap-drop ALL' '--security-opt no-new-privileges' '--read-only' '--entrypoint bash' '--memory 160m'; do
		[[ $diag_call == *"$p"* ]] || bad "the throwaway container lacks $p"
	done
	[[ $diag_call != *--network* && $diag_call != *--privileged* && $diag_call != *' -v '* ]] || bad "the throwaway container is not confined: $diag_call"
	b=$(idx 'docker stop gh-runner')
	((a >= 0 && b >= 0 && b < a)) || bad "the crash-looping container must be stopped before the checks (stop $b, run $a)"
	[[ $(count 'docker rm -f gh-runner-diag') == 2 ]] || bad "the throwaway container must be cleared before and after"
	STUB_EXEC_RC=1 STUB_LABEL=0-old RT= RR= run_copy "$text"
	[[ $out == *'vm-runner: probe checks all passed'* ]] || bad "no all-passed line: $out"
	[[ $out != *'reject packets'* ]] || bad "unreadable counters must print nothing: $out"
	STUB_PKTS=1 STUB_EXEC_RC=1 STUB_LABEL=0-old RT= RR= run_copy "$text"
	[[ $out == *'vm-runner: probe reject packets: metadata 3, host 3'* ]] || bad "counter growth missing: $out"
	[[ $out == *'vm-runner: output policy DROP, packets that reached it 3'* ]] || bad "OUTPUT policy counter line missing: $out"
	STUB_DIAG=junk STUB_DIAG_RC=124 STUB_EXEC_RC=1 STUB_LABEL=0-old RT= RR= run_copy "$text"
	[[ $out == *'vm-runner: probe check unreadable (exit 124)'* && $out == *'restored previous container'* && $out != *junk* ]] ||
		bad "a timed out diagnosis must be reported and still roll back: $out"
	unset STUB_EXEC_RC

	t AC-003 "a failed health check after a replacement rolls back the same way"
	STUB_LOGS=$logs STUB_STATE="exited, exit 1, oom true, restarts 4" STUB_LABEL=0-old STUB_HEALTH_FAIL=1 RT= RR=$leaky run_copy "$text"
	((rc != 0 && rc != 75)) || bad "exit $rc, want a failure"
	[[ $(idx 'docker rename gh-runner-old gh-runner*') != -1 && $(idx 'docker rm gh-runner-old*') == -1 ]] || bad "health failure did not restore the old container"
	[[ $out == *'container not running'* && $out == *'restored previous container'* ]] || bad "messages missing: $out"
	[[ $out == *'vm-runner: container state: exited, exit 1, oom true, restarts 4'* && $out == *'vm-runner: log: Listening for Jobs'* ]] || bad "the health failure did not report state and logs: $out"
	for p in -repo example-owner secret-deploy 192.0.2.7; do
		[[ $out != *"$p"* ]] || bad "log content reached fd 3 on a health failure ($p): $out"
	done

	t AC-003 "the old container is removed only after isolation and health passed"
	STUB_LABEL=0-old RT= RR= run_copy "$text"
	a=$(idx 'docker exec gh-runner*')
	b=$(idx 'docker top gh-runner*')
	c=$(idx 'docker rm gh-runner-old*')
	((a >= 0 && c > a)) || bad "old container removed before the isolation check (exec $a, rm $c)"
	l=-1
	for ((i = 0; i < ${#calls[@]}; i++)); do [[ ${calls[i]} == 'docker top gh-runner'* ]] && l=$i; done
	((l >= 0 && c > l)) || bad "old container removed before the health check (last top $l, rm $c)"

	t AC-003 "the health step prints one mem line, unknown when the cgroup files cannot be read, and the run still passes"
	STUB_LABEL=0-old RT= RR= run_copy "$text"
	[[ $rc == 0 && $out == *'mem peak unknown, swap peak unknown, oom_kill unknown'* ]] || bad "mem line missing or run failed (exit $rc): $out"
	STUB_PEAK=268435456 STUB_SWAP_PEAK=104857600 STUB_OOM=2 STUB_LABEL=0-old RT= RR= run_copy "$text"
	[[ $rc == 0 && $out == *'mem peak 256 MiB, swap peak 100 MiB, oom_kill 2'* ]] || bad "readable values not printed as MiB and count (exit $rc): $out"
	STUB_PEAK=268435456 STUB_OOM=2 STUB_LABEL=0-old RT= RR= run_copy "$text"
	[[ $rc == 0 && $out == *'mem peak 256 MiB, swap peak unknown, oom_kill 2'* ]] || bad "an unreadable swap peak must print unknown on its own (exit $rc): $out"
	STUB_PEAK=junk STUB_SWAP_PEAK=y STUB_OOM=x STUB_LABEL=0-old RT= RR= run_copy "$text"
	[[ $rc == 0 && $out == *'mem peak unknown, swap peak unknown, oom_kill unknown'* ]] || bad "non-numeric values must print unknown (exit $rc): $out"
	STUB_PEAK=268435456 STUB_SWAP_PEAK=1 STUB_OOM=1 STUB_MEM_RC=1 STUB_LABEL=0-old RT= RR= run_copy "$text"
	[[ $rc == 0 && $out == *'mem peak unknown, swap peak unknown, oom_kill unknown'* ]] || bad "a failing cgroup read must print unknown and not fail the run (exit $rc): $out"

	t AC-003 "a failed isolation check on an unchanged container stops it"
	STUB_EXEC_RC=1 RT= RR= run_copy "$text"
	((rc != 0)) || bad "exit 0 after a failed isolation check"
	[[ $(idx 'docker stop gh-runner*') != -1 ]] || bad "an exposed container was left running"

	t AC-003 "a failed registration starts the old container again and fails"
	STUB_FAIL_REG=1 run_copy "$text"
	((rc != 0 && rc != 75)) || bad "exit $rc, want a failure"
	[[ $out == *'registration failed'* && $out == *'restored previous container'* ]] || bad "messages missing: $out"
	[[ $out == *'registration failed (exit 1)'* && $out == *'vm-runner: register: cause: [redacted] [redacted]'* ]] || bad "cause missing: $out"
	[[ $out == *'register: line20'* && $out != *"register: line1"$'\n'* ]] || bad "want only the last 15 lines: $out"
	[[ $out != *"$tok"* && $out != *"$repo"* ]] || bad "the token or repository reached fd 3: $out"
	a=$(idx 'docker stop gh-runner*')
	b=$(idx 'docker start gh-runner*')
	((a >= 0 && b > a)) || bad "stop $a, start $b: the old container was not started after the failed registration"
	[[ $(idx 'docker run -d*') == -1 ]] || bad "a replacement ran after a failed registration"

	t AC-003 "only gh-runner-old left behind: it is renamed back first"
	STUB_OLD_ONLY=1 RT= RR= run_copy "$text"
	[[ $(idx 'docker rename gh-runner-old gh-runner*') != -1 && $out == *'recover changed'* ]] || bad "gh-runner-old was not recovered: $out"

	t AC-003 "a process list that cannot be read is not idle: delay, then exit 75"
	STUB_LABEL=0-old STUB_TOP_FAIL=1 RT= RR= run_copy "$text"
	[[ $rc == 75 && $out == *'busy running a job'* ]] || bad "unreadable docker top counted as idle (rc $rc)"
	[[ $(idx 'docker stop*') == -1 ]] || bad "the container was stopped"
	t AC-003 "a stopped container is idle however its process list answers"
	STUB_LABEL=0-old STUB_RUNNING=false STUB_BUSY=1 RT= RR= run_copy "$text"
	[[ $rc == 0 ]] || bad "a stopped container delayed the replacement (rc $rc)"

	t AC-003 "prune touches runner images only; the journal vacuum keeps stderr"
	present
	RT= RR= run_copy "$text"
	[[ $(idx 'docker image prune -a -f --filter label=io.gh-runner.image=true*') != -1 ]] || bad "prune is not filtered to runner images"
	[[ $runner_text == *'journalctl --vacuum-size=64M 2>&1'* ]] || bad "the vacuum output must include stderr"
	[[ $runner_text == *'trap on_signal TERM HUP INT'* ]] || bad "a TERM, HUP or INT must roll back too"

	t AC-003 "a stop followed by a rename the trap saw only half of: the old container is renamed back before it is started"
	STUB_LABEL=0-old STUB_RENAME_RACE=1 RT= RR= run_copy "$text"
	((rc != 0 && rc != 75)) || bad "exit $rc, want a failure"
	a=$(idx 'docker rename gh-runner gh-runner-old*')
	b=$(idx 'docker rename gh-runner-old gh-runner*')
	c=$(idx 'docker start gh-runner*')
	((a >= 0 && b > a && c > b)) || bad "rename away $a, rename back $b, start $c"
	[[ $(idx 'docker rm -f gh-runner') == -1 ]] || bad "the old container was removed"

	t AC-003 "both containers present and gh-runner running: the stale gh-runner-old is removed"
	STUB_OLD=1 RT= RR= run_copy "$text"
	[[ $(idx 'docker rm -f gh-runner-old*') != -1 && $out == *'recover changed'* ]] || bad "the stale gh-runner-old stayed: $out"
	[[ $(idx 'docker run -d*') == -1 ]] || bad "a stale old container caused a replacement"

	t AC-009 "a missing DOCKER-USER chain stops a running container before the run fails"
	STUB_NO_CHAIN=1 RT= RR= run_copy "$text"
	((rc != 0)) || bad "a missing chain did not fail the run"
	[[ $(idx 'docker stop gh-runner*') != -1 ]] || bad "the container was left running without a firewall chain"
	[[ $(idx 'docker start*') == -1 ]] || bad "a container was started"

	t AC-009 "the firewall rebuild runs under the lock file; a converged run never takes it"
	RT= RR= run_copy "$text"
	[[ $(idx 'flock -w*') == -1 ]] || bad "a converged run took the firewall lock"
	STUB_MISSING="$fw_c" RT= RR= run_copy "$text"
	[[ $(idx 'flock -w 120 8') != -1 ]] || bad "the rebuild did not take the firewall lock"
	a=$(idx 'flock -w 120 8')
	b=$(idx 'iptables* -F *')
	((b > a)) || bad "the rules were flushed before the lock was held (lock $a, flush $b)"

	t AC-009 "firewall: a VM with the old chains (no TCP reset) is rebuilt, even while the container crash-loops"
	present
	STUB_MISSING="$(rst "$fw_c")" STUB_RESTARTING=true STUB_BUSY=1 RT= RR= run_copy "$text"
	[[ $rc == 0 && $out == *'firewall changed'* ]] || bad "old chains were not rebuilt (rc $rc): $out"
	[[ $(count 'iptables* -F *') == 2 && $(idx 'docker stop gh-runner*') != -1 ]] || bad "want the crash loop stopped and both chains rebuilt"
	unset STUB_RESTARTING

	t AC-026 "tailscale0 is dropped from docker0 in the mangle table, which no filter chain order can get ahead of"
	ts="-i docker0 -o tailscale0 -j DROP"
	absent
	run_copy "$text"
	a=$(idx "iptables -w -t mangle -I FORWARD $ts")
	b=$(idx 'iptables* -I DOCKER-USER 1 -j GHR_FW*')
	((a >= 0 && b > a)) || bad "the drop must be in mangle FORWARD before the jumps (drop $a, jump $b)"
	present
	run_copy "$text"
	[[ $(idx "iptables -w -t mangle -C FORWARD $ts") != -1 && $(idx 'iptables*-I*') == -1 ]] || bad "a converged run must check the drop and insert nothing"
	STUB_MISSING="$ts" RT= RR= run_copy "$text"
	[[ $rc == 0 && $out == *'firewall changed'* && $(idx "iptables -w -t mangle -I FORWARD $ts") != -1 ]] || bad "a missing drop was not re-added (rc $rc): $out"
	STUB_MISSING="$ts" STUB_BUSY=1 RT= RR= run_copy "$text"
	[[ $rc == 0 && $(idx 'docker stop*') == -1 && $(idx 'iptables* -F *') == -1 && $out == *'firewall changed'* ]] ||
		bad "a missing drop alone must be added without stopping a busy runner (rc $rc): $out"
	STUB_DROP_FAIL=1 STUB_BUSY=1 RT= RR= run_copy "$text"
	[[ $rc != 0 && $rc != 75 && $(idx 'docker stop gh-runner') != -1 && $out == *'firewall: the tailscale drop could not be added'* ]] ||
		bad "a drop that cannot be added must stop a busy runner and fail (rc $rc): $out"
	[[ $out != *'not confirmed stopped'* && $(idx 'docker run -d*') == -1 ]] || bad "wrong lines or a container was started: $out"
	STUB_DROP_FAIL=1 STUB_STOP_FAIL=1 RT= RR= run_copy "$text"
	[[ $out == *'not confirmed stopped'*'tailscale drop could not be added'* ]] || bad "a failed stop was not reported: $out"
	STUB_NO_CHAIN=1 STUB_STOP_FAIL=1 RT= RR= run_copy "$text"
	[[ $rc != 0 && $out == *'not confirmed stopped'*'no DOCKER-USER chain'* ]] || bad "no chain and a failed stop (rc $rc): $out"
	unset STUB_DROP_FAIL STUB_STOP_FAIL
	t AC-026 "the IPv6 twin of the drop is added, and a host without ip6tables still converges"
	RT= RR= run_copy "$text"
	[[ $(idx "ip6tables -w -t mangle -I FORWARD $ts") != -1 ]] || bad "no ip6tables drop"
	STUB_NO_IP6=1 RT= RR= run_copy "$text"
	[[ $rc == 0 && $out == *'firewall unchanged'* ]] || bad "a missing ip6tables failed the run (rc $rc): $out"
	unset STUB_NO_IP6

	t AC-009 "firewall: nothing is flushed unless the runner is confirmed stopped or absent"
	STUB_MISSING="$fw_c" STUB_STOP_FAIL=1 RT= RR= run_copy "$text"
	[[ $rc != 0 && $(idx 'iptables* -F *') == -1 && $out == *'not confirmed stopped, the rules are left as they are'* ]] || bad "flushed past a failed stop (rc $rc): $out"
	STUB_MISSING="$fw_c" STUB_PS_FAIL=1 RT= RR= run_copy "$text"
	[[ $rc != 0 && $(idx 'iptables* -F *') == -1 ]] || bad "an unanswered docker ps was read as stopped (rc $rc): $out"
	unset STUB_MISSING STUB_STOP_FAIL STUB_PS_FAIL

	t AC-026 "every docker run resolves through the metadata resolver, not the host's MagicDNS"
	runs=0
	# resolver_on_runs: counts the docker run calls of the last script run and fails any without the resolver
	resolver_on_runs() {
		for c in "${calls[@]}"; do
			[[ $c == 'docker run '* ]] || continue
			((runs++))
			[[ $c == *' --dns 169.254.169.254 --dns-search . '* ]] || bad "a container without the metadata resolver: $c"
		done
	}
	absent
	STUB_EXEC_RC=1 run_copy "$text"
	resolver_on_runs
	present
	RT= RR= run_copy "$text"
	resolver_on_runs
	((runs == 4)) || bad "want the register, runner, diagnosis and registration-check runs, saw $runs"
	unset STUB_EXEC_RC

	t AC-003 "a running container created before the resolver flag is replaced once"
	present
	STUB_LABEL=6 RT= RR= run_copy "$text"
	[[ $rc == 0 && $(count 'docker run -d*--dns 169.254.169.254 --dns-search . *') == 1 && $(idx 'docker rename gh-runner gh-runner-old*') != -1 ]] ||
		bad "the old container kept the host's resolver (rc $rc): $out"

	t AC-004 "the flock stub answering 1: exit 75, 'vm-runner: busy', no docker call (I15)"
	STUB_FLOCK_RC=1 run_copy "$text"
	[[ $rc == 75 ]] || bad "exit $rc, want 75"
	[[ $out == *'vm-runner: busy'* ]] || bad "no 'vm-runner: busy'"
	[[ $(idx 'docker*') == -1 ]] || bad "docker was called without the lock"
	unset STUB_FLOCK_RC

	t AC-005 "an empty token with no registration fails and names the cause"
	absent
	export STUB_IMAGE=1 STUB_VOLS=1 STUB_RULES=1 STUB_SWAP_ON=1
	STUB_NO_REG=1 RT= RR= run_copy "$text"
	((rc != 0)) || bad "exit 0 without a registration and without a token"
	[[ $out == *'vm-runner: not registered and no token'* ]] || bad "message missing: $out"
	[[ $(idx 'docker run -d*') == -1 ]] || bad "the container was started without a registration"

	t AC-008 "swap: a fresh 2 GiB file by fallocate, chmod 600, mkswap, swapon; one dd retry when swapon rejects the file"
	absent
	run_copy "$text"
	a=$(idx 'fallocate -l 2048M*')
	b=$(idx 'chmod 600*')
	c=$(idx 'mkswap*')
	d=$(idx "swapon*$swapf*")
	((a >= 0 && b > a && c > b && d > c)) || bad "swap order: fallocate $a chmod $b mkswap $c swapon $d"
	[[ $out == *'swap changed'* ]] || bad "no 'swap changed'"
	[[ $(idx 'swapoff*') == -1 ]] || bad "a fresh swap file must not call swapoff"
	[[ $(idx "mv $swapf.new $swapf") != -1 ]] || bad "a fresh swap file is built at the temp path and moved into place"
	[[ $(idx "timeout 300 dd*") == -1 ]] || bad "dd ran without a failed fallocate"
	STUB_SWAPON_FAIL=1 run_copy "$text"
	[[ $rc == 0 ]] || bad "a failing swapon must not fail the run, exit $rc"
	[[ $(count 'dd *') == 1 ]] || bad "want exactly one dd retry, got $(count 'dd *')"
	[[ ${calls[$(idx "timeout 300 dd*")]} == *"count=2048"* ]] || bad "the dd retry must write 2048 MiB: ${calls[$(idx 'dd *')]}"
	[[ $out == *'vm-runner: swap skipped ('* ]] || bad "no 'swap skipped (<reason>)': $out"
	[[ $out == *'vm-runner: ok' ]] || bad "the run did not end ok after swap skipped"
	unset STUB_SWAPON_FAIL
	STUB_DF_KB=1000000 run_copy "$text"
	[[ $(idx 'fallocate*') == -1 && $(idx 'dd *') == -1 ]] || bad "low disk must skip swap"
	[[ $out == *'swap skipped'* && $rc == 0 ]] || bad "low disk: want 'swap skipped' and exit 0"
	STUB_DF_KB=5000000 run_copy "$text"
	[[ $(idx 'fallocate*') == -1 && $out == *'swap skipped (low disk)'* ]] || bad "5 GiB free is under the 6 GiB floor and must skip swap"
	STUB_DF_KB=7000000 run_copy "$text"
	[[ $(idx 'fallocate*') != -1 && $out == *'swap changed'* ]] || bad "7 GiB free must create swap"
	unset STUB_DF_KB

	t AC-008 "swap: a 2 GiB file in use stays, whole-line match only"
	present
	run_copy "$text"
	[[ $out == *'swap unchanged'* && $(idx 'swapoff*') == -1 && $(idx 'fallocate*') == -1 && $(idx 'rm *') == -1 ]] || bad "a correctly sized swap file was touched: $out"
	STUB_SWAP_NAME=${swapf}2 run_copy "$text"
	[[ $out != *'swap unchanged'* && $(idx "fallocate*$swapf.new*") != -1 ]] || bad "a swap area named ${swapf##*/}2 must not count as the swap file: $out"

	t AC-008 "swap: a 512 MiB file is replaced in the order create temp, swapon temp, swapoff old, mv"
	STUB_SWAP_BYTES=536870912 run_copy "$text"
	a=$(idx "fallocate -l 2048M $swapf.new")
	b=$(idx "mkswap $swapf.new")
	c=$(idx "swapon $swapf.new")
	d=$(idx "timeout 120 swapoff $swapf")
	e=$(idx "mv $swapf.new $swapf")
	((a >= 0 && b > a && c > b && d > c && e > d)) || bad "resize order: fallocate $a mkswap $b swapon $c swapoff $d mv $e"
	[[ $out == *'swap changed'* && $rc == 0 ]] || bad "resize: want 'swap changed' and exit 0: $out"

	t AC-008 "swap: creating the new file fails while the old one is active: old kept, temp removed, run ok"
	STUB_SWAP_BYTES=536870912 STUB_SWAPON_FAIL=1 run_copy "$text"
	[[ $(idx "swapoff $swapf") == -1 && $(idx 'mv *') == -1 ]] || bad "the old swap file was switched off or replaced after a failed create"
	l=-1
	for ((i = 0; i < ${#calls[@]}; i++)); do [[ ${calls[i]} == "rm -f $swapf.new" ]] && l=$i; done
	((l > $(idx "swapon $swapf.new") && l > $(idx 'dd *'))) || bad "the temp file was not removed after the failed create (last rm $l)"
	[[ $out == *'swap resize skipped'* && $rc == 0 && $out == *'vm-runner: ok' ]] || bad "failed create: want 'swap resize skipped' and ok (exit $rc): $out"

	t AC-008 "swap: swap in use at or above half of MemAvailable: old not switched off, resize skipped"
	meminfo 500000 2097152 1847152
	STUB_SWAP_BYTES=536870912 run_copy "$text"
	[[ $(idx "swapoff $swapf") == -1 && $(idx 'mv *') == -1 && $out == *'swap resize skipped'* && $rc == 0 ]] || bad "250000 kB in use of 500000 kB available must skip (exit $rc): $out"
	meminfo 500000 2097152 1847153
	STUB_SWAP_BYTES=536870912 run_copy "$text"
	[[ $(idx "swapoff $swapf") != -1 && $out == *'swap changed'* ]] || bad "just under half must resize: $out"
	meminfo 500000 2097152 2097152

	t AC-008 "swap: unreadable /proc/meminfo or heavy swap use: nothing is switched off or removed, both areas stay"
	meminfo 500000 2097152 1847152
	STUB_SWAP_BYTES=536870912 run_copy "$text"
	[[ $(idx "swapon $swapf.new") != -1 && $(idx "swapoff*") == -1 && $(idx "mv *") == -1 ]] || bad "heavy swap use: nothing may be switched off or moved"
	l=-1
	for ((i = 0; i < ${#calls[@]}; i++)); do [[ ${calls[i]} == "rm -f $swapf.new" ]] && l=$i; done
	((l < $(idx "swapon $swapf.new"))) || bad "heavy swap use: rm of the active new file (last rm $l)"
	[[ $out == *'swap resize skipped'* && $rc == 0 && $out == *'vm-runner: ok' ]] || bad "heavy swap use must skip and end ok (exit $rc): $out"
	meminfo 500000 2097152 2097152
	memf_kept=$memf memf=$dir/$id.nomem
	text_nomem=$(make_copy "$runner")
	memf=$memf_kept
	STUB_SWAP_BYTES=536870912 run_copy "$text_nomem"
	l=-1
	for ((i = 0; i < ${#calls[@]}; i++)); do [[ ${calls[i]} == "rm -f $swapf.new" ]] && l=$i; done
	[[ $(idx "swapoff*") == -1 && $(idx "mv *") == -1 && $out == *"swap resize skipped"* && $rc == 0 && $out == *"vm-runner: ok" ]] || bad "unreadable meminfo must skip the resize and end ok (exit $rc): $out"
	((l < $(idx "swapon $swapf.new"))) || bad "unreadable meminfo: rm of the active new file (last rm $l)"

	t AC-008 "swap: swapoff of the old file fails or times out: resize skipped, new file switched off and removed, run ok"
	for rc_off in 1 124; do
		STUB_SWAP_BYTES=536870912 STUB_SWAPOFF_RC=$rc_off run_copy "$text"
		[[ $out == *'swap resize skipped'* && $rc == 0 && $out == *'vm-runner: ok' ]] || bad "swapoff rc $rc_off: want 'swap resize skipped' and ok (exit $rc): $out"
		[[ $(idx "mv *") == -1 ]] || bad "swapoff rc $rc_off: the new file was moved over the old one"
		l=-1
		for ((i = 0; i < ${#calls[@]}; i++)); do [[ ${calls[i]} == "rm -f $swapf.new" ]] && l=$i; done
		((l > $(idx "swapoff $swapf.new") && $(idx "swapoff $swapf.new") != -1)) || bad "swapoff rc $rc_off: the new file was not switched off then removed (last rm $l)"
		[[ $(idx "timeout 120 swapoff $swapf.new") != -1 ]] || bad "swapoff rc $rc_off: the failure-path swapoff of the new file must run under timeout 120"
	done
	STUB_SWAP_BYTES=536870912 STUB_SWAPOFF_RC=1 STUB_SWAPOFF_NEW_RC=1 run_copy "$text"
	l=-1
	for ((i = 0; i < ${#calls[@]}; i++)); do [[ ${calls[i]} == "rm -f $swapf.new" ]] && l=$i; done
	[[ $(idx "swapoff $swapf.new") != -1 && $l -lt $(idx "swapon $swapf.new") && $out == *'swap resize skipped'* && $rc == 0 && $out == *'vm-runner: ok' ]] || bad "both swapoffs fail: the active new file must stay, no rm after swapon (last rm $l, exit $rc): $out"
	STUB_SWAP_BYTES=536870912 STUB_DF_KB=1000000 run_copy "$text"
	[[ $(idx 'swapoff*') == -1 && $(idx 'rm *') == -1 && $out == *'swap skipped (low disk)'* ]] || bad "low disk must keep the old swap file: $out"

	t AC-008 "swap: a failed fallocate then a truncated dd (rc 124) is never formatted, activated or moved"
	for old_on in 1 ""; do
		if [[ -n $old_on ]]; then present; else absent; fi
		STUB_SWAP_BYTES=536870912 STUB_FALLOCATE_FAIL=1 STUB_DD_RC=124 run_copy "$text"
		[[ $(idx 'mkswap*') == -1 && $(idx "swapon $swapf.new") == -1 && $(idx 'mv *') == -1 && $(idx 'swapoff*') == -1 && $rc == 0 && $out == *'vm-runner: ok'* ]] || bad "truncated dd (old active '$old_on'): mkswap/swapon/mv/swapoff ran or the run failed (exit $rc): $out"
		[[ $out == *'swap resize skipped'* || -z $old_on ]] || bad "truncated dd with an old file: want 'swap resize skipped': $out"
		[[ -n $old_on || $out == *'swap skipped ('* ]] || bad "truncated dd, no old file: want 'swap skipped (<reason>)': $out"
	done
	absent
	STUB_MKSWAP_RC=1 run_copy "$text"
	[[ $(idx "swapon $swapf.new") == -1 && $(idx 'mv *') == -1 && $rc == 0 ]] || bad "a failed mkswap must stop before swapon and mv (exit $rc)"
	present

	t AC-008 "swap: the new file listed active is never unlinked; moved into place when complete, else skipped"
	STUB_SWAP_NAME=$swapf.new run_copy "$text"
	[[ $out == *'swap unchanged'* && $(idx 'rm *') == -1 && $(idx 'swapoff*') == -1 && $(idx 'fallocate*') == -1 && $(idx 'mv *') == -1 ]] || bad "a moved new file listed as .new must count as in place: $out"
	STUB_SWAP_NAME=$swapf.new STUB_SWAP_BYTES=536870912 run_copy "$text"
	[[ $(idx "mv $swapf.new $swapf") != -1 && $out == *'swap changed'* && $(idx 'rm *') == -1 && $(idx 'fallocate*') == -1 && $(idx 'swapoff*') == -1 ]] || bad "an interrupted resize (.new active, complete, old inactive) must be finished with a mv: $out"
	STUB_SWAP_NAME=$swapf.new STUB_SWAP_BYTES=536870912 STUB_DF_KB=1000000 run_copy "$text"
	[[ $(idx "mv $swapf.new $swapf") != -1 && $out == *'swap changed'* && $out != *'low disk'* ]] || bad "an active complete .new must be moved even when disk is low: $out"
	STUB_SWAP_NAME=$swapf.new STUB_SWAP_BYTES=536870912 STUB_NEW_BYTES=1048576 run_copy "$text"
	[[ $(idx 'rm *') == -1 && $(idx 'mv *') == -1 && $(idx 'fallocate*') == -1 && $out == *'swap resize skipped'* && $rc == 0 && $out == *'vm-runner: ok' ]] || bad ".new active with the wrong size must be skipped, not unlinked (exit $rc): $out"
	absent

	t AC-008 "sysctl: swappiness written 20 when different, left alone when 20"
	printf '60\n' >"$swappf"
	run_copy "$text"
	[[ $(<"$swappf") == 20 ]] || bad "swappiness is '$(<"$swappf")', want 20"
	[[ $out == *'sysctl changed'* ]] || bad "no 'sysctl changed'"
	run_copy "$text"
	[[ $out == *'sysctl unchanged'* ]] || bad "no 'sysctl unchanged' the second time"

	t AC-009 "firewall: nothing present, fourteen rules appended in order into two chains, then one jump each at the top"
	absent
	run_copy "$text"
	want_rules=("${fw_all[@]}")
	ins_calls=()
	for c in "${calls[@]}"; do [[ $c == iptables*' -A '* ]] && ins_calls+=("$c"); done
	((${#ins_calls[@]} == 14)) || bad "want 14 iptables -A calls, got ${#ins_calls[@]}"
	for ((i = 0; i < 14 && i < ${#ins_calls[@]}; i++)); do
		[[ ${ins_calls[i]} == *"${want_rules[i]}"* ]] || bad "rule $((i + 1)) text is '${ins_calls[i]}', want one holding '${want_rules[i]}'"
	done
	for i in 12 13; do [[ ${ins_calls[i]:-} == *' GHR_IN '* ]] || bad "rule $((i + 1)) goes to the GHR_IN chain"; done
	for i in {0..11}; do [[ ${ins_calls[i]:-} == *' GHR_FW '* ]] || bad "rule $((i + 1)) goes to the GHR_FW chain"; done
	a=$(idx 'iptables*-A *')
	b=$(idx 'iptables* -I DOCKER-USER 1 -j GHR_FW*')
	c=$(idx 'iptables* -I INPUT 1 -j GHR_IN*')
	((a >= 0 && b > a && c > a)) || bad "the jumps must come after the rules: first -A $a, jumps $b $c"
	[[ $out == *'firewall changed'* ]] || bad "no 'firewall changed'"
	[[ $(idx 'docker stop*') == -1 ]] || bad "a container that does not exist was stopped for the repair"

	t AC-009 "firewall: one rule missing: a running container is stopped, both chains rebuilt whole, no run claims unchanged"
	present
	STUB_MISSING="$fw_c" RT= RR= run_copy "$text"
	[[ $rc == 0 ]] || bad "exit $rc: $out"
	n_ins=0
	for c in "${calls[@]}"; do [[ $c == iptables*' -A '* ]] && ((n_ins++)); done
	((n_ins == 14)) || bad "want 14 rules appended again, got $n_ins"
	[[ $(count 'iptables* -F *') == 2 ]] || bad "want both chains flushed once, got $(count 'iptables* -F *')"
	a=$(idx 'docker stop gh-runner*')
	b=$(idx 'iptables* -F *')
	((a >= 0 && b > a)) || bad "the container must be stopped before the rules are rebuilt (stop $a, flush $b)"
	[[ $out == *'firewall changed'* ]] || bad "no 'firewall changed'"

	t AC-009 "firewall: all rules present but the jump is not the first rule: rebuilt"
	present
	STUB_BAD_ORDER=1 RT= RR= run_copy "$text"
	[[ $rc == 0 && $out == *'firewall changed'* ]] || bad "a jump behind another rule was accepted (rc $rc)"

	t AC-009 "firewall: no DOCKER-USER chain or no iptables fails the run and starts no container"
	absent
	STUB_NO_CHAIN=1 run_copy "$text"
	((rc != 0)) || bad "a missing chain did not fail the run"
	[[ $(idx 'docker run -d*') == -1 && $(idx 'docker start*') == -1 ]] || bad "a container was started without the firewall"
	unset STUB_NO_CHAIN
	STUB_NO_IPTABLES=1 run_copy "$text"
	((rc != 0)) || bad "a missing iptables did not fail the run"
	[[ $(idx 'docker run -d*') == -1 ]] || bad "a container was started without iptables"
	unset STUB_NO_IPTABLES

	t AC-009 "the boot step warns on a rev mismatch or unknown, never fails"
	present
	STUB_BOOT_REV=$((boot_rev_expected + 1)) RT= RR= run_copy "$text"
	[[ $rc == 0 ]] || bad "a boot rev mismatch failed the run: $rc"
	[[ $out == *"vm-runner: boot rev $((boot_rev_expected + 1)) expected $boot_rev_expected"* ]] || bad "no boot rev warning: $out"
	STUB_BOOT_REV=$boot_rev_expected RT= RR= run_copy "$text"
	[[ $out != *'boot rev '*expected* ]] || bad "a matching boot rev warned"
	RT= RR= run_copy "$text"
	[[ $rc == 0 && $out == *'boot rev unknown'* ]] || bad "no 'boot rev unknown' without a journal line (rc $rc)"

	t AC-004 "vm-runner.log over 1 MiB is truncated at the start of a run"
	big=$(printf 'x%.0s' {1..1200})
	: >"$runlog"
	for ((i = 0; i < 900; i++)); do printf '%s\n' "$big" >>"$runlog"; done
	out=$(PATH=/nonexistent BASH_ENV=$envf RUNNER_REG_TOKEN= RUNNER_REPO= "$BASH" "$copy" 2>&1 </dev/null)
	logtxt=$(<"$runlog")
	((${#logtxt} < 1048576)) || bad "the log was not truncated (${#logtxt} bytes)"
	[[ $logtxt != "$big"* ]] || bad "the old log content is still at the top"

	# Lifecycle simulation: the runs a VM sees one after another, each with the stubs set the way the
	# previous run left the VM (first install, a no-change re-run, an upgrade met by a busy runner and
	# retried, a registration failure that heals, a missing DOCKER-USER chain that heals).
	t AC-003 "lifecycle: install, re-run, busy upgrade then retry, failed registration then retry, missing chain then retry"
	absent
	run_copy "$text"
	[[ $rc == 0 && $out == *'vm-runner: ok' ]] || bad "step 1 first install: exit $rc: $out"
	[[ $(count 'docker run -d*') == 1 && $(count 'docker volume create*') == 2 ]] || bad "step 1: want one container and two volumes created"
	present
	RT= RR= run_copy "$text"
	[[ $rc == 0 && $out != *' changed'* && $(count 'docker run -d*') == 0 && $(count 'docker rm*') == 0 ]] || bad "step 2 re-run with no change: exit $rc: $out"
	STUB_LABEL=0-old STUB_BUSY=1 RT= RR= run_copy "$text"
	[[ $rc == 75 && $(count 'docker stop*') == 0 && $(count 'docker run -d*') == 0 ]] || bad "step 3 upgrade with a busy runner: exit $rc, want 75 and nothing stopped"
	STUB_LABEL=0-old RT= RR= run_copy "$text"
	[[ $rc == 0 && $(count 'docker run -d*') == 1 && $(count 'docker rename gh-runner gh-runner-old*') == 1 && $(count 'docker rm gh-runner-old*') == 1 ]] ||
		bad "step 4 the retry of the upgrade once idle: exit $rc, run $(count 'docker run -d*'), rename $(count 'docker rename gh-runner gh-runner-old*'), rm old $(count 'docker rm gh-runner-old*')"
	STUB_FAIL_REG=1 run_copy "$text"
	[[ $rc != 0 && $rc != 75 && $(count 'docker run -d*') == 0 && $(count 'docker start gh-runner*') -ge 1 ]] || bad "step 5 registration failure: exit $rc, the old runner must be started again and nothing replaced"
	run_copy "$text"
	[[ $rc == 0 && $out == *'vm-runner: ok' ]] || bad "step 6 retry after the registration failure: exit $rc: $out"
	STUB_NO_CHAIN=1 RT= RR= run_copy "$text"
	[[ $rc != 0 && $rc != 75 && $(count 'docker run -d*') == 0 && $(count 'docker stop gh-runner*') -ge 1 ]] || bad "step 7 missing DOCKER-USER chain: exit $rc, the running container must be stopped and nothing started"
	RT= RR= run_copy "$text"
	[[ $rc == 0 && $out != *' changed'* ]] || bad "step 8 chain back: exit $rc: $out"
	absent
fi

# --- the run container's argv (AC-007, I8) ----------------------------------------------------------

# check_argv NAME ARGV: every plan flag with its value, none of the forbidden ones.
check_argv() {
	local name=$1 a=" $2 " p n_v=0 w
	local -a need=(
		' docker run -d ' ' --name gh-runner ' ' --init ' ' --restart unless-stopped ' ' --memory 160m ' ' --memory-swap 512m '
		' --cpus 1 ' ' --cpu-shares 128 ' ' --oom-score-adj 1000 ' ' --pids-limit ' ' --cap-drop ALL ' ' --security-opt no-new-privileges ' ' --read-only '
		' --log-driver local ' ' --log-opt max-size=' ' --log-opt max-file=' ' -v gh-runner-state:/state:ro '
		' -v gh-runner-work:/home/runner/_work ' ' --tmpfs /tmp:' ' --tmpfs /home/runner/_diag:' ' -e HOME=/home/runner/_work/_home '
		' --label io.gh-runner.rev=' ' --stop-timeout 30 ' ' --ipc private ' ' --ulimit nofile=8192:8192 ' ' --dns 169.254.169.254 --dns-search . '
	)
	for p in "${need[@]}"; do
		[[ $a == *"$p"* ]] || { echo "FAIL $name: [argv] lacks:$p"; fail=1; }
	done
	[[ $a =~ [[:space:]]--restart[[:space:]]+([^[:space:]]+) && ${BASH_REMATCH[1]} != unless-stopped ]] && { echo "FAIL $name: [argv] restart policy ${BASH_REMATCH[1]}"; fail=1; }
	for w in '--privileged' '--network' '--net ' '--net=' '--pid host' '--pid=host' '--ipc host' '--ipc=host' '--device' '--cap-add' 'apparmor=unconfined' 'seccomp=unconfined' 'docker.sock' '/mnt/stateful_partition' '--user 0' '--userns' '--uts' 'RUNNER_ALLOW_RUNASROOT' ' -p ' '--publish' '--memory-swappiness' '--restart always' '--restart no' '--restart=always'; do
		[[ $a != *"$w"* ]] || { echo "FAIL $name: [argv] forbidden: $w"; fail=1; }
	done
	[[ $a =~ -v[[:space:]]+[^[:space:]]+:[^[:space:]]+:rw ]] && { echo "FAIL $name: [argv] a :rw mount"; fail=1; }
	local rest=$a
	while [[ $rest =~ [[:space:]]-v[[:space:]] ]]; do
		((n_v++))
		rest=${rest#*" -v "}
	done
	((n_v == 2)) || { echo "FAIL $name: [argv] want exactly two -v, found $n_v"; fail=1; }
}

good_argv="docker run -d --name gh-runner --dns 169.254.169.254 --dns-search . --init --restart unless-stopped --memory 160m --memory-swap 512m --cpus 1 --cpu-shares 128 --oom-score-adj 1000 --pids-limit 512 --ulimit nofile=8192:8192 --cap-drop ALL --security-opt no-new-privileges --ipc private --read-only --tmpfs /tmp:rw,exec,nosuid,size=32m --tmpfs /home/runner/_diag:rw,nosuid,size=16m,uid=10001 -e HOME=/home/runner/_work/_home --stop-timeout 30 --log-driver local --log-opt max-size=10m --log-opt max-file=3 -v gh-runner-state:/state:ro -v gh-runner-work:/home/runner/_work --label io.gh-runner.rev=1 $img_ref"
argv_mut() { # name old new: the mutated argv must produce a message
	local t=${good_argv/"$2"/"$3"} before=$fail
	[[ $t == "$good_argv" ]] && { echo "FAIL self-test: $1 did not change the fixture"; fail=1; return; }
	fail=0
	check_argv fixture "$t" >/dev/null
	((fail)) || { fail=$before; echo "FAIL self-test: argv mutation '$1' was not caught"; fail=1; return; }
	fail=$before
}
t AC-007 "argv checker self-test"
before=$fail
fail=0
[[ -z $(check_argv fixture "$good_argv") ]] || { fail=1; echo "FAIL self-test: the good argv fails: $(check_argv fixture "$good_argv")"; }
((fail)) && before=1
fail=$before
argv_mut "memory 1g" "--memory 160m" "--memory 1g"
argv_mut "fixture 13: --memory 256m back on the runner" "--memory 160m" "--memory 256m"
argv_mut "container swap" "--memory-swap 512m" "--memory-swap 1g"
argv_mut "no cpus" "--cpus 1 " ""
argv_mut "no oom-score-adj" "--oom-score-adj 1000 " ""
argv_mut "no cpu-shares" "--cpu-shares 128 " ""
argv_mut "oom-score-adj 0" "--oom-score-adj 1000" "--oom-score-adj 0"
argv_mut "restart always" "--restart unless-stopped" "--restart always"
argv_mut "restart on-failure:3" "--restart unless-stopped" "--restart on-failure:3"
argv_mut "restart no" "--restart unless-stopped" "--restart no"
argv_mut "no read-only" "--read-only " ""
argv_mut "no cap-drop" "--cap-drop ALL " ""
argv_mut "state mount rw" "gh-runner-state:/state:ro" "gh-runner-state:/state:rw"
argv_mut "state mount without :ro" "gh-runner-state:/state:ro" "gh-runner-state:/state"
argv_mut "privileged" "--init" "--init --privileged"
argv_mut "network host" "--init" "--init --network host"
argv_mut "net flag" "--init" "--init --net=bridge"
argv_mut "pid host" "--init" "--init --pid host"
argv_mut "ipc host" "--ipc private" "--ipc host"
argv_mut "device" "--init" "--init --device /dev/kvm"
argv_mut "cap-add" "--init" "--init --cap-add NET_ADMIN"
argv_mut "seccomp unconfined" "--init" "--init --security-opt seccomp=unconfined"
argv_mut "apparmor unconfined" "--init" "--init --security-opt apparmor=unconfined"
argv_mut "docker socket" "-v gh-runner-work" "-v /var/run/docker.sock:/var/run/docker.sock -v gh-runner-work"
argv_mut "host stateful mount" "-v gh-runner-work:/home/runner/_work" "-v gh-runner-work:/home/runner/_work -v /mnt/stateful_partition:/x"
argv_mut "no log driver" "--log-driver local " ""
argv_mut "no log cap" "--log-opt max-size=10m " ""
argv_mut "no no-new-privileges" "--security-opt no-new-privileges " ""
argv_mut "no pids limit" "--pids-limit 512 " ""
argv_mut "run as root" "--init" "--init --user 0"
argv_mut "published port" "--init" "--init -p 80:80"

if [[ -f $runner ]]; then
	t AC-007 "the real run container argv passes the checker (I8)"
	absent
	run_copy "$text"
	run_call=${calls[$(idx 'docker run -d*--name gh-runner *')]:-}
	if [[ -n $run_call ]]; then check_argv "$runner" "$run_call"; else bad "no docker run -d call for gh-runner"; fi
	[[ $run_call == *"$img_ref"* ]] || bad "the run container does not use the pinned image reference"
	[[ $run_call == *' --tmpfs /tmp:rw,exec,nosuid,size=32m '* ]] || bad "/tmp tmpfs must be size=32m: $run_call"
	[[ $rev == 7 ]] || bad "CONFIG_REV is $rev, want 7 (the containers gained --dns)"
	[[ $run_call == *' --memory 160m --memory-swap 512m '* && $run_call == *' --cpu-shares 128 '* && $run_call == *' --oom-score-adj 1000 '* ]] || bad "AC-010: the runner container must have --memory 160m --memory-swap 512m --cpu-shares 128 --oom-score-adj 1000: $run_call"
	# fixture 14: the revision check refuses CONFIG_REV=6 in the script text
	[[ $runner_text =~ CONFIG_REV=7([^0-9]|$) ]] || bad "runner.sh must hold CONFIG_REV=7"
	old_text=${runner_text/CONFIG_REV=7/CONFIG_REV=6}
	[[ $old_text != "$runner_text" && ! $old_text =~ CONFIG_REV=7([^0-9]|$) ]] || bad "fixture 14: CONFIG_REV=6 should fail the revision check"
	[[ $boot_rev_expected == 8 ]] || bad "BOOT_REV_EXPECTED is $boot_rev_expected, want 8"

	t AC-026 "the fourteen rules have the same text in runner.sh and boot.sh"
	for p in "${fw_all[@]}"; do
		body=${p#-i docker0 }
		[[ $runner_text == *"$body"* ]] || bad "runner.sh lacks the rule text: $body"
		if [[ -f $boot ]]; then
			[[ $(<"$boot") == *"$body"* ]] || bad "boot.sh lacks the rule text: $body"
		fi
	done
	[[ $runner_text != *'--dport 80'* ]] || bad "the first draft's port 80 rule is still there"
	# block TEXT NAME: the body of the function NAME in a script
	block() { local b=${1#*$'\n\t'"$2() {"$'\n'}; [[ $b != "$1" ]] && printf '%s' "${b%%$'\n\t}'*}"; }
	if [[ -f $boot ]]; then
		for p in runner_down fw_complete; do
			a=$(block "$runner_text" "$p") && [[ -n $a && $a == "$(block "$(<"$boot")" "$p")" ]] || bad "$p differs between runner.sh and boot.sh"
		done
		[[ $runner_text =~ local\ ts_drop=\"[^\"]*\" ]] && [[ $(<"$boot") == *"${BASH_REMATCH[0]}"* ]] || bad "ts_drop differs between runner.sh and boot.sh"
	fi

	t AC-026 "isolation: the exec command holds the six checks and a failure fails the run naming the step"
	for p in 'id -u' '/var/run/docker.sock' '/dev/tcp/169.254.169.254/80' 'getent hosts github.com' '/proc/net/if_inet6' '/dev/tcp/fd20:ce::254/80'; do
		[[ $runner_text == *"$p"* ]] || bad "the isolation check lacks: $p"
	done
	STUB_EXEC_RC=1 run_copy "$text"
	((rc != 0 && rc != 75)) || bad "a failing isolation check exit $rc, want a failure"
	[[ $out == *'vm-runner: failed isolation'* || $out == *'vm-runner: isolation failed'* ]] || bad "the failure does not name the isolation step: $out"
	unset STUB_EXEC_RC

	t AC-007 "a failing pull stops before volumes and container, hint without the daemon text"
	absent
	STUB_FAIL_PULL=1 run_copy "$text"
	((rc != 0)) || bad "a failing pull did not fail the run"
	[[ $(idx 'docker run -d*') == -1 ]] || bad "a container was started after a failed pull"
	unset STUB_FAIL_PULL
fi

# --- boot.sh (AC-021, AC-026, I18) ---------------------------------------------------------------------

if [[ -f $boot ]]; then
	btext=$(<"$boot")
	t AC-021 "boot.sh structure and truncation"
	structure "$boot" "$btext" vm-boot
	trunc_check "$boot" "$btext"
	barg=1
	[[ $btext =~ BOOT_REV=([0-9]+) ]] && barg=${BASH_REMATCH[1]} || bad "boot.sh has no BOOT_REV=<n>"
	[[ $barg == 8 ]] || bad "BOOT_REV is $barg, want 8"
	[[ $barg == "$boot_rev_expected" ]] || bad "BOOT_REV $barg differs from BOOT_REV_EXPECTED $boot_rev_expected in runner.sh"
	bcopy=$(make_copy "$boot")
	boot_present() { export STUB_CONTAINER=1 STUB_RUNNING=false; }

	t AC-021 "chain present: first line is vm-boot: rev N, rules inserted before docker start, container started, exit 0 (I18)"
	absent
	boot_present
	run_copy "$bcopy"
	[[ $rc == 0 ]] || bad "exit $rc: $out"
	first=${out%%$'\n'*}
	[[ $first == "vm-boot: rev $barg" ]] || bad "first line is '$first', want 'vm-boot: rev $barg'"
	i_ins=-1
	i_start=$(idx 'docker start gh-runner*')
	last_ins=-1
	for ((i = 0; i < ${#calls[@]}; i++)); do [[ ${calls[i]} == iptables*' -'[AI]' '* ]] && last_ins=$i; done
	((last_ins >= 0 && i_start > last_ins)) || bad "every iptables -I must precede docker start (last -I $last_ins, start $i_start)"
	n_ins=0
	for c in "${calls[@]}"; do [[ $c == iptables*' -A '* ]] && ((n_ins++)); done
	((n_ins == 14)) || bad "want 14 rules appended, got $n_ins"
	for p in "${fw_all[@]}"; do
		[[ $(joined_calls) == *"${p#-i docker0 }"* ]] || bad "boot.sh did not insert: $p"
	done

	t AC-021 "rules already present: no insert, container still started"
	export STUB_RULES=1
	run_copy "$bcopy"
	[[ $(idx 'iptables*-I*') == -1 && $(idx 'iptables*-A *') == -1 ]] || bad "rules present but written again"
	[[ $(idx 'docker start gh-runner*') != -1 ]] || bad "the stopped container was not started"
	unset STUB_RULES

	t AC-021 "container running or absent: no docker start, exit 0"
	STUB_RUNNING=true run_copy "$bcopy"
	[[ $rc == 0 && $(idx 'docker start*') == -1 ]] || bad "a running container was started (rc $rc)"
	unset STUB_CONTAINER
	run_copy "$bcopy"
	[[ $rc == 0 && $(idx 'docker start*') == -1 ]] || bad "an absent container was started (rc $rc)"

	t AC-021 "the chain never appears: no docker start, no rules claimed, exit 0, output says so"
	boot_present
	STUB_NO_CHAIN=1 run_copy "$bcopy"
	[[ $rc == 0 ]] || bad "exit $rc, want 0"
	[[ $(idx 'docker start*') == -1 ]] || bad "docker start without the firewall rules"
	[[ ${out%%$'\n'*} == "vm-boot: rev $barg" ]] || bad "the first line must still be the rev"
	[[ $out == *'vm-boot: '*chain* ]] || bad "no line about the chain: $out"
	unset STUB_NO_CHAIN

	t AC-021 "the chain never appears and the container runs: it is stopped, not left unprotected"
	STUB_RUNNING=true STUB_NO_CHAIN=1 run_copy "$bcopy"
	[[ $rc == 0 && $(idx 'docker stop gh-runner*') != -1 && $(idx 'docker start*') == -1 ]] || bad "a running container was left running without the chain (rc $rc)"
	unset STUB_NO_CHAIN

	t AC-021 "a failed stop or an unanswered docker keeps the rules and says the container may still run"
	absent
	export STUB_RULES=1 STUB_MISSING="$fw_c"
	export STUB_CONTAINER=1
	STUB_STOP_FAIL=1 run_copy "$bcopy"
	[[ $rc == 0 && $(idx 'iptables* -F *') == -1 && $(idx 'docker start*') == -1 ]] || bad "flushed or started past a failed stop (rc $rc)"
	[[ $out == *'not confirmed stopped, the rules are left as they are'* && $out == *'not confirmed stopped'* && $out != *'left stopped'* ]] || bad "wrong lines: $out"
	STUB_PS_FAIL=1 run_copy "$bcopy"
	[[ $(idx 'iptables* -F *') == -1 ]] || bad "an unanswered docker ps was read as stopped"
	[[ $(idx 'iptables -w -t mangle -C FORWARD -i docker0 -o tailscale0 -j DROP') != -1 ]] || bad "boot.sh did not check the tailscale drop"
	STUB_LIST_FAIL=1 STUB_STOP_FAIL=1 run_copy "$bcopy"
	[[ $(idx 'iptables* -F *') == -1 ]] || bad "an unreadable rule listing was read as no rules"
	unset STUB_STOP_FAIL STUB_PS_FAIL STUB_RULES STUB_MISSING

	t AC-021 "a fresh boot installs the rules even when docker does not stop or answer: nothing to flush"
	for p in STUB_STOP_FAIL STUB_PS_FAIL; do
		absent
		export STUB_CONTAINER=1 "$p=1"
		run_copy "$bcopy"
		[[ $rc == 0 && $(idx 'iptables* -I DOCKER-USER 1 -j GHR_FW') != -1 && $out == *'rules added'* ]] || bad "$p: rules not installed on a fresh boot: $out"
		unset "$p"
	done

	t AC-021 "the tailscale drop is the first call, so a boot on which the chain never appears has it"
	boot_present
	STUB_NO_CHAIN=1 run_copy "$bcopy"
	a=$(idx 'iptables -w -t mangle -I FORWARD -i docker0 -o tailscale0 -j DROP')
	b=$(idx 'timeout 10 docker version*')
	((a >= 0 && b > a)) || bad "the drop must be in before the first wait for Docker (drop $a, wait $b)"
	unset STUB_NO_CHAIN

	t AC-021 "a rebuild takes the firewall lock first"
	absent
	boot_present
	run_copy "$bcopy"
	a=$(idx 'flock -w 120 8')
	b=$(idx 'iptables* -F *')
	((a >= 0 && b > a)) || bad "boot.sh flushed before taking the lock (lock $a, flush $b)"
	export STUB_RULES=1
	run_copy "$bcopy"
	[[ $(idx 'flock -w*') == -1 ]] || bad "boot.sh took the lock with the rules present"
	unset STUB_RULES

	t AC-021 "swap activated when the file exists and is not on; swappiness written 20; no network call"
	printf 'x' >"$swapf"
	printf '60\n' >"$swappf"
	run_copy "$bcopy"
	[[ $(idx "swapon*$swapf*") != -1 || $(idx "swapon $swapf") != -1 ]] || bad "the swap file was not activated"
	[[ $(<"$swappf") == 20 ]] || bad "swappiness not written"
	[[ $(idx 'docker pull*') == -1 && $(idx 'docker run*') == -1 ]] || bad "boot.sh pulled or created a container"
	[[ $btext != *'docker pull'* && $btext != *'docker run'* ]] || bad "boot.sh must not create or pull"
fi

if ((!fail)); then
	echo "ok vm-runner: runner.sh and boot.sh structure, stubbed runs, flags, firewall and boot order passed"
fi
exit "$fail"
