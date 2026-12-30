#!/usr/bin/bash
# Checks scripts/opi/health.sh (specs/021-opi-tailnet-test, plan step 2): FR-008 to FR-010, FR-012 (kernel),
# AC-008, AC-011 and plan invariant 6. A copy with /proc/ rewritten to flat scratch files runs the way the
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

((fail)) || echo "ok opi-health: field lines, patterns and read-only calls of $script"
exit "$fail"
