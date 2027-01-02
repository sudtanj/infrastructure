#!/usr/bin/bash
# Stub tests of scripts/opi/packetstream.sh, sent after earn-net.sh and honeygain.sh (specs/024-opi-packetstream,
# steps P4 and P5; AC-007, 008, 011 to 031, 034, 036, 038, 039, 048). The change machinery is honeygain.sh's and is
# covered in tests/opi-honeygain.sh; these cases cover what PacketStream adds or can break. The fake Pi and the fake
# job runner are read out of that file, so the two suites cannot drift apart. Bash builtins only.
# The real Docker, systemd and lock run is tests/integration/packetstream-apply.sh.
# Run: bash tests/opi-packetstream.sh
#
# INTERFACE packetstream.sh must provide, on top of the variables and hooks of plan.md "Parameterised"
#   io_mem_available             MemAvailable of /proc/meminfo, in kB
#   io_cgroup_peak PID           memory.peak of the container's cgroup, in bytes; non-zero when it cannot be read
#   io_ctr_names                 every container's name, one per line; non-zero when Docker does not answer
#   io_ctr_env NAME              .Config.Env, one per line
#   io_ctr_hostname NAME         .Config.Hostname
#   io_ctr_entrypoint NAME       .Config.Entrypoint, space separated
#   create_container             the CID reaches io_docker_create as the exported variable CID, named by "-e CID"
#   inputs                       OPI_IN_APP=packetstream, OPI_IN_PACKETSTREAM_CID, OPI_IN_PACKETSTREAM_DEVICE,
#                                OPI_IN_IMAGE
# earn-net.sh must provide
#   EARN_LOAD_LOCK               the lock file of earn_load, in EARN_VARS and in lock.sh
#   io_earn_flock                flock, with a bounded wait, on EARN_LOAD_LOCK and on an fd other than 9;
#                                the lock is free again when earn_load returns
set -uo pipefail
cd "${0%/*}/.." || exit 1
root=$PWD

earn=$root/scripts/opi/earn-net.sh
hg=$root/scripts/opi/honeygain.sh
ps=$root/scripts/opi/packetstream.sh
hgtest=$root/tests/opi-honeygain.sh
for x in "$earn" "$hg" "$ps"; do
	[[ -f $x ]] || { echo "FAIL opi-packetstream: ${x#"$root/"} does not exist yet (024 P4)"; exit 1; }
done
dir=${TMPDIR:-/tmp}
[[ -d $dir && -w $dir ]] || dir=$root
id=opips.$$
world=$dir/$id.world
log=$dir/$id.log
stubs=$dir/$id.stubs
outf=$dir/$id.out
trap 'command -v rm >/dev/null && rm -f "$dir/$id".*' EXIT
# the three files concatenated, as they arrive on the Pi; the Honeygain pair is the neighbour's script
hg_script=$dir/$id.hg
ps_script=$dir/$id.ps
printf '%s\n' "$(<"$earn")" "$(<"$hg")" >"$hg_script"
printf '%s\n' "$(<"$earn")" "$(<"$hg")" "$(<"$ps")" >"$ps_script"
script=$ps_script

fail=0
cur=""
t() { cur=$1; }
bad() {
	echo "FAIL opi-packetstream: $cur: $*"
	fail=1
}

# between FIRST LAST FILE: REPLY is the lines after the one that is FIRST, up to the one that is LAST
between() {
	local l on=
	REPLY=
	while IFS= read -r l; do
		if [[ -z $on ]]; then
			[[ $l != "$1" ]] || on=1
		elif [[ $l == "$2" ]]; then
			return 0
		else
			REPLY+=$l$'\n'
		fi
	done <"$3"
	return 1
}

# private addresses are built from fragments, as tests/public.sh does
net_name=earn-net net_bridge=br-earn net_cidr="10"".213.54.0/27"
old_name=packetstream-net old_bridge=br-pstream old_subnet="10"".213.53.40/29"
earn_dir=/var/lib/opi-earn

# --- the fake Pi of tests/opi-honeygain.sh, plus what PacketStream reads ---------------------------------
between "IFS= read -r -d '' body <<'EOF'" EOF "$hgtest" ||
	{ echo "FAIL opi-packetstream: the fake Pi was not found in tests/opi-honeygain.sh"; exit 1; }
body=$REPLY
IFS= read -r -d '' more <<'EOF' || true
eval "base_$(declare -f rec)"
rec() {
	base_rec "$@"
	# the CID is in one command's environment and in no other
	[[ $1 == io_docker_create || ! -v CID ]] || [[ ${CID@a} != *x* ]] || printf 'CIDENV|%s\n' "$1" >>"$LOG"
	# nor may it be inherited under the name it arrived with, or as the script's own variable
	local v
	for v in OPI_IN_PACKETSTREAM_CID cid; do
		[[ ! -v $v || ${!v@a} != *x* ]] || printf 'CIDENV|%s|%s\n' "$1" "$v" >>"$LOG"
	done
}
eval "base_$(declare -f io_docker_create)"
io_docker_create() {
	local a prev= name= host= env=
	load
	for a; do
		case $prev in
		--name) name=$a ;;
		--hostname) host=$a ;;
		-e) if [[ $a != *=* && -v $a && ${!a@a} == *x* ]]; then env+="$a=${!a}"$'\n'; else env+=$a$'\n'; fi ;;
		esac
		prev=$a
	done
	[[ -n ${W[c.$name.state]-} ]] || { W[c.$name.hostname]=$host W[c.$name.env]=$env W[c.$name.entry]=/usr/local/bin/psclient; save; }
	base_io_docker_create "$@"
}
eval "base_$(declare -f io_ctr_image)"
io_ctr_image() { rec io_ctr_image.fail "$@"; [[ ${W[imgfail]-} != "$1" ]] || return 1; base_io_ctr_image "$@"; }
# sync(1) without arguments cannot fail, so no sweep may make it: write_state would report a state that is on disk as unwritten
io_sync() { rec io_sync; }
io_mem_available() { rec io_mem_available; out "${W[memavail]-500000}"; }
io_cgroup_peak() { rec io_cgroup_peak "$@"; [[ -z ${W[nopeak]-} ]] && out "${W[peak]:-5242880}"; }
io_ctr_names() {
	rec io_ctr_names
	[[ -z ${W[psfail]-}${W[namesfail]-} ]] || return 1
	local k n
	for k in "${!W[@]}"; do
		[[ $k == c.*.state ]] || continue
		n=${k#c.}
		printf '%s\n' "${n%.state}"
	done
}
io_ctr_env() { rec io_ctr_env "$@"; has_ctr "$1" && printf 'PATH=/usr/bin\n%sPS_IS_DOCKER=true\n' "${W[c.$1.env]-}"; }
io_ctr_hostname() { rec io_ctr_hostname "$@"; ctr_field "$1" hostname; }
io_ctr_entrypoint() { rec io_ctr_entrypoint "$@"; ctr_field "$1" entry; }
EOF
printf '%s\n' "net_name=$net_name net_bridge=$net_bridge earn_dir=$earn_dir" "$body" "$more" >"$stubs"

# --- driving the script -----------------------------------------------------------------------------
# sentinels: nothing with these values may be printed; the CID is the longest form that is accepted
cid_value=CidSentinel
device=sentinel-base
host=sentinelhost
hex_a=$(printf 'a%.0s' {1..64})
repo=docker.io/sudtanj/packetstream
img=$repo:2.5.2@sha256:$hex_a
img_new=$repo:2.5.3@sha256:${hex_a//a/2}
img_legacy=sudtanj/packetstream:latest
dns1=94.140.14.15 dns2=94.140.15.16 dns_old=94.140.14.16
sd=/var/lib/packetstream-deploy
hg_sd=/var/lib/honeygain-deploy
u=/etc/systemd/system/opi-packetstream
old_unit=/etc/systemd/system/packetstream-dns-lock.service
old_script=/usr/local/sbin/packetstream-dns-lock
num='[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}'
grammar="^opi-packetstream: (preflight pass"
grammar+="|preflight fail (arch|tools|systemd|docker|cgroup|firewall-(base|fib|sets|ipopt|bridge)|disk|image|version|network|rollback-failed)"
grammar+="|preflight fail (memory|installer|legacy-psclient|legacy-conflict|lock-outdated)"
grammar+="|preflight fail input (PACKETSTREAM_CID|PACKETSTREAM_DEVICE|IMAGE)"
grammar+="|change (none|install|takeover|replace|repair)|note credentials-not-compared"
grammar+="|version (deployed|target) ($num|unknown)"
grammar+="|usage (none|memory-mib [0-9]{1,5} cpu-percent (unknown|[0-9]{1,3}\.[0-9]{2} over-seconds [0-9]{1,8})|peak-mib ([0-9]{1,5}|unknown))"
grammar+="|health (running|stopped|unknown) restarts ([0-9]{1,6}|unknown) oom (yes|no|unknown) lock (present|missing|unknown)"
grammar+="|(settle|start) exit ([0-9]{1,3}|unknown) oom (yes|no|unknown)"
grammar+="|state (idle|changing|awaiting-confirm|confirmed|rolled-back|rollback-failed)( change [0-9a-f]{16})?"
grammar+="|warn (settle-failed|lock-repaired|cleanup-incomplete|tailscale-pending|config-mismatch|watchtower-present))\$"
mutating='^(io_(write|br_netfilter\|load|earn_lock\|load|mkdir|rm|mv|cp|pull|rmi|docker_create|ctr_(stop|start|rm|rename|restart_set)|net_(create|rm)|nft_(load|delete)|iptables|old_lock)(\||$)|io_systemctl\|([^|]*\|)*(enable|disable|start|stop|restart|reload|daemon-reload)(\||$))'

declare -A W=() IN=()
rc=0 out="" calls="" all=""
source "$stubs"
WORLD=$world LOG=$log
: >"$log"

put() { load; W[$1]=$2; save; }
drop() { load; unset "W[$1]"; save; }
get() { load; printf '%s' "${W[$1]-}"; }
file() { load; [[ ! -v W[f:$1] ]] || fdata "$1"; }
inputs() { IN=([APP]=packetstream [PACKETSTREAM_CID]=$cid_value [PACKETSTREAM_DEVICE]=$device [IMAGE]=$img); }
base_world() {
	W=([arch]=aarch64 [hostname]=$host [free_docker]=5000 [free_lib]=5000 [now]=1000)
	: >"$world.units"
	! command -v rm >/dev/null || rm -f "$world".side.*
}
# ps_empty: nothing deployed
ps_empty() {
	base_world
	save
	inputs
}
# ps_old: what init-packetstream.sh of infrastructure-tools leaves behind
ps_old() {
	base_world
	W+=([c.packetstream.state]=running [c.packetstream.id]=old-container-id [c.packetstream.image]=$img_legacy
		[c.packetstream.restart]=unless-stopped [c.packetstream.net]=$old_name [c.packetstream.nets]=$old_name
		[c.packetstream.dns]="$dns1 $dns_old" [c.packetstream.started]=t0 [c.packetstream.hostname]="$device-abcdef"
		[c.packetstream.env]="CID=$cid_value"$'\n' [c.packetstream.entry]=/usr/local/bin/psclient
		["img:$img_legacy"]=1
		["net.$old_name.subnet"]=$old_subnet ["net.$old_name.bridge"]=$old_bridge ["net.$old_name.ipv6"]=false
		["net.$old_name.icc"]=true ["f:$old_script"]=old-lock-script ["f:$old_unit"]=old-lock-unit
		[enabled:packetstream-dns-lock.service]=1 [active:packetstream-dns-lock.service]=1)
	save
	inputs
}
# other NAME IMAGE [ENTRYPOINT]: someone else's container on Docker's default network
other() {
	load
	W[c.$1.state]=running W[c.$1.id]=other-id W[c.$1.image]=$2 W[c.$1.entry]=${3-/entry}
	W[c.$1.net]=bridge W[c.$1.nets]=bridge W[c.$1.restart]=unless-stopped
	save
}

# run MODE [ARG]: one process on the device. Sets rc, out and calls; all collects every output of a case.
run() {
	local mode=$1 k
	: >"$log"
	: >"$world.units"
	{ (
		unset CID
		# confirm, status and the units get no input, as in the workflow and the unit files
		case $mode in
		check) export OPI_IN_APP=packetstream OPI_IN_IMAGE=${IN[IMAGE]-} ;;
		apply) for k in "${!IN[@]}"; do export "OPI_IN_$k=${IN[$k]}"; done ;;
		esac
		export WORLD=$world LOG=$log SCRIPT=$script STUBS=$stubs PASSWORD_SENTINEL=$cid_value EMAIL_SENTINEL=$cid_value
		export FAIL_AT=${FAIL_AT-} FAIL_HOW=${FAIL_HOW-} FAIL_MODE=${FAIL_MODE-} MODE=$mode
		if [[ $mode == lock ]]; then
			file "$earn_dir/lock.sh" >"$world.locksh"
			PATH='' exec "$BASH" -c 'source "$1"; source "$2"; earn_lock load' _ "$world.locksh" "$stubs" 2>/dev/null
		else
			PATH='' exec "$BASH" -c 'source "$1"; source "$2"; shift 2; main "$@" </dev/null' _ "$script" "$stubs" "$@"
		fi
	) >"$outf" 2>&1; } 2>/dev/null
	rc=$?
	out=$(<"$outf")
	calls=$(<"$log")
	local units
	units=$(<"$world.units")
	all+=$out$'\n'$units$'\n'
	load
	check_invariants "$mode" "$out"$'\n'"$units"
}
# what must hold after every run, whatever the case is about
check_invariants() {
	local mode=$1 l g=$grammar
	[[ $script != "$hg_script" ]] || g=${g/opi-packetstream:/opi-honeygain:}
	while IFS= read -r l; do
		[[ -z $l || $l =~ $g ]] || bad "[$mode] line outside the output grammar: ${l:0:200}"
	done <<<"$2"
	[[ $calls != *NOTFOUND* ]] || bad "[$mode] a command outside io_*: $(grep_calls NOTFOUND)"
	[[ $calls != *"$cid_value"* ]] || bad "[$mode] the CID is on a command line: $(grep_calls "$cid_value")"
	[[ $2 != *"$cid_value"* ]] || bad "[$mode] the CID was printed"
	[[ $calls != *CIDENV* ]] || bad "[$mode] CID is exported to a command other than docker create: $(grep_calls CIDENV)"
	[[ -z ${W[twice]-} ]] || bad "[$mode] two containers of one app ran at once"
	[[ -z ${W[naked]-} ]] || bad "[$mode] a container was started with no lock loaded"
	[[ -z ${W[unsupervised]-} ]] || bad "[$mode] a container was started by something other than the supervisor"
	[[ -z ${W[bare_delete]-} ]] || bad "[$mode] the lock or its table was removed while an app container existed"
	[[ -z ${W[flock_in_unit]-} ]] || bad "[$mode] lock or supervise took the change flock"
	[[ -z ${W[pwfile]-} ]] || bad "[$mode] the CID was written to${W[pwfile]}"
}
check() { run check; }
apply() { run apply; }
confirm() { run confirm "${1-$(cid)}"; }
change() {
	put steps 0
	run change
	drop active:opi-packetstream-change.service
}
rollback() {
	put steps 0
	run rollback
}
cid() { local v; v=$(file "$sd/change/id"); printf '%s' "${v%$'\n'}"; }
state() { local v; v=$(file "$sd/change/state"); printf '%s' "${v%$'\n'}"; }
# tick N: the fake clock moves; systemd fires the armed timer.
tick() {
	load
	W[now]=$((W[now] + $1))
	local due=0
	[[ -z ${W[deadline]-} ]] || ((W[now] < W[deadline])) || due=1
	((due)) && unset 'W[deadline]' "W[active:opi-packetstream-rollback.timer]"
	save
	((due)) && rollback
	return 0
}
# boot: a power cut, then what Docker and systemd start, in the order of the units
boot() {
	load
	local k
	for k in "${!W[@]}"; do
		[[ $k != active:* && $k != deadline && $k != table && $k != pending && $k != [fm]:/run/* ]] || unset 'W[$k]'
	done
	for k in packetstream packetstream-previous packetstream-next; do
		[[ -n ${W[c.$k.state]-} ]] || continue
		if [[ ${W[c.$k.restart]} == @(always|unless-stopped) && ${W[c.$k.state]} != created ]]; then
			W[c.$k.state]=running
		else
			[[ ${W[c.$k.state]} != running ]] || W[c.$k.state]=exited
		fi
	done
	local en_lock=${W[enabled:opi-earn-lock.service]-} en_boot=${W[enabled:opi-packetstream-boot.service]-}
	local en_sup=${W[enabled:opi-packetstream.service]-}
	save
	[[ -z $en_lock ]] || run lock
	[[ -z $en_boot ]] || rollback
	[[ -z $en_sup ]] || {
		put max_ticks 1
		put ticks 0
		run supervise
		drop max_ticks
		[[ $rc != 99 ]] || put active:opi-packetstream.service 1
	}
}
grep_calls() {
	local l
	while IFS= read -r l; do [[ $l != *"$1"* ]] || printf '%s; ' "$l"; done <<<"$calls"
}
no_writes() {
	local l
	while IFS= read -r l; do
		[[ ! $l =~ $mutating ]] || { bad "changed the device: ${l:0:120}"; return; }
	done <<<"$calls"
}
says() {
	local app=opi-packetstream
	[[ $script != "$hg_script" ]] || app=opi-honeygain
	[[ $'\n'$out$'\n' == *$'\n'"$app: $1"$'\n'* ]] || bad "no line '$1'; exit $rc, output: ${out//$'\n'/ | }"
}
exits() { [[ $rc == "$1" ]] || bad "exit $rc, expected $1; output: ${out//$'\n'/ | }"; }
is_state() { [[ $(state) == "$1" ]] || bad "change/state should be '$1', is '$(state)'"; }
no_leak() {
	local v
	for v in "$cid_value" "$device" "$host" sentinel-other sentinel-intruder stderr-sentinel sentinel-hostile \
		"$old_subnet" abcdef; do
		[[ $all != *"$v"* ]] || bad "the output holds a sentinel: $v"
	done
	[[ ! $all =~ -[0-9a-f]{6}([^0-9a-f]|$) ]] || bad "the output holds a device suffix"
}
# no_cid_on_disk: run.sh, the change record, the units and the lock files, as the fake Pi holds them
no_cid_on_disk() {
	local k n=0
	load
	for k in "${!W[@]}"; do
		[[ $k == f:* ]] || continue
		((++n))
		[[ $(fdata "${k#f:}") != *"$cid_value"* ]] || bad "the CID is in ${k#f:}"
	done
	((n > 1)) || bad "only $n files on the fake Pi, so the CID check saw nothing"
}
count_running() {
	local k n=0
	load
	for k in packetstream packetstream-previous packetstream-next; do
		[[ ${W[c.$k.state]-} != running ]] || ((++n))
	done
	echo "$n"
}
deploy() {
	IN[IMAGE]=$1
	apply
	exits 0
	change
	exits 0
	confirm
	exits 0
}
old_is_back() { # the infrastructure-tools container, now locked and supervised
	load
	[[ ${W[c.packetstream.id]-} == old-container-id && ${W[c.packetstream.state]-} == running ]] ||
		bad "the old container does not run under its name"
	[[ ${W[c.packetstream.restart]-} == no ]] || bad "the restored container keeps restart ${W[c.packetstream.restart]-}"
	[[ ${W[c.packetstream.dns]-} == "$dns1 $dns_old" ]] || bad "its DNS pair changed"
	[[ -n ${W[table]-} ]] || bad "no lock table"
	[[ -n ${W[enabled:opi-packetstream.service]-} && -n ${W[active:opi-packetstream.service]-} ]] ||
		bad "the supervisor does not guard it"
	[[ ${W[c.packetstream.net]-} == "$old_name" && -n ${W[net.$old_name.subnet]-} ]] || bad "not on $old_name"
	[[ -z ${W[net.$net_name.subnet]-} ]] || bad "an empty $net_name is left"
	local mode
	mode=$(file "$sd/mode")
	[[ ${mode%$'\n'} == "restored $dns1 $dns_old" ]] || bad "mode is '$mode'"
	[[ -v W[f:$old_script] && -v W[f:$old_unit] ]] || bad "the old lock script or unit is gone"
	[[ -z ${W[c.packetstream-next.state]-}${W[c.packetstream-previous.state]-} ]] || bad "a second container is left"
}
own_is_back() { # OLD_ID OLD_IMAGE
	load
	[[ ${W[c.packetstream.id]-} == "$1" && ${W[c.packetstream.image]-} == "$2" && ${W[c.packetstream.state]-} == running ]] ||
		bad "the previous container does not run"
	[[ -n ${W[active:opi-packetstream.service]-} && -n ${W[table]-} ]] || bad "not supervised or not locked"
	[[ -z ${W[c.packetstream-next.state]-}${W[c.packetstream-previous.state]-} ]] || bad "a second container is left"
}
nothing_left() {
	load
	[[ -z ${W[c.packetstream.state]-}${W[c.packetstream-next.state]-}${W[c.packetstream-previous.state]-} ]] ||
		bad "a PacketStream container is left"
	[[ -z ${W[table]-} && -z ${W[net.$net_name.subnet]-} ]] || bad "the table or the network the change created is left"
	[[ -z ${W[enabled:opi-packetstream.service]-}${W[enabled:opi-earn-lock.service]-} ]] || bad "a unit stays enabled"
}

# --- check writes nothing (AC-011, AC-012) ----------------------------------------------------------
for pi in ps_empty ps_old; do
	t "check on $pi"
	all=""
	$pi
	check
	exits 0
	no_writes
	says 'preflight pass'
	says 'note credentials-not-compared'
	says 'version target 2.5.2'
	[[ $calls == *"io_manifest|$img"* && $calls != *io_pull* ]] || bad "check asks for the manifest and pulls nothing"
	if [[ $pi == ps_empty ]]; then
		says 'change install'
		says 'version deployed unknown'
		says 'usage none'
	else
		says 'change takeover'
		says 'usage memory-mib 21 cpu-percent 2.00 over-seconds 10'
		says 'usage peak-mib 5'
		says 'health running restarts 0 oom no lock missing'
	fi
	[[ -z $(state) ]] || bad "check left a change record"
	no_leak
done
t "peak memory that cannot be read is unknown"
ps_old
put nopeak 1
check
exits 0
says 'usage peak-mib unknown'

# --- inputs, validated again on the device (AC-013 to AC-015) ---------------------------------------
# validate: one process calls app_env and read_inputs for each value, so that hundreds cost one start
validate() { # VARIABLE VALUES_FILE
	PATH='' "$BASH" -c 'source "$1"; exec 3>/dev/null; io_hostname() { echo host; }
		LC_ALL=C mode=apply
		while IFS= read -r -d "" v; do
			OPI_IN_PACKETSTREAM_CID=Ab12 OPI_IN_PACKETSTREAM_DEVICE=dev
			printf -v "$2" %s "$v"
			app_env
			image=$3
			read_inputs >/dev/null && echo 0 || echo 1
		done <"$4"' _ "$ps_script" "$1" "$img" "$2" 2>&1
}
accepted() { # VARIABLE REGEX VALUE...
	local var=$1 re=$2 i want got
	local -a res
	shift 2
	printf '%s\0' "$@" >"$dir/$id.values"
	mapfile -t res <<<"$(validate "$var" "$dir/$id.values")"
	((${#res[@]} == $#)) || { bad "$var: ${#res[@]} answers for $# values: ${res[*]:0:3}"; return; }
	i=0
	for got; do
		want=1
		[[ ! ($got =~ $re || ($var == *DEVICE && -z $got)) ]] || want=0
		[[ ${res[i]} == "$want" ]] || bad "$var '${got//$'\n'/\\n}': got ${res[i]}, want $want (0 is accepted)"
		((++i))
	done
}
t "the CID is accepted if and only if it matches (random strings around the lengths 0, 1, 11 and 12)"
vals=('' a A 1 0 0abc a0 abcdefghijk abcdefghijkl 1234567890 'ab_cd' 'ab-cd' 'ab cd' 'abc ' ' abc' $'abc\n' $'ab\ncd'
	'abé' 'a;b' '$(id)' 'a.b' 'a/b' 'a=b' '*')
chars='aZ09_- .;$é'
RANDOM=4242
for len in 1 2 10 11 12 13; do
	for ((i = 0; i < 40; i++)); do
		v=
		for ((j = 0; j < len; j++)); do
			if ((RANDOM % 12)); then v+=${chars:$((RANDOM % 4)):1}; else v+=${chars:$((RANDOM % ${#chars})):1}; fi
		done
		vals+=("$v")
	done
done
accepted OPI_IN_PACKETSTREAM_CID '^[1-9A-Za-z][0-9A-Za-z]{0,10}$' "${vals[@]}"
t "a device name is 1 to 56 of the allowed characters, or empty"
d56=$(printf 'd%.0s' {1..56})
accepted OPI_IN_PACKETSTREAM_DEVICE '^[A-Za-z0-9._-]{1,56}$' '' d "$d56" "${d56}d" 'A_1.b-c' 'a b' 'a;b' 'a/b' 'é' $'a\n' '$(id)'
while IFS='|' read -r key value name; do
	t "apply refuses a bad $name before it looks at the device"
	all=""
	ps_empty
	IN[$key]=$value
	apply
	exits 10
	no_writes
	says "preflight fail input $name"
	no_leak
done <<'EOF'
PACKETSTREAM_CID||PACKETSTREAM_CID
PACKETSTREAM_CID|0CidSentine|PACKETSTREAM_CID
PACKETSTREAM_CID|CidSentinelX|PACKETSTREAM_CID
PACKETSTREAM_DEVICE|sentinel base|PACKETSTREAM_DEVICE
IMAGE|docker.io/sudtanj/honeygain:0.9.0|IMAGE
EOF
for v in "$host" "${d56}tail"; do
	t "an empty device name takes the host name (${#v} characters)"
	ps_empty
	put hostname "$v"
	IN[PACKETSTREAM_DEVICE]=
	apply
	exits 0
	[[ $(get c.packetstream-next.state)$(get c.packetstream.state) != '' ]] || bad "nothing was created"
	[[ $(get c.packetstream-next.hostname) =~ ^"${v:0:56}"-[0-9a-f]{6}$ ]] || bad "host name '$(get c.packetstream-next.hostname)'"
done

# --- preflight refusals (AC-016 to AC-018) ----------------------------------------------------------
# refused CODE: check and apply both end 10 with the line, and neither writes anything
refused() {
	local m
	for m in check apply; do
		$m
		exits 10
		says "preflight fail $1"
		no_writes
	done
	no_leak
}
while IFS='|' read -r key value code; do
	t "preflight: $key=$value is $code"
	all=""
	ps_empty
	put "$key" "$value"
	refused "$code"
done <<'EOF'
arch|x86_64|arch
missing:flock|1|tools
nosystemd|1|systemd
nodocker|1|docker
nocgroup|1|cgroup
nobr|1|firewall-bridge
free_docker|199|disk
free_lib|199|disk
route|tailscale0|network
psfail|1|docker
namesfail|1|docker
memavail|196607|memory
memavail||memory
memavail|plenty|memory
EOF
for v in free_docker=200 free_lib=200 memavail=196608; do
	t "preflight: $v passes"
	ps_empty
	put "${v%=*}" "${v#*=}"
	check
	exits 0
	says 'preflight pass'
done
t "little memory does not matter once a PacketStream container exists"
ps_old
put memavail 1000
check
exits 0
t "apply refuses an image whose version label differs from the resolved one"
ps_empty
put "imgver:$img" 2.5.1
apply
exits 10
says 'preflight fail version'
load
[[ -z ${W[c.packetstream.state]-}${W[c.packetstream-next.state]-} ]] || bad "a container was created"
t "apply refuses an image that cannot be pulled"
ps_empty
put noimage 1
apply
exits 10
says 'preflight fail image'
while IFS='|' read -r code name image entry; do
	t "$code: $name ($image)"
	all=""
	ps_empty
	other "$name" "$image" "$entry"
	refused "$code"
	[[ $(get "c.$name.state") == running ]] || bad "$name was touched"
done <<'EOF'
legacy-psclient|psclient|packetstream/psclient:latest|pslauncher
legacy-psclient|sentinel-other|docker.io/packetstream/psclient|pslauncher
legacy-psclient|packetstream|packetstream/psclient@sha256:aa|pslauncher
installer|sentinel-other|packetstream/bootstrap:1|/usr/local/bin/psbootstrap
legacy-conflict|packetstream|sudtanj/packetstream:latest|/usr/local/bin/psclient
EOF
t "a PacketStream image under another repository name is nobody's psclient"
ps_empty
other sentinel-other example/packetstream-psclient:1
check
exits 0
t "a psclient container on $old_name is not taken over"
ps_old
put c.packetstream.image packetstream/psclient:latest
refused legacy-psclient
t "an inspect that fails is a Docker fault, not an absent container"
ps_empty
other sentinel-other sentinel/app:1
put imgfail sentinel-other
refused docker
# by its name, by its image under another name, and from another registry with a digest
for v in watchtower=containrrr/watchtower:1.7.1 watchtower=sentinel/updater:1 \
	sentinel-other=ghcr.io/containrrr/watchtower sentinel-other="docker.io/containrrr/watchtower:latest@sha256:$hex_a"; do
	t "Watchtower (${v%%=*}, ${v#*=}) gets a warning and is left alone"
	all=""
	ps_empty
	other "${v%=*}" "${v#*=}"
	check
	exits 0
	says 'warn watchtower-present'
	says 'preflight pass'
	deploy "$img"
	[[ $(get "c.${v%%=*}.state") == running ]] || bad "watchtower was touched"
	[[ $(grep_calls 'io_ctr_stop') != *"|${v%%=*}"* ]] || bad "watchtower was stopped"
	no_leak
done

# --- the create arguments (AC-007, AC-008, AC-019, AC-031) ------------------------------------------
t "the create arguments are the planned ones"
all=""
ps_empty
apply
line=$(grep_calls 'io_docker_create|')
line="|${line%; }|"
for v in '--name|packetstream-next' '--restart|no' "--network|$net_name" "--dns|$dns1" "--dns|$dns2" \
	'--sysctl|net.ipv6.conf.all.disable_ipv6=1' '--read-only' \
	'--tmpfs|/tmp:rw,noexec,nosuid,nodev,size=8m' \
	'--tmpfs|/var/lib/packetstream:rw,noexec,nosuid,nodev,size=16m,uid=65532,gid=65532,mode=0700' \
	'--cpus|0.25' '--cpu-shares|256' '--memory|128m' '--memory-swap|128m' '--oom-score-adj|500' '--pids-limit|64' \
	'--cap-drop|ALL' '--security-opt|no-new-privileges' '--log-driver|json-file' '--log-opt|max-size=1m' \
	'--log-opt|max-file=1' '--label|com.centurylinklabs.watchtower.enable=false' "--label|opi-packetstream.spec=$img|1" \
	'-e|CID'; do
	[[ $line == *"|$v|"* ]] || bad "the create arguments lack $v"
done
[[ $line == *"|$img|" ]] || bad "the image is the last argument, with no command after it: ${line: -120}"
for v in '|-p|' '|--publish' '|-v|' '|--volume' '|--mount' '|--privileged' '|--cap-add' '|--env-file' '|--entrypoint' \
	'|--user' 'PROXY' 'proxy'; do
	[[ $line != *"$v"* ]] || bad "the create arguments must not hold $v"
done
[[ $(get c.packetstream-next.env) == "CID=$cid_value" ]] || bad "docker create did not get CID in its environment"
[[ $(get c.packetstream-next.hostname) =~ ^"$device"-[0-9a-f]{6}$ ]] || bad "host name '$(get c.packetstream-next.hostname)'"

# --- install, takeover, replace, repair, none (AC-019 to AC-021, AC-025, AC-027) --------------------
t "install, confirm, and a second apply changes nothing"
all=""
ps_empty
apply
says 'change install'
change
exits 0
is_state awaiting-confirm
[[ $calls == *'io_sleep|60'* ]] || bad "the settle window is 60 s: $(grep_calls io_sleep)"
confirm
is_state confirmed
[[ $(count_running) == 1 && $(get c.packetstream.restart) == no ]] || bad "no supervised container"
before=$(get c.packetstream.id)
apply
says 'change none'
[[ $(get c.packetstream.id) == "$before" && $calls != *io_docker_create* ]] || bad "a converged apply made a container"
check
says 'change none'
says 'health running restarts 0 oom no lock present'
no_cid_on_disk
no_leak
# want KIND KEY VALUE: what apply would do once the fake Pi differs in KEY
while IFS=';' read -r what key value kind; do
	t "a deployment with $what is a $kind"
	ps_empty
	deploy "$img"
	before=$(get c.packetstream.id)
	case $key in
	IN) IN[${value%=*}]=${value#*=} ;;
	*) put "$key" "$value" ;;
	esac
	apply
	exits 0
	says "change $kind"
	change
	confirm
	is_state confirmed
	[[ $(count_running) == 1 ]] || bad "$(count_running) running"
	# a repair creates a fresh container too (#63)
	[[ $(get c.packetstream.id) != "$before" ]] || bad "the container was kept"
done <<EOF
another CID;IN;PACKETSTREAM_CID=2other;replace
another device name;IN;PACKETSTREAM_DEVICE=sentinel-new;replace
a device name that is a prefix of the old one;IN;PACKETSTREAM_DEVICE=sentinel;replace
another image;IN;IMAGE=$img_new;replace
a host name without its suffix;c.packetstream.hostname;$device;replace
older limits;c.packetstream.spec;$img|0;replace
a restart policy;c.packetstream.restart;always;replace
our container on another network;c.packetstream.nets;bridge;replace
a changed unit file;f:$u.service;stale;repair
EOF
t "check does not compare the CID or the host suffix"
ps_empty
deploy "$img"
put c.packetstream.env 'CID=2other'
check
says 'change none'
t "a takeover keeps the old container until confirmed, then removes it and its lock"
all=""
ps_old
apply
says 'change takeover'
[[ $(get c.packetstream.state) == running ]] || bad "the old container was stopped before the change unit"
change
is_state awaiting-confirm
[[ $(get c.packetstream-previous.id) == old-container-id && $(get c.packetstream-previous.state) == exited &&
	$(get c.packetstream-previous.restart) == no ]] || bad "the old container is not kept, stopped, with restart off"
[[ $(count_running) == 1 && -n $(get "net.$old_name.subnet") && -n $(file "$old_script") ]] || bad "removed too early"
confirm
exits 0
is_state confirmed
load
[[ -z ${W[c.packetstream-previous.state]-}${W[net.$old_name.subnet]-} && ! -v W[f:$old_script] && ! -v W[f:$old_unit] ]] ||
	bad "the old deployment is left"
[[ $calls == *"|-s|$old_subnet|-j|PACKETSTREAM-DNS"* ]] || bad "the old chain is left: $(grep_calls io_iptables)"
no_cid_on_disk
no_leak

# --- the ways back (AC-022, 023, 026 to 029, 048) ---------------------------------------------------
for how in exit oom restart; do
	t "a new container that ends in '$how' within 60 s restores the takeover"
	ps_old
	put "badimg:$img" "$how"
	apply
	change
	is_state rolled-back
	old_is_back
done
t "a confirmation at 299 s keeps the change"
ps_old
apply
change
tick 299
confirm
exits 0
is_state confirmed
t "no confirmation by 301 s rolls the takeover back"
ps_old
apply
change
tick 301
is_state rolled-back
old_is_back
no_cid_on_disk
t "a rolled back first install leaves nothing"
ps_empty
apply
change
tick 301
is_state rolled-back
nothing_left
t "a rolled back replace restores the previous container and keeps a loading lock"
ps_empty
deploy "$img"
before=$(get c.packetstream.id)
IN[IMAGE]=$img_new
apply
change
put "f:$earn_dir/lock.nft" "$(file "$earn_dir/lock.nft")"$'\n# newer'
tick 301
is_state rolled-back
own_is_back "$before" "$img"
[[ $(file "$earn_dir/lock.nft") == *'# newer'* ]] || bad "the saved lock was put over a loading one"
t "a rollback that cannot start the supervisor is rollback-failed, with its data kept and nothing running"
ps_old
apply
change
put nounit:opi-packetstream.service 1
rollback
exits 12
is_state rollback-failed
[[ $(count_running) == 0 && -n $(file "$sd/change/prev") ]] || bad "$(count_running) running, or the saved data is gone"
drop nounit:opi-packetstream.service
apply
exits 10
says 'preflight fail rollback-failed'
t "a second run during a change is busy"
ps_old
put lock_busy 1
apply
exits 13
no_writes
for v in "$hg_sd/change/state" /var/lib/tailscale-docker/change/state; do
	t "a pending change in $v makes PacketStream busy"
	ps_empty
	put "f:$v" awaiting-confirm
	apply
	exits 13
	no_writes
done
t "command output full of names, addresses and workflow commands reaches neither the log nor a file"
all=""
ps_old
put hostile 1
check
apply
change
tick 301
is_state rolled-back
no_leak
no_cid_on_disk

# --- Honeygain beside it (AC-034, and lock-outdated) -------------------------------------------------
hg_apply() { # apply and confirm Honeygain on the same fake Pi
	local k
	script=$hg_script
	IN=([HONEYGAIN_EMAIL]=ci [HONEYGAIN_PASSWORD]=ci [IMAGE]=$hg_image)
	apply
	exits 0
	run change
	run confirm "$(sd=$hg_sd cid)"
	script=$ps_script
	inputs
}
hg_image=docker.io/sudtanj/honeygain:0.9.0@sha256:$hex_a
hg_snapshot() { printf '%s|%s' "$(get c.honeygain.id)" "$(get c.honeygain.state)"; }
t "a takeover and its rollback never touch a running Honeygain"
ps_old
hg_apply
snap=$(hg_snapshot)
[[ $snap == *'|running' ]] || bad "no Honeygain stand-in: $snap"
for v in apply change; do
	$v
	while IFS= read -r l; do
		[[ ! $l =~ $mutating || $l != *honeygain* ]] || bad "$v touched Honeygain: ${l:0:140}"
	done <<<"$calls"
done
tick 301
is_state rolled-back
while IFS= read -r l; do
	[[ ! $l =~ $mutating || $l != *honeygain* ]] || bad "the rollback touched Honeygain: ${l:0:140}"
done <<<"$calls"
[[ $calls == *io_ctr_* ]] || bad "the rollback made no container call, so the check saw nothing"
[[ $(hg_snapshot) == "$snap" && -n $(get "net.$net_name.subnet") && -n $(get table) ]] || bad "Honeygain changed"
script=$hg_script
IN=([IMAGE]=$hg_image)
check
says 'change none'
says 'health running restarts 0 oom no lock present'
script=$ps_script
t "a Honeygain deployed with another lock is lock-outdated"
ps_empty
hg_apply
r=$(file "$earn_dir/lock.nft")
put "f:$earn_dir/lock.nft" "${r//', "br-pstream"'/}"
refused lock-outdated
t "the same lock is no concern while Honeygain is stopped"
drop active:opi-honeygain.service
check
exits 0

# --- the session drops or the Pi loses power (AC-024) ------------------------------------------------
# The machinery is swept at every step in tests/opi-honeygain.sh; here the change unit of a takeover dies at each.
n=0
while ((n < 60)); do
	((n++))
	t "takeover: power lost at step $n of the change unit"
	ps_old
	apply
	FAIL_MODE=change FAIL_AT=$n FAIL_HOW=die
	put steps 0
	change
	unset FAIL_AT FAIL_HOW FAIL_MODE
	((${W[steps]:-0} >= n)) || break
	boot
	tick 301
	case $(state) in
	rolled-back) old_is_back ;;
	rollback-failed) [[ $(count_running) == 0 ]] || bad "rollback-failed with a container running" ;;
	*) bad "ended in state '$(state)'" ;;
	esac
	no_cid_on_disk
done
t "takeover: the sweep has a sane number of steps"
((n > 2 && n < 60)) || bad "$n"

# --- a step of apply or of the rollback fails, or the power goes (AC-024, AC-028) ---------------------
# Each ends rolled-back with the previous container, or rollback-failed with none running. An apply that
# stopped before it wrote a record leaves the previous container as it was.
sweep() { # PI HOW PHASE
	local n=0 before
	world=$dir/$id.world.$1.$2.$3 log=$dir/$id.log.$1.$2.$3 outf=$dir/$id.out.$1.$2.$3
	WORLD=$world LOG=$log
	: >"$log"
	while ((n < 80)); do
		((n++))
		t "$1: step $n of $3, $2"
		if [[ $1 == ps_old ]]; then
			ps_old
		else
			ps_empty
			deploy "$img"
			IN[IMAGE]=$img_new
		fi
		before=$(get c.packetstream.id)
		if [[ $3 == apply ]]; then
			FAIL_MODE=apply FAIL_AT=$n FAIL_HOW=$2
			put steps 0
			apply
		else
			apply
			change
			FAIL_MODE=rollback FAIL_AT=$n FAIL_HOW=$2
			rollback
		fi
		unset FAIL_AT FAIL_HOW FAIL_MODE
		((${W[steps]:-0} >= n)) || break
		[[ $2 != die ]] || boot
		tick 301
		case $(state) in
		rollback-failed) [[ $(count_running) == 0 ]] || bad "rollback-failed with $(count_running) running" ;;
		'' | confirmed | rolled-back)
			[[ $1 == ps_old || $(get c.packetstream.image) == "$img" ]] || bad "runs $(get c.packetstream.image)"
			[[ $(get c.packetstream.id) == "$before" && $(count_running) == 1 ]] ||
				bad "state '$(state)': the previous container does not run alone ($(count_running) running)"
			[[ -z $(get c.packetstream-next.state)$(get c.packetstream-previous.state) ]] || bad "a second container is left"
			;;
		*) bad "halfway: state '$(state)', $(count_running) running" ;;
		esac
		no_cid_on_disk
	done
	t "$1: $3 has a sane number of steps ($2)"
	((n > 2 && n < 80)) || bad "$n"
	exit "$fail"
}
pids=()
for combo in apply:die rollback:die rollback:skip; do
	for pi in ps_old ps_replace; do
		sweep "$pi" "${combo#*:}" "${combo%:*}" &
		pids+=($!)
	done
done
for p in "${pids[@]}"; do wait "$p" || fail=1; done
world=$dir/$id.world log=$dir/$id.log outf=$dir/$id.out
WORLD=$world LOG=$log

# --- run.sh as a unit starts it: empty environment, nounset ------------------------------------------
# unit_by_runsh ARGS...: the installed run.sh without its call of main, the fake device, then main ARGS
unit_by_runsh() {
	local r
	r=$(file "$sd/change/run.sh")
	printf '%s\n' "${r%main \"\$@\"*}" >"$dir/$id.runsh"
	: >"$log"
	: >"$world.units"
	(
		exec -c "$BASH" --noprofile --norc -c 'PATH=; WORLD=$3 LOG=$4 SCRIPT=$5 STUBS=$2 PASSWORD_SENTINEL=$6 EMAIL_SENTINEL=$6 MODE=$7
			export WORLD LOG SCRIPT STUBS PASSWORD_SENTINEL EMAIL_SENTINEL MODE
			source "$1"; source "$2"; shift 6; set -u; main "$@" </dev/null' \
			_ "$dir/$id.runsh" "$stubs" "$world" "$log" "$script" "$cid_value" "$@"
	) >"$outf" 2>&1
	rc=$?
	out=$(<"$outf")
	calls=$(<"$log")
	load
	check_invariants "$1" "$out"
}
for m in change rollback supervise; do
	t "run.sh $m with an empty environment and set -u"
	ps_old
	apply
	case $m in
	change)
		unit_by_runsh change
		exits 0
		is_state awaiting-confirm
		;;
	rollback)
		change
		unit_by_runsh rollback
		exits 11
		old_is_back
		;;
	supervise)
		change
		confirm
		put ticks 0
		put max_ticks 1
		unit_by_runsh supervise
		exits 99
		;;
	esac
done

# --- two supervisors reload the lock at once (P3 review) ---------------------------------------------
# The fake flock checks which file and fd are locked; packetstream-apply holds the real lock.
t "earn_load locks its own file, not fd 9, with a bounded wait, and releases it"
lf=$dir/$id.loadlock chg=$dir/$id.changelock
: >"$lf"
: >"$chg"
IFS= read -r -d '' probe <<'EOF' || true
source "$1"
EARN_LOAD_LOCK=$2 EARN_DIR=$3 EARN_LIST=$3/list
held_by() { local fd; for fd in {3..30}; do [[ ! /proc/self/fd/$fd -ef $EARN_LOAD_LOCK ]] || { echo "$fd"; return; }; done; }
timeout() { shift; "$@"; }
flock() {
	local fd=${*: -1} bounded=
	[[ " $* " != *' -w'* && " $* " != *' --timeout'* && " $* " != *' -n '* ]] || bounded=1
	echo "flock fd $fd bounded ${bounded:-no} file $([[ /proc/self/fd/$fd -ef $EARN_LOAD_LOCK ]] && echo own || echo other)" >&4
	[[ -z ${FLOCK_FAILS-} ]]
}
io_br_netfilter() { :; }
io_read() { echo rules; }
io_uplinks() { echo end0; }
io_nft_load() { echo "load held $(held_by)" >&4; }
io_nft_list() { echo table; }
put_file() { echo "put $1 held $(held_by)" >&4; }
exec 9>"$4" 4>&1
earn_load
echo "rc $?"
echo "after held $(held_by)"
echo kept >&9
EOF
printf '%s' "$probe" >"$dir/$id.probe"
for v in ok fail; do
	: >"$chg"
	got=$(FLOCK_FAILS=${v#ok} PATH='' "$BASH" "$dir/$id.probe" "$earn" "$lf" "$dir" "$chg" 2>&1)
	[[ $(<"$chg") == kept ]] || bad "fd 9 of the caller, which holds the change lock, was taken over"
	[[ $got =~ flock\ fd\ ([0-9]+)\ bounded\ 1\ file\ own && ${BASH_REMATCH[1]} != 9 ]] ||
		bad "no bounded flock of EARN_LOAD_LOCK on an fd of its own: ${got//$'\n'/ | }"
	[[ $got == *$'\nafter held '* && $got != *'after held '[0-9]* ]] || bad "the lock is still held: ${got//$'\n'/ | }"
	if [[ $v == ok ]]; then
		[[ $got == *'load held '[0-9]*'put '*"list held "[0-9]*$'\nrc 0'* ]] ||
			bad "the lock does not cover the load and the saved table: ${got//$'\n'/ | }"
	else
		[[ $got != *'load held'* && $got != *'put '* && $got == *'rc '[1-9]* ]] ||
			bad "without the lock nothing is loaded: ${got//$'\n'/ | }"
	fi
done
t "the installed lock.sh holds the lock it takes"
got=$(PATH='' "$BASH" -c 'source "$1"; earn_lock_script' _ "$earn" 2>&1)
[[ $got == *EARN_LOAD_LOCK=* && $got == *'io_earn_flock ()'* ]] || bad "lock.sh lacks EARN_LOAD_LOCK or io_earn_flock"

# --- the job blocks of .github/workflows/opi-packetstream.yml (024 P5; AC-014, 036, 038, 039) --------
# INTERFACE the workflow: that of opi-honeygain.yml (see tests/opi-honeygain.sh) with these differences
#   values    PACKETSTREAM_CID and PACKETSTREAM_DEVICE move into unexported variables and are unset before any
#             program starts. Both modes need the CID. A refused value is named by its key, before any connection.
#   inputs    digest (optional), through env: as OPI_DIGEST. Empty: sudtanj/packetstream:current. Else
#             sha256:<64 hex>, and that manifest of sudtanj/packetstream must answer with the same digest.
#   stdin     OPI_IN_APP=packetstream on check and apply, OPI_IN_IMAGE, the PacketStream values for apply only;
#             then earn-net.sh, honeygain.sh, packetstream.sh
golden=$root/tests/golden/opi-packetstream.yml
if [[ ! -f $golden ]]; then
	t job
	bad "tests/golden/opi-packetstream.yml does not exist yet (024 P5): no job case ran"
	exit 1
fi
# the fake runner, curl and dilu-ssh of tests/opi-honeygain.sh, under PacketStream's names
between 'golden=$root/tests/golden/opi-honeygain.yml' \
	'# the guard and the step that reaches the Pi; run only when the golden file exists' "$hgtest" ||
	{ echo "FAIL opi-packetstream: the fake runner was not found in tests/opi-honeygain.sh"; exit 1; }
harness=${REPLY//honeygain/packetstream}
eval "${harness//HONEYGAIN/PACKETSTREAM}"
IFS= read -r -d '' jmore <<'EOF' || true
leaks() {
	local e v
	e=$(export -p)
	for v in "$J_S1$J_S2" JobSentinel device-sentinel; do
		[[ $e != *"$v"* ]] || jl "SECRETENV $1 $v"
	done
	[[ ! -v PACKETSTREAM_CID && ! -v PACKETSTREAM_DEVICE ]] || jl "HGKEYLEFT $1"
}
argv() {
	local v
	for v in "$J_S1$J_S2" JobSentinel device-sentinel; do
		[[ $2 != *"$v"* ]] || jl "SECRETARGV $1 $v"
	done
}
EOF
printf '%s\n' "$jbody" "$jmore" >"$jstubs"
jcid=JobSentinel
eval "base_$(declare -f greset)"
greset() {
	base_greset
	GH[inputs.digest]=
}
eval "base_$(declare -f jreset)"
jreset() {
	base_jreset
	unset 'E[PACKETSTREAM_EMAIL]' 'E[PACKETSTREAM_PASSWORD]'
	E[PACKETSTREAM_CID]=$jcid
	F_REG_BODY=$(index 2.5.2)
}
printf '%s' "${SRUN[1]-}" >"$guardf"
printf '%s' "${SRUN[mstep]-}" >"$jobf"
pin_line=docker.io/sudtanj/packetstream:2.5.2@$rdig

t "job: the golden file has a guard step and one dilu-ssh step that sends the three scripts"
((mstep > 1)) || bad "no run: block after the first step calls dilu-ssh"
[[ ${SRUN[mstep]-} == *scripts/opi/earn-net.sh*scripts/opi/honeygain.sh*scripts/opi/packetstream.sh* ]] ||
	bad "the step must send earn-net.sh, honeygain.sh and packetstream.sh in that order"
guard() {
	local k
	step_env 1
	: >"$jlogf"
	(
		unset "${!GITHUB_@}" "${!OPI_@}"
		for k in "${!ME[@]}"; do export "$k=${ME[$k]}"; done
		export JLOG=$jlogf BASH_ENV=$jstubs
		PATH='' "$BASH" --noprofile --norc -euo pipefail "$guardf"
	) >"$outf" 2>&1
	jrc=$?
	jout=$(<"$outf")
}
t "job guard: an owner dispatch on main passes"
greset
guard
green
for v in github.ref=refs/heads/sentinel github.event_name=push github.actor=sentinelintruder \
	github.triggering_actor=sentinelintruder github.actor=; do
	t "job guard: $v fails"
	greset
	GH[${v%%=*}]=${v#*=}
	guard
	red
done

refused_key() { # KEY: red in both modes before any connection, naming the key
	local m
	for m in check apply; do
		jrun "$m"
		red
		nossh
		[[ $jout == *"$1"* ]] || bad "$m: the message must name $1: ${jout//$'\n'/ | }"
	done
}
for v in unset '' 0abc abcdefghijkl 'ab_c' 'ab-c' 'ab c' 'abé' $'abc\nOPI_BEGIN' '$(id)'; do
	t "job: CID '${v//$'\n'/\\n}' is refused"
	jreset
	if [[ $v == unset ]]; then unset 'E[PACKETSTREAM_CID]'; else E[PACKETSTREAM_CID]=$v; fi
	refused_key PACKETSTREAM_CID
done
d56=$(printf 'd%.0s' {1..56})
for v in "${d56}d" 'device-sentinel two' $'d\nOPI_BEGIN'; do
	t "job: device name '${v:0:20}' of ${#v} is refused"
	jreset
	E[PACKETSTREAM_DEVICE]=$v
	refused_key PACKETSTREAM_DEVICE
done
for v in a A1 abcdefghijk; do
	t "job: CID of ${#v} characters is sent to apply"
	jreset
	E[PACKETSTREAM_CID]=$v
	jrun apply
	green
	conn apply
	stdin_of "$REPLY"
	[[ $REPLY == *$'\n'"OPI_IN_PACKETSTREAM_CID=$v"$'\n'*OPI_BEGIN* ]] || bad "the CID was not sent"
done

# sent DIGEST: every check and apply connection carries the app name and this pin, and only apply the values
sent() {
	local m n all head
	each_conn
	all=$REPLY
	while read -r m n; do
		stdin_of "$n"
		head=${REPLY%%$'\nOPI_BEGIN\n'*}$'\n'
		[[ $m == apply ]] || { [[ $head != *OPI_IN_PACKETSTREAM_* && $head != *"$jcid"* && $head != *device-sentinel* ]] ||
			bad "$m got a PacketStream value"; }
		[[ $m == check || $m == apply ]] || continue
		[[ $head == *$'\nOPI_IN_APP=packetstream\n'* ]] || bad "$m: OPI_IN_APP=packetstream was not sent"
		[[ $head == *$'\n'"OPI_IN_IMAGE=docker.io/sudtanj/packetstream:2.5.2@$1"$'\n'* ]] ||
			bad "$m: OPI_IN_IMAGE is not the resolved pin"
	done <<<"$all"
}
for m in check apply; do
	t "job: $m with no digest resolves current once"
	jreset
	jrun "$m"
	green
	lines 'CURL manifest *'
	((REPLY == 1)) || bad "$REPLY manifest requests"
	lines 'CURL manifest https://registry-1.docker.io/v2/sudtanj/packetstream/manifests/current'
	((REPLY == 1)) || bad "the manifest read must be of current"
	[[ ${jlog%%'SSH '*} == *'CURL manifest '* ]] || bad "resolved after the first connection"
	sent "$rdig"
	t "job: $m with a digest reads that manifest alone"
	jreset
	GH[inputs.digest]=$rdig
	jrun "$m"
	green
	lines 'CURL manifest *'
	((REPLY == 1)) || bad "$REPLY manifest requests"
	lines "CURL manifest https://registry-1.docker.io/v2/sudtanj/packetstream/manifests/$rdig"
	((REPLY == 1)) || bad "the manifest read must be of the digest"
	sent "$rdig"
done
# unresolved WHAT: red before the Pi is contacted
unresolved() {
	jrun apply
	red
	nossh
	[[ $jout == *'opi-packetstream: '* ]] || bad "no message"
}
for v in "${rdig%?}" "${rdig}0" "sha256:${hex_a//a/A}" "sha512:${rdig#sha256:}" "${rdig#sha256:}" current latest \
	"$rdig " "$rdig"$'\nOPI_BEGIN' 'sha256:$(id)' "../$rdig"; do
	t "job: digest '${v//$'\n'/\\n}' is refused before any registry request"
	jreset
	GH[inputs.digest]=$v
	unresolved
	[[ $jlog != *'CURL manifest'* ]] || bad "the registry was asked for it"
done
while IFS='|' read -r what var val; do
	t "job: a given digest, but $what"
	jreset
	GH[inputs.digest]=$rdig
	printf -v "$var" '%s' "$val"
	unresolved
done <<EOF
the registry does not know it|F_REG_STATUS|404
the registry answers with another digest|F_REG_DIGEST|sha256:${hex_a//a/9}
there is no digest header|F_REG_DIGEST|
there is no version annotation|F_REG_BODY|{"schemaVersion":2,"manifests":[]}
EOF
t "job: current without an annotation is red"
jreset
F_REG_BODY='{"schemaVersion":2,"manifests":[]}'
unresolved

t "job: apply is confirmed over a new connection"
jreset
jrun apply
green
modes apply status confirm
jsays 'state confirmed'
t "job: a change that never settles ends red"
jreset
F_out_status="opi-packetstream: state changing change $jida"
jrun apply
red
[[ $seq != *confirm* ]] || bad "confirmed: $seq"
t "job: the PacketStream lines pass the log filter, and others do not"
jreset
want=('preflight fail memory' 'preflight fail installer' 'preflight fail legacy-psclient' 'preflight fail legacy-conflict'
	'preflight fail lock-outdated' 'preflight fail input PACKETSTREAM_CID' 'preflight fail input PACKETSTREAM_DEVICE'
	'warn watchtower-present' 'usage peak-mib 5' 'usage peak-mib unknown' 'settle exit 1 oom no' 'start exit unknown oom unknown')
F_out_check=
for v in "${want[@]}"; do F_out_check+="opi-packetstream: $v"$'\n'; done
F_out_check+="opi-packetstream: usage peak-mib sentinel"$'\nopi-packetstream: sentinel-junk\n'"$jip"$'\nopi-honeygain: preflight pass\n::add-mask::sentinel'
jrun check
green
for v in "${want[@]}"; do jsays "$v"; done
[[ $jout != *opi-honeygain* ]] || bad "a line outside the grammar got through"

# --- the job against the real scripts on the fake Pi -------------------------------------------------
# What the job sends runs on the fake Pi, so input names, OPI_IN_APP, output lines and exit codes have to agree.
IFS= read -r -d '' relay <<'EOF' || true
eval "canned_$(declare -f dilu-ssh)"
dilu-ssh() {
	local cmd= a prev= in= l head mode cid= rc=0 out
	for a; do
		[[ $prev != --command ]] || cmd=$a
		prev=$a
	done
	IFS= builtin read -r -d '' in || true
	printf '%s' "$in" | canned_dilu-ssh "$@" >/dev/null
	[[ $cmd =~ bash\ -s\ --\ ([a-z]+)(\ ([0-9a-f]{16}))? ]] || return 0
	mode=${BASH_REMATCH[1]} cid=${BASH_REMATCH[3]}
	head=${in%%$'\nOPI_BEGIN\n'*}
	printf '%s' "${in#*$'\nOPI_BEGIN\n'}" >"$JIO.sent"
	# systemd runs the change unit between the apply connection and the first status one
	[[ $mode != status ]] || pi change >/dev/null
	out=$(
		while IFS= builtin read -r l; do
			[[ $l != OPI_IN_*=* ]] || export "$l"
		done <<<"$head"
		pi "$mode" ${cid:+"$cid"}
	) || rc=$?
	printf '%s\n' "$out"
	return "$rc"
}
pi() {
	BASH_ENV= PASSWORD_SENTINEL=Job''Sentinel EMAIL_SENTINEL=Job''Sentinel WORLD=$PI_WORLD LOG=$PI_LOG SCRIPT=$JIO.sent \
		STUBS=$PI_STUBS MODE=$1 PATH='' \
		"$BASH" -c 'source "$1"; source "$2"; shift 2; main "$@" </dev/null' _ "$JIO.sent" "$PI_STUBS" "$@" 2>/dev/null
}
EOF
printf '%s\n' "$jbody" "$jmore" "$relay" >"$jstubs"
# the command and stream of check, run by the login shell of a machine that is not aarch64
IFS= read -r -d '' jsudo <<'EOF' || true
sudo() {
	while [[ $1 == -* ]]; do
		[[ $1 != -p ]] || shift
		shift
	done
	IFS= builtin read -r _
	command "$@"
}
EOF
printf '%s' "$jsudo" >"$dir/$id.jsudo"
pimg=docker.io/sudtanj/packetstream:2.5.2@$rdig
export PI_WORLD=$world PI_LOG=$log PI_STUBS=$stubs
pi_job() { # SETUP MODE
	jreset
	"$1"
	: >"$log"
	jrun "$2"
	load
	calls=$(<"$log")
	cid_value=$jcid
	check_invariants job ""
	cid_value=CidSentinel
}
t "job on the fake Pi: check of an old deployment changes nothing"
pi_job ps_old check
green
jsays 'preflight pass'
jsays 'change takeover'
jsays 'version target 2.5.2'
[[ -z $(state) && $(get c.packetstream.image) == "$img_legacy" ]] || bad "check changed the Pi"
t "job on the fake Pi: apply takes over, confirms, and the container gets what Bitwarden holds"
pi_job ps_old apply
green
modes apply status confirm
jsays 'change takeover'
jsays 'state confirmed'
is_state confirmed
[[ $(get c.packetstream.image) == "$pimg" ]] || bad "runs '$(get c.packetstream.image)'"
[[ $(get c.packetstream.env) == "CID=$jcid" ]] || bad "the container does not get the CID of Bitwarden"
[[ $(get c.packetstream.hostname) =~ ^device-sentinel-[0-9a-f]{6}$ ]] || bad "host name '$(get c.packetstream.hostname)'"
cid_value=$jcid no_cid_on_disk
t "job on the fake Pi: a first install is confirmed"
pi_job ps_empty apply
green
jsays 'change install'
is_state confirmed
t "job: the real stream of check, read by the remote command, runs PacketStream's main once"
jreset
jrun check
conn check
n=$REPLY
if ((n > 0)); then
	stdin_of "$n"
	cmd=
	IFS= read -r -d '' cmd <"$jio.cmd.$n" || true
	rout=$(printf '%s' "$REPLY" | BASH_ENV=$dir/$id.jsudo PATH=${BASH%/*} "$BASH" -c "$cmd" 2>&1)
	rrc=$?
	[[ $rrc == 10 && $rout == 'opi-packetstream: preflight fail arch' ]] || bad "exit $rrc: ${rout//$'\n'/ | }"
else
	bad "no check connection"
fi

# --- what the owner has to read (024 P5) -------------------------------------------------------------
t "the README says what the owner does"
readme=$(<"$root/README.md")
for v in opi-packetstream PACKETSTREAM_CID PACKETSTREAM_DEVICE init-packetstream 'docker rm -f psclient' \
	'days 1 and 7' 'docker update --restart unless-stopped packetstream' 'no network lock' \
	'opi-packetstream-boot' 'opi-packetstream-rollback.timer' '/var/lib/packetstream-deploy' 'digest' \
	'tests/golden/opi-packetstream.yml' 'tests/golden/packetstream.sh'; do
	[[ $readme == *"$v"* ]] || bad "README.md does not mention: $v"
done

((fail)) || echo "ok opi-packetstream: fake Pi and job scenarios passed"
exit "$fail"
