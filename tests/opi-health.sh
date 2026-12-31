#!/usr/bin/bash
# Checks scripts/opi/health.sh (specs/021-opi-tailnet-test, plan step 2): FR-008 to FR-010, FR-012 (kernel),
# AC-008, AC-011 and plan invariant 6, and the job block of plan step 4. A copy with /proc/ rewritten to flat scratch files runs the way the
# Pi runs it, on stdin of a child bash, with an empty PATH and device commands as functions from a BASH_ENV
# stub file. The real uname, df, docker and tailscale are live checks only.
set -uo pipefail
cd "${0%/*}/.." || exit 1

script=scripts/opi/health.sh
if [[ ! -f $script ]]; then
	echo "FAIL opi-health: $script does not exist yet (021 step 2)"
	exit 1
fi
dir=${TMPDIR:-/tmp}
[[ -d $dir && -w $dir ]] || dir=$PWD
id=opi.$$
log=$dir/$id.log
copy=$dir/$id.sh
envf=$dir/$id.stubs
outf=$dir/$id.out
trap 'command -v rm >/dev/null && rm -f "$dir/$id".*' EXIT

fail=0
cur=""
t() { cur=$1; }
bad() {
	echo "FAIL opi-health: $cur: $*"
	fail=1
}

# A stub reads stdin first: the script arrives on stdin, so a child that can read it would eat the script.
IFS= read -r -d '' stubs <<'EOF'
rec() {
	local x=
	IFS= read -r x && printf 'STDINLEAK %s\n' "$1" >>"$STUB_LOG"
	printf '%s\n' "$*" >>"$STUB_LOG"
}
command_not_found_handle() { printf 'NOTFOUND %s\n' "$*" >>"$STUB_LOG"; return 127; }
# answer NAME: prints $S_NAME and returns $RC_NAME; a failing command also complains on stderr.
answer() {
	local v=S_$1 rc=RC_$1
	[[ -z ${!v-} ]] || printf '%s\n' "${!v}"
	((${!rc:-0})) && echo "stderr-sentinel $1" >&2
	return "${!rc:-0}"
}
uname() { rec "uname $*"; [[ $* == "-s -r -m" ]] && answer uname; }
df() { rec "df $*"; answer df; }
timeout() { rec "timeout $*"; [[ $1 == -k ]] && shift 2; shift; "$@"; }
docker() {
	rec "docker $*"
	case "$*" in
	"ps -q") answer psq ;;
	"ps -aq")
		if [[ -n ${S_count-} ]]; then eval "printf 'c%.0s\\n' {1..$S_count}"; else answer psaq; fi
		;;
	"exec tailscale tailscale status --json --peers=false") answer tsc ;;
	*) return 1 ;;
	esac
}
tailscale() { rec "tailscale $*"; [[ $* == "status --json --peers=false" ]] && answer tsh; }
[[ -z ${STUB_MISSING-} ]] || unset -f $STUB_MISSING
EOF
printf '%s' "$stubs" >"$envf"

src=$(<"$script")
printf '%s\n' "${src//\/proc\//$dir/$id.proc-}" >"$copy"

json() { # state online
	printf '{\n  "Version": "1.80.0",\n  "BackendState": "%s",\n  "AuthURL": "https://login.example.test/a/sentinel",\n  "Self": {\n    "HostName": "sentinel-node",\n    "DNSName": "sentinel-node.example.test.",\n    "Online": %s\n  }\n}' "$1" "$2"
}
df_head='Filesystem     1024-blocks    Used Available Capacity Mounted on'
df_out() { printf '%s\n/dev/mmcblk0p1    30000000 9000000 %s %s /' "$df_head" "$1" "$2"; }

# reset: a healthy device. Each case changes what it needs before calling run.
reset() {
	unset "${!S_@}" "${!RC_@}" STUB_MISSING
	S_uname='Linux 6.1.31-sun50iw9 aarch64'
	S_df=$(df_out 20480000 31%)
	S_psq=$'aaa111\nbbb222'
	S_psaq=$'aaa111\nbbb222\nccc333'
	S_tsh=$(json Running true)
	S_tsc=
	RC_tsc=1
	uptime='12345.67 54321.00'
	meminfo=$'MemTotal:        1024000 kB\nMemFree:          100000 kB\nMemAvailable:     512000 kB\nBuffers:           1000 kB'
}

names=(kernel uptime disk memory containers tailscale)
declare -A pat=(
	[kernel]='^Linux [0-9]+\.[0-9]+\.[0-9]+([-+][a-z0-9]{1,16}){0,3}\+? (aarch64|armv[0-9]+l|x86_64)$'
	[uptime]='^[0-9]{1,10}$'
	[disk]='^used [0-9]{1,3}% free [0-9]{1,9} MiB$'
	[memory]='^total [0-9]{1,9} MiB available [0-9]{1,9} MiB$'
	[containers]='^running [0-9]{1,5} total [0-9]{1,5}$'
	[tailscale]='^state (NoState|NeedsLogin|NeedsMachineAuth|Stopped|Starting|Running|InUseOtherUser) online (yes|no)$'
)
declare -A got=()
out=""
calls=""

# run: executes the copy, then checks what every run owes (invariant 6): exit 0 and exactly six field lines
# in table order, each matching its pattern or unavailable, at most 80 characters.
run() {
	local rc v i
	local -a lines=()
	: >"$log"
	rm_proc uptime "$uptime"
	rm_proc meminfo "$meminfo"
	(
		export STUB_LOG=$log BASH_ENV=$envf LANG=C.UTF-8 STUB_MISSING="${STUB_MISSING-}"
		for v in "${!S_@}" "${!RC_@}"; do export "$v"; done
		PATH='' "$BASH" -s <"$copy"
	) >"$outf" 2>&1
	rc=$?
	out=$(<"$outf")
	calls=$(<"$log")
	got=()
	((rc == 0)) || bad "exit $rc, expected 0; output: $out"
	mapfile -t lines <<<"$out"
	((${#lines[@]} == 6)) || bad "expected six lines, got ${#lines[@]}: $out"
	for ((i = 0; i < 6; i++)); do
		local k=${names[i]} p="opi-health: ${names[i]} "
		if [[ ${lines[i]-} != "$p"* ]]; then
			bad "line $((i + 1)) must be the $k field, got: ${lines[i]-}"
			continue
		fi
		v=${lines[i]#"$p"}
		got[$k]=$v
		[[ $v == unavailable || $v =~ ${pat[$k]} ]] && ((${#v} <= 80)) || bad "$k value breaks the contract: $v"
	done
	[[ $calls != *STDINLEAK* ]] || bad "a child command could read the script from stdin"
}
# rm_proc NAME CONTENT: writes a scratch /proc file; the content "-" stands for a missing file (dilu-runner
# has no rm, so it becomes a path that was never created).
rm_proc() {
	local f=$dir/$id.proc-$1
	if [[ $2 == - ]]; then
		repoint "$id.proc-$1" "$id.gone-$1"
	else
		repoint "$id.gone-$1" "$id.proc-$1"
		printf '%s\n' "$2" >"$f"
	fi
}
repoint() {
	local s
	s=$(<"$copy")
	printf '%s\n' "${s//"$1"/"$2"}" >"$copy"
}
is() { [[ ${got[$1]-} == "$2" ]] || bad "$1 should be '$2', got '${got[$1]-}'"; }
# only FIELD: that field is unavailable and every other one still has a value.
only() {
	local k
	for k in "${names[@]}"; do
		if [[ $k == "$1" ]]; then
			is "$k" unavailable
		else
			[[ ${got[$k]-} != unavailable ]] || bad "$k became unavailable too"
		fi
	done
}

t "all six present"
reset
run
is kernel 'Linux 6.1.31-sun50iw9 aarch64'
is uptime 12345
is disk 'used 31% free 20000 MiB'
is memory 'total 1000 MiB available 500 MiB'
is containers 'running 2 total 3'
is tailscale 'state Running online yes'

t "call log on a healthy device"
want=('uname -s -r -m' 'df -P -k /' 'timeout 10 docker ps -q' 'docker ps -q' 'timeout 10 docker ps -aq' 'docker ps -aq'
	'timeout 10 tailscale status --json --peers=false' 'tailscale status --json --peers=false')
for c in "${want[@]}"; do
	[[ $'\n'$calls$'\n' == *$'\n'"$c"$'\n'* ]] || bad "missing call: $c"
done

# AC-011: across healthy and degraded runs, only read commands, each docker and tailscale call under timeout 10.
allow_calls() {
	local c prev=""
	while IFS= read -r c; do
		case $c in
		'uname -s -r -m' | 'df -P -k /') ;;
		'timeout 10 docker ps -q' | 'timeout 10 docker ps -aq') ;;
		'timeout 10 docker exec tailscale tailscale status --json --peers=false') ;;
		'timeout 10 tailscale status --json --peers=false') ;;
		'docker ps -q' | 'docker ps -aq' | 'docker exec tailscale tailscale status --json --peers=false' | 'tailscale status --json --peers=false')
			[[ $prev == "timeout 10 $c" ]] || bad "call without timeout 10: $c"
			;;
		"NOTFOUND ${STUB_MISSING:-none}" | "NOTFOUND ${STUB_MISSING:-none} "*) ;;
		*) bad "call outside the allow list: $c" ;;
		esac
		prev=$c
	done <<<"$calls"
}
allow_calls

t "nothing from the device leaks"
[[ $out != *sentinel* ]] || bad "device text reached the output: $out"

t "kernel command fails"
reset
RC_uname=1
run
only kernel
t "kernel command missing"
reset
STUB_MISSING=uname
run
only kernel
allow_calls
for v in "" garbage 'Linux sentinel-node 6.1.31 #1 SMP aarch64 GNU/Linux' 'Darwin 23.1.0 arm64' 'Linux 6.1.31 riscv64' \
	'Linux 6.1 aarch64' $'Linux 6.1.31 aarch64\nsentinel' $'sentinel\nLinux 6.1.31 aarch64'; do
	t "kernel unexpected: $v"
	reset
	S_uname=$v
	run
	only kernel
done
for r in 6.1.31-sun50iw9 6.6.62-current-sunxi64 6.6.31+ 6.12.0 5.15.0-1-generic-abcdefgh12345678; do
	for a in aarch64 armv7l x86_64; do
		t "kernel release $r $a passes"
		reset
		S_uname="Linux $r $a"
		run
		is kernel "Linux $r $a"
	done
done

# 80 and 81 characters, both inside the pattern, so only the length separates them
pad=$(printf '1%.0s' {1..80})
for n in 80 81; do
	v="Linux 6.1.${pad:0:n-18} aarch64"
	t "kernel value of $n characters"
	((${#v} == n)) && [[ $v =~ ${pat[kernel]} ]] || bad "bad test: length ${#v}"
	reset
	S_uname=$v
	run
	if ((n == 80)); then is kernel "$v"; else only kernel; fi
done

# FR-012: nothing address-like or name-like fits the release suffix
lan=192
lan+=.168.1.5
mac=aa:bb:cc:dd:ee:ff
for r in "6.1.31-$lan" "6.1.31+$lan" "6.1.31-${lan//./-}" "6.1.31-$mac" "6.1.31-${mac//:/-}" 6.1.31-sentinel.lan \
	'6.1.31-sentinel node' '6.1.31 sentinel' 6.1.31-SENTINEL 6.1.31-a-b-c-d 6.1.31-abcdefgh123456789 6.1.31-h_st \
	$'6.1.31-h\xc3\xb6st' 6.1.31- 6.1.31++ ; do
	t "kernel release '$r' is refused"
	reset
	S_uname="Linux $r aarch64"
	run
	only kernel
done

for v in - "" sentinel 'sentinel 1.0' '.5 1' '-5.00 1' '12345678901.00 1'; do
	t "uptime unreadable: $v"
	reset
	uptime=$v
	run
	only uptime
done
t "uptime of ten digits"
reset
uptime='1234567890.99 1.00'
run
is uptime 1234567890

t "df fails"
reset
RC_df=1
run
only disk
t "df missing"
reset
STUB_MISSING=df
run
only disk
allow_calls
for v in "" "$df_head" sentinel "$df_head"$'\nsentinel' "$(df_out sentinel 31%)" "$(df_out 20480000 sentinel)" \
	"$(df_out 20480000 -)" "$(df_out - 31%)" "$(df_out 20480000 1000%)" "$(df_out 1024000000000 31%)"; do
	t "df unexpected: ${v##*$'\n'}"
	reset
	S_df=$v
	run
	only disk
done
t "a full disk is a value"
reset
S_df=$(df_out 0 100%)
run
is disk 'used 100% free 0 MiB'
t "free space of nine digits, rounded down"
reset
S_df=$(df_out 1023999999999 1%)
run
is disk 'used 1% free 999999999 MiB'

for v in - "" sentinel $'MemTotal: 1024000 kB' $'MemAvailable: 512000 kB' \
	$'MemTotal: sentinel kB\nMemAvailable: 512000 kB' $'MemTotal: 1024000 kB\nMemAvailable: sentinel kB' \
	$'MemTotal:\nMemAvailable:' $'MemTotal: 1024000000000 kB\nMemAvailable: 512000 kB'; do
	t "meminfo unexpected: $v"
	reset
	meminfo=$v
	run
	only memory
done
t "memory is rounded down"
reset
meminfo=$'MemTotal:        1025023 kB\nMemAvailable:       1023 kB'
run
is memory 'total 1000 MiB available 0 MiB'

t "no containers"
reset
S_psq=
S_psaq=
run
is containers 'running 0 total 0'
t "docker denied"
reset
RC_psq=1 RC_psaq=1 S_psq= S_psaq=
run
only containers
allow_calls
[[ $out != *sentinel* ]] || bad "docker's stderr reached the output: $out"
for v in psq psaq; do
	t "only $v fails"
	reset
	printf -v "RC_$v" 1
	run
	only containers
done
t "docker missing"
reset
STUB_MISSING=docker
run
only containers
is tailscale 'state Running online yes'
allow_calls

# the only docker output that can break the containers pattern is a count of more than five digits
for n in 99999 100000; do
	t "$n containers"
	reset
	S_psq= S_count=$n
	run
	if ((n == 99999)); then is containers "running 0 total 99999"; else only containers; fi
done

t "tailscale only in the container"
reset
STUB_MISSING=tailscale
S_tsc=$(json Running true)
RC_tsc=0
run
is tailscale 'state Running online yes'
allow_calls
t "host stopped, container running"
reset
S_tsh=$(json Stopped false)
S_tsc=$(json Running true)
RC_tsc=0
run
is tailscale 'state Running online yes'
allow_calls
t "host running: the container is not asked"
reset
S_tsc=$(json Stopped false)
RC_tsc=0
run
is tailscale 'state Running online yes'
[[ $calls != *'docker exec'* ]] || bad "stop at the first Running answer"
t "neither runs: the first answer is kept"
reset
S_tsh=$(json Stopped false)
S_tsc=$(json NeedsLogin false)
RC_tsc=0
run
is tailscale 'state Stopped online no'
t "host fails, container stopped"
reset
RC_tsh=1 S_tsh=
S_tsc=$(json Stopped false)
RC_tsc=0
run
is tailscale 'state Stopped online no'
t "compact JSON"
reset
S_tsh='{"BackendState":"Running","Self":{"Online":false}}'
run
is tailscale 'state Running online no'
for s in NoState NeedsLogin NeedsMachineAuth Starting InUseOtherUser; do
	t "tailscale state $s"
	reset
	S_tsh=$(json "$s" false)
	run
	is tailscale "state $s online no"
done
t "neither tailscale answers"
reset
RC_tsh=1 S_tsh=
run
only tailscale
allow_calls
t "no tailscale anywhere"
reset
STUB_MISSING='tailscale docker'
run
is tailscale unavailable
for v in sentinel '{}' '{"BackendState":"Running"}' '{"Self":{"Online":true}}' "$(json sentinel true)" \
	"$(json 'Running sentinel' true)" "$(json Running '"sentinel"')"; do
	t "tailscale unexpected: ${v//$'\n'/ }"
	reset
	S_tsh=$v
	run
	only tailscale
done

# invariant 6 over random device output; a fixed seed makes a failure repeat
RANDOM=21
atoms=(Linux 6.1.31 aarch64 ' ' $'\n' - + . % / : '"' '{' '}' 'BackendState' 'Running' 'Online' true 0 9 99999999999 kB
	'MemTotal:' 'MemAvailable:' x '*' '?' '$(x)' '`x`' '\' 'a[0]')
junk() {
	local i n=$((RANDOM % 14))
	REPLY=
	for ((i = 0; i < n; i++)); do REPLY+=${atoms[RANDOM % ${#atoms[@]}]}; done
}
for ((i = 0; i < 40; i++)); do
	t "random device output $i"
	reset
	for v in S_uname S_df S_psq S_psaq S_tsh S_tsc uptime meminfo; do
		((RANDOM % 2)) || continue
		junk
		printf -v "$v" '%s' "$REPLY"
	done
	for v in RC_uname RC_df RC_psq RC_psaq RC_tsh RC_tsc; do printf -v "$v" '%s' $((RANDOM % 4 == 0)); done
	[[ $uptime != - ]] || uptime=x
	[[ $meminfo != - ]] || meminfo=x
	run
done

# --- the file itself --------------------------------------------------------------------------------
t "shape"
[[ ! -x $script ]] || bad "mode must be 644: the job sends the file on stdin"
mapfile -t L <<<"$src"
last=""
for l in "${L[@]}"; do [[ -z ${l//[[:space:]]/} ]] || last=$l; done
[[ $last == 'main </dev/null' ]] || bad "the last line must be: main </dev/null"
body=()
inside=0
for l in "${L[@]}"; do
	if [[ $l == 'main() {' ]]; then
		inside=1
		continue
	fi
	[[ $l == '}' ]] && inside=0
	[[ $l == '}' || $l == 'main </dev/null' || $l =~ ^[[:space:]]*(#.*)?$ ]] && continue
	if ((inside)); then
		body+=("${l#"${l%%[![:space:]]*}"}")
	else
		bad "only comments, main() and its call may sit at the top level: $l"
	fi
done
[[ ${body[0]-} == 'set -uo pipefail' && ${body[1]-} == 'LC_ALL=C' ]] ||
	bad "main must open with 'set -uo pipefail' and 'LC_ALL=C'"

t "a stream cut at any line runs nothing"
prefix=""
for ((i = 0; i < ${#L[@]} - 1; i++)); do
	prefix+=${L[i]}$'\n'
	[[ ${L[i]} != 'main </dev/null' ]] || break
	: >"$log"
	printf '%s' "$prefix" | STUB_LOG=$log BASH_ENV=$envf PATH='' "$BASH" -s >"$outf" 2>/dev/null
	[[ ! -s $log && ! -s $outf ]] || bad "cut after line $((i + 1)) still ran something"
done

t "static read-only"
re_sudo='(^|[^A-Za-z0-9_-])sudo($|[^A-Za-z0-9_-])'
re_redir='>>?[|]?[[:space:]]*([^=&>|[:space:];)]+)'
re_path='(^|[[:space:];&|(`])/(usr/)?(local/)?s?bin/'
re_dup='>&[[:space:]]*[^0-9[:space:]-]'
n=0
for l in "${L[@]}"; do
	((n++))
	[[ $l =~ ^[[:space:]]*# ]] && continue
	[[ $l =~ $re_sudo ]] && bad "line $n uses sudo"
	# a command named by path never reaches the stubs, so the call log cannot see it
	[[ $l =~ $re_path ]] && bad "line $n runs a command by path"
	[[ $l =~ $re_dup ]] && bad "line $n redirects with >& to a file"
	# arithmetic comparisons are not redirections
	while [[ $l =~ \(\([^()]*\)\) ]]; do l=${l/"${BASH_REMATCH[0]}"/}; done
	while [[ $l =~ $re_redir ]]; do
		[[ ${BASH_REMATCH[1]} == /dev/null ]] || bad "line $n redirects to ${BASH_REMATCH[1]}"
		l=${l#*"${BASH_REMATCH[0]}"}
	done
done

# --- the job block (plan step 4) --------------------------------------------------------------------
# The first run: block of the golden workflow, run the way the job runs it, from the repository root with an
# empty PATH and dilu-ssh as a function. It reads the golden copy so that deleting the workflow stays green.
golden=tests/golden/opi-health.yml
jobfile=$dir/$id.job
jstubs=$dir/$id.jstubs
stdinf=$dir/$id.stdin
mapfile -t G <"$golden" || exit 1

# run_block N: REPLY is the dedented text of the Nth "run: |" block of the golden file.
run_block() {
	local l n=0 take=0
	REPLY=
	for l in "${G[@]}"; do
		if [[ $l == '        run: |' ]]; then
			take=$((++n == $1))
		elif ((take)) && [[ -z $l || $l == '          '* ]]; then
			REPLY+=${l:10}$'\n'
		else
			take=0
		fi
	done
}
run_block 1
printf '%s' "$REPLY" >"$jobfile"

cat_stub='dilu-ssh() {
	local x=
	IFS= read -r -d "" x || true
	printf "%s" "$x" >"$STUB_STDIN"
	{
		echo CALL
		printf "arg %s\n" "$@"
		printf "pw %s\nkey %s\n" "${DILU_SSH_PASSWORD-}" "${DILU_SSH_HOST_KEY-}"
		[[ ${DILU_SSH_PASSWORD@a} == *x* && ${DILU_SSH_HOST_KEY@a} == *x* ]] || echo NOTEXPORTED
		[[ ! -v OPI_SSH_PASSWORD ]] || echo PASSWORDLEFT
	} >>"$STUB_LOG"
	[[ -z ${S_ssh-} ]] || printf "%s\n" "$S_ssh"
	[[ -z ${S_err-} ]] || printf "%s\n" "$S_err" >&2
	return "${RC_ssh:-0}"
}'
printf '%s\n' "$cat_stub" >"$jstubs"

net=100
ip=$net.101.102.103
user=pimarker
pass=password-marker
key='ssh-ed25519 AAAAkeymarker'
fields=('kernel Linux 6.1.31-sun50iw9 aarch64' 'uptime 12345' 'disk used 31% free 20000 MiB'
	'memory total 1000 MiB available 500 MiB' 'containers running 2 total 3' 'tailscale state Running online yes')
printf -v good 'opi-health: %s\n' "${fields[@]}"
good=${good%$'\n'}

declare -A E=()
jreset() {
	E=([OPI_TAILSCALE_IP]=$ip [OPI_SSH_USER]=$user [OPI_SSH_PASSWORD]=$pass [OPI_SSH_HOST_KEY]=$key)
	S_ssh=$good S_err= RC_ssh=0
}
# jrun: sets jrc, jout and jlog; every run may call dilu-ssh at most once, without the Bitwarden password name.
jrun() {
	local k
	: >"$log"
	: >"$stdinf"
	(
		unset ALL_PROXY all_proxy TAILSCALE_OAUTH_CLIENT_SECRET OPI_PROBE OPI_TAILSCALE_IP OPI_TS_IP OPI_SSH_USER \
			OPI_SSH_PASSWORD OPI_SSH_HOST_KEY OPI_SSH_PORT
		for k in "${!E[@]}"; do export "$k=${E[$k]}"; done
		export STUB_LOG=$log STUB_STDIN=$stdinf BASH_ENV=$jstubs S_ssh S_err RC_ssh
		PATH='' "$BASH" --noprofile --norc -euo pipefail "$jobfile"
	) >"$outf" 2>&1
	jrc=$?
	jout=$(<"$outf")
	jlog=$(<"$log")
	[[ ${jlog#*CALL} != *CALL* ]] || bad "dilu-ssh called more than once"
	[[ $jlog != *PASSWORDLEFT* ]] || bad "dilu-ssh saw OPI_SSH_PASSWORD"
	[[ $jlog != *NOTEXPORTED* ]] || bad "the DILU_SSH_* variables are not exported"
}
# expect RC OUTPUT: the whole console text, so anything extra (a value, device text) fails.
expect() {
	[[ $jrc == "$1" ]] || bad "exit $jrc, expected $1; output: $jout"
	[[ $jout == "$2" ]] || bad "output should be '$2', got '$jout'"
}
called() { [[ $'\n'$jlog$'\n' == *$'\n'"$1"$'\n'* ]] || bad "dilu-ssh call lacks: $1; got: $jlog"; }
nocall() { [[ -z $jlog ]] || bad "dilu-ssh was called: $jlog"; }
# refused MESSAGE: a failed check prints its one line, which names the variable only, and calls nothing.
refused() {
	jrun
	expect 1 "opi-health: $1"
	nocall
}

t "job: success"
jreset
jrun
expect 0 "$good"
# the whole call: an extra argument would put a value, the password at worst, in the process list
want_call=$'CALL\narg --host\narg '$ip$'\narg --port\narg 22\narg --user\narg '$user$'\narg --command\narg timeout -k 5 60 bash -s\npw '$pass$'\nkey '$key
[[ $jlog == "$want_call" ]] || bad "dilu-ssh call should be exactly '$want_call', got: $jlog"
IFS= read -r -d '' want_stdin <"$script"
sent=
IFS= read -r -d '' sent <"$stdinf"
[[ $sent == "$want_stdin" ]] || bad "stdin of dilu-ssh is not $script"

t "job: health.sh output passes unchanged"
reset
run
jreset
S_ssh=$out
jrun
expect 0 "$out"

t "job: the image did not join"
jreset
E[TAILSCALE_OAUTH_CLIENT_SECRET]=oauth-marker
refused "this image did not join the tailnet"
for v in ALL_PROXY all_proxy; do
	t "job: $v set"
	jreset
	E[$v]=socks5://proxy-marker:1055
	refused "ALL_PROXY is set; the join is not in TUN mode"
done

for rc in 124 200 201 202 203 205 206; do
	t "job: exit $rc with all six lines"
	jreset
	RC_ssh=$rc
	jrun
	expect 1 "$good"$'\n'"opi-health: dilu-ssh exited $rc"
	called CALL
done

for v in "$net.63.255.255" "$net.128.0.0" "101.64.0.1" "$net.064.0.1" "$net.64.00.1" "$net.64.0.256" "$net.64.256.0" \
	"$net.256.0.1" "$net.64.0" "$ip.1" " $ip" "$ip"$'\n' opi-host ""; do
	t "job: address '$v' refused"
	jreset
	E[OPI_TAILSCALE_IP]=$v
	refused "the Pi address is not a tailnet IPv4 address"
done
for v in "$net.64.0.0" "$net.127.255.255"; do
	t "job: address $v accepted"
	jreset
	E[OPI_TAILSCALE_IP]=$v
	jrun
	expect 0 "$good"
	called "arg $v"
done

long=$(printf 'a%.0s' {1..32})
for v in Pi 'pi user' -pi 1pi "${long}a" ""; do
	t "job: user '$v' refused"
	jreset
	E[OPI_SSH_USER]=$v
	refused "OPI_SSH_USER is not a plain user name"
done
for v in _pi "$long"; do
	t "job: user $v accepted"
	jreset
	E[OPI_SSH_USER]=$v
	jrun
	expect 0 "$good"
done

for v in 0 65536 022 -1 ssh '22 ' 100000; do
	t "job: port '$v' refused"
	jreset
	E[OPI_SSH_PORT]=$v
	refused "OPI_SSH_PORT is not a port number"
done
for v in 1 65535 ""; do
	t "job: port '$v'"
	jreset
	E[OPI_SSH_PORT]=$v
	jrun
	expect 0 "$good"
	called $'arg --port\narg '"${v:-22}"
done

ula=fd7a:115c:a1e0
nokey() {
	jreset
	unset 'E[OPI_SSH_HOST_KEY]'
	E[OPI_TAILSCALE_IP]=$1
}
for v in "$ip" "$net.64.0.0" "$net.127.255.255" "$net.100.99.255" "$net.100.101.0" "$ula::1" "$ula:ab12:4843:cd96:6265:6667"; do
	t "job: no host key, address $v accepted"
	nokey "$v"
	jrun
	expect 0 "$good"
	called "arg $v"
	called "key "
done
t "job: empty host key is no host key"
nokey "$ip"
E[OPI_SSH_HOST_KEY]=
jrun
expect 0 "$good"
called "key "
for v in "$net.63.255.255" "$net.128.0.0" "$net.100.100.0" "$net.100.100.100" "$net.100.100.255" "$lan" \
	"fd7a:115c:a1e1::1" "fe80::1" "$ula::1"$'\n' "$ula::g" opi-host ""; do
	t "job: no host key, address '$v' refused"
	nokey "$v"
	refused "OPI_SSH_HOST_KEY is unset and the Pi address is not a Tailscale address"
done
t "job: with a host key an IPv6 address is refused"
jreset
E[OPI_TAILSCALE_IP]=$ula::1
refused "the Pi address is not a tailnet IPv4 address"

# OPI_TS_IP wins over OPI_TAILSCALE_IP, which may be a MagicDNS name or a LAN IP
pinned=$net.104.105.106
for v in opi-host "$lan" "$ip"; do
	t "job: OPI_TS_IP wins over '$v'"
	jreset
	E[OPI_TAILSCALE_IP]=$v E[OPI_TS_IP]=$pinned
	jrun
	expect 0 "$good"
	[[ $jlog == "${want_call/"arg $ip"/"arg $pinned"}" ]] || bad "--host should be exactly OPI_TS_IP, got: $jlog"
	t "job: no host key, OPI_TS_IP wins over '$v'"
	nokey "$v"
	E[OPI_TS_IP]=$pinned
	jrun
	expect 0 "$good"
	called $'arg --host\narg '"$pinned"
done
t "job: empty OPI_TS_IP falls back"
jreset
E[OPI_TS_IP]=
jrun
expect 0 "$good"
called $'arg --host\narg '"$ip"
# a bad OPI_TS_IP fails the run; a good OPI_TAILSCALE_IP does not rescue it
for v in "$lan" opi-host; do
	t "job: OPI_TS_IP '$v' refused"
	jreset
	E[OPI_TS_IP]=$v
	refused "the Pi address is not a tailnet IPv4 address"
	t "job: no host key, OPI_TS_IP '$v' refused"
	nokey "$ip"
	E[OPI_TS_IP]=$v
	refused "OPI_SSH_HOST_KEY is unset and the Pi address is not a Tailscale address"
done

# without a pin, the service range and the IPv6 prefix are judged on OPI_TS_IP too
t "job: no host key, OPI_TS_IP in the service range refused"
nokey "$ip"
E[OPI_TS_IP]=$net.100.100.100
refused "OPI_SSH_HOST_KEY is unset and the Pi address is not a Tailscale address"
t "job: no host key, a LAN OPI_TS_IP is not rescued by an IPv6 fallback"
nokey "$ula::1"
E[OPI_TS_IP]=$lan
refused "OPI_SSH_HOST_KEY is unset and the Pi address is not a Tailscale address"
t "job: no host key, IPv6 OPI_TS_IP wins over a LAN IP"
nokey "$lan"
E[OPI_TS_IP]=$ula::1
jrun
expect 0 "$good"
called $'arg --host\narg '"$ula::1"

# the edges of fd7a:115c:a1e0::/48, and spellings dilu-ssh or the shell could read as something else
for v in "fd7a:115c:a1df:ffff::1" "fd7a:115c:a1e00::1" "$ula" "$ula:" "FD7A:115C:A1E0::1" "$ula::1%tailscale0" \
	"$ula::1/128" "[$ula::1]" " $ula::1" "$ula::1 " "::ffff:$ip" "101.64.0.1" "$net.064.0.1" "$net.64.0.256" "$ip"$'\n'; do
	t "job: no host key, address '$v' refused"
	nokey "$v"
	refused "OPI_SSH_HOST_KEY is unset and the Pi address is not a Tailscale address"
done
t "job: with a host key the service range is still accepted"
jreset
E[OPI_TAILSCALE_IP]=$net.100.100.100
jrun
expect 0 "$good"
called "key $key"
t "job: no host key, a proxy is still refused"
nokey "$ip"
E[ALL_PROXY]=socks5://proxy-marker:1055
refused "ALL_PROXY is set; the join is not in TUN mode"
t "job: no host key, the user is still checked"
nokey "$ip"
E[OPI_SSH_USER]=-pi
refused "OPI_SSH_USER is not a plain user name"
t "job: no host key, the port is still checked"
nokey "$ip"
E[OPI_SSH_PORT]=65536
refused "OPI_SSH_PORT is not a port number"

t "job: device text is dropped"
jreset
lan=192
lan+=.168.1.5
mail=someone
mail+=@example.test
S_ssh=$'Welcome to sentinel-node\n::add-mask::sentinel\n##[error]sentinel\n'"$lan $mail"$'\n''opi-health: hostname sentinel'$'\n'
S_ssh+="opi-health: uptime sentinel"$'\n'"opi-health: kernel Linux 6.1.${pad:0:63} aarch64"$'\n'
S_ssh+="$good"$'\n'"opi-health: kernel Linux 9.9.9 x86_64"$'\n'"opi-health: uptime 1 $mail"
S_err=$'stderr-sentinel\ndilu-ssh: remote exit 205'
jrun
expect 0 "$good"

# filler N: N lines of device noise
filler() {
	local i
	REPLY=
	for ((i = 0; i < $1; i++)); do REPLY+=$'noise\n'; done
}
missing=""
for f in "${fields[@]}"; do missing+="opi-health: missing ${f%% *}"$'\n'; done
missing=${missing%$'\n'}

t "job: a line over 120 characters is dropped"
jreset
printf -v big 'x%.0s' {1..200}
S_ssh="opi-health: uptime $big"$'\n'"$good"
jrun
expect 0 "$good"
t "job: the first 40 lines are read"
jreset
filler 34
S_ssh=$REPLY$good
jrun
expect 0 "$good"
t "job: line 41 is cut"
jreset
filler 35
S_ssh=$REPLY$good
jrun
expect 1 "${good%$'\n'*}"$'\n'"opi-health: missing tailscale"
printf -v big 'x%.0s' {1..100000}
for rc in 0 203; do
	t "job: output past 8192 characters is cut and exit $rc survives"
	jreset
	S_ssh=$big$'\n'$good RC_ssh=$rc
	jrun
	tail=
	((rc == 0)) || tail=$'\n'"opi-health: dilu-ssh exited $rc"
	expect 1 "$missing$tail"
	jreset
	S_ssh=$good$'\n'$big RC_ssh=$rc
	jrun
	expect $((rc != 0)) "$good$tail"
done

for i in "${!fields[@]}"; do
	k=${fields[i]%% *}
	t "job: $k missing"
	jreset
	S_ssh=${good/"opi-health: ${fields[i]}"/}
	jrun
	expect 1 "${good/"opi-health: ${fields[i]}"/"opi-health: missing $k"}"
	t "job: $k unavailable"
	jreset
	S_ssh=${good/"${fields[i]}"/"$k unavailable"}
	jrun
	case $k in
	containers | tailscale) expect 0 "$S_ssh" ;;
	*) expect 1 "${S_ssh/"$k unavailable"/"$k unavailable"$'\n'"opi-health: required $k unavailable"}" ;;
	esac
done

t "job: probe"
jreset
E[OPI_PROBE]=true
jrun
expect 0 "opi-health: probe, dilu-ssh exit 0"
called 'arg true'
t "job: probe keeps the status"
jreset
E[OPI_PROBE]=true RC_ssh=7
jrun
expect 7 "opi-health: probe, dilu-ssh exit 7"
t "job: probe false runs the script"
jreset
E[OPI_PROBE]=false
jrun
expect 0 "$good"
called 'arg timeout -k 5 60 bash -s'

err='dilu-ssh: error[tunnel]: could not connect'
t "job: a tool error line is printed on 203"
jreset
S_ssh= S_err=$err RC_ssh=203
jrun
expect 1 "$err"$'\n'"$missing"$'\n'"opi-health: dilu-ssh exited 203"
t "job: a tool error line with probe"
jreset
E[OPI_PROBE]=true S_ssh= S_err=$err RC_ssh=203
jrun
expect 203 "$err"$'\n'"opi-health: probe, dilu-ssh exit 203"
t "job: no tool error line outside 200 to 207"
jreset
S_ssh= S_err=$err RC_ssh=1
jrun
expect 1 "$missing"$'\n'"opi-health: dilu-ssh exited 1"
for v in 'dilu-ssh: error[tunnel]: sentinel.lan' 'dilu-ssh: error[tunnel]: "sentinel"' "dilu-ssh: error[tunnel]: $lan"; do
	t "job: tool error detail refused: $v"
	jreset
	S_ssh= S_err=$v RC_ssh=203
	jrun
	expect 1 "$missing"$'\n'"opi-health: dilu-ssh exited 203"
done
lost='dilu-ssh: error[lost]: connection lost after the command started; remote state unknown'
t "job: a 206 line with ';' is printed"
jreset
S_ssh= S_err=$lost RC_ssh=206
jrun
expect 1 "$lost"$'\n'"$missing"$'\n'"opi-health: dilu-ssh exited 206"
t "job: only the last tool error line is printed"
jreset
S_ssh='dilu-ssh: error[tunnel]: forged by the device' S_err=$lost RC_ssh=206
jrun
expect 1 "$lost"$'\n'"$missing"$'\n'"opi-health: dilu-ssh exited 206"
t "job: an unknown error class is refused"
jreset
S_ssh= S_err='dilu-ssh: error[x]: sentinel' RC_ssh=203
jrun
expect 1 "$missing"$'\n'"opi-health: dilu-ssh exited 203"

# AC-005: the messages dilu-ssh really prints for a wrong password or host key pass the filter, alone
for v in '201 auth password authentication refused' '202 hostkey the server host key does not match the pin'; do
	read -r rc class msg <<<"$v"
	t "job: exit $rc, $class"
	jreset
	S_ssh= S_err="dilu-ssh: error[$class]: $msg" RC_ssh=$rc
	jrun
	expect 1 "dilu-ssh: error[$class]: $msg"$'\n'"$missing"$'\n'"opi-health: dilu-ssh exited $rc"
	called CALL
done

# the two messages dilu-ssh added for a missing pin pass the filter too
for v in '200 usage DILU_SSH_HOST_KEY is not set and --host is not a Tailscale address via tailscale0' \
	'203 tunnel the connection to the host did not go through tailscale0'; do
	read -r rc class msg <<<"$v"
	t "job: no host key, exit $rc, $class"
	nokey "$ip"
	S_ssh= S_err="dilu-ssh: error[$class]: $msg" RC_ssh=$rc
	jrun
	expect 1 "dilu-ssh: error[$class]: $msg"$'\n'"$missing"$'\n'"opi-health: dilu-ssh exited $rc"
	called CALL
done

t "golden: the lines that guard the joined job"
for l in "    if: github.ref == 'refs/heads/main' && contains(fromJSON('[\"push\",\"schedule\",\"workflow_dispatch\"]'), github.event_name)" \
	'    timeout-minutes: 5' '      group: opi-health' '      cancel-in-progress: false' \
	'          BWS_ACCESS_TOKEN: ${{ secrets.BWS_ACCESS_TOKEN }}' '          DILU_TAILNET: "1"' \
	'          OPI_PROBE: ${{ inputs.probe }}' \
	'        shell: dilu-env bash --noprofile --norc -euo pipefail {0}' \
	'          DILU_KEYS: "TAILSCALE_OAUTH_CLIENT_SECRET OPI_TAILSCALE_IP OPI_TS_IP? OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_HOST_KEY? OPI_SSH_PORT?"'; do
	found=0
	for g in "${G[@]}"; do [[ $g != "$l" ]] || found=1; done
	((found)) || bad "golden file lacks the line: $l"
done

t "golden: the cleanup step is the one from the dilu README"
# right after the joined step, and run even when that step is cancelled
text=$(<"$golden")
[[ $text == *$'\n          exit "$bad"\n      - name: End a cancelled join\n        if: always()\n        shell: bash --noprofile --norc {0}\n        run: |\n'* ]] ||
	bad "the cleanup step must follow the joined step, with if: always()"
IFS= read -r -d '' cleanup <<'CLEANUP'
n=0
for f in /proc/[0-9]*/cmdline; do
  mapfile -d '' a 2>/dev/null <"$f" || continue
  if [[ " ${a[*]} " == *"/dilu-env --dilu-run "* ]]; then p=${f%/cmdline}; kill -TERM "${p#/proc/}" && n=1; fi
done
if ((n)); then read -r -t 15 <> <(:) || true; fi
CLEANUP
run_block 2
[[ $REPLY == "$cleanup" ]] || bad "cleanup text differs: $REPLY"

t "one dilu-runner digest at every pin"
# the golden copy counts only while its workflow exists, so a rollback can re-pin and stay green
pins=(.github/workflows/*.yml README.md)
[[ ! -f .github/workflows/opi-health.yml ]] || pins+=("$golden")
re_pin='dilu-runner@sha256:([0-9a-f]*)'
first=
n=0
for f in "${pins[@]}"; do
	while IFS= read -r l || [[ -n $l ]]; do
		[[ $l =~ $re_pin ]] || continue
		d=${BASH_REMATCH[1]}
		((n++))
		((${#d} == 64)) || bad "$f: digest of ${#d} characters"
		first=${first:-$d}
		[[ $d == "$first" ]] || bad "$f pins $d, ${pins[0]} pins $first"
	done <"$f"
done
((n > 1)) || bad "found $n dilu-runner pins"

((fail)) || echo "ok opi-health: field lines, patterns and read-only calls of $script, job block of $golden"
exit "$fail"
