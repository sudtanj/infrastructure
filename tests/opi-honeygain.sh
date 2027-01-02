#!/usr/bin/bash
# Stub tests of scripts/opi/honeygain.sh on the shared network of scripts/opi/earn-net.sh (specs/023-opi-honeygain,
# step S3; AC-007 to 021, 026, 031, 032, 039 to 042).
# Bash builtins only: every device command is an io_* function, replaced here by a fake Pi kept in one file.
# The real network lock (AC-022 to 027, 036) is tests/integration/honeygain-apply.sh.
# Run: bash tests/opi-honeygain.sh
#
# INTERFACE the scripts must provide
#   files     scripts/opi/earn-net.sh then scripts/opi/honeygain.sh, mode 644, sent concatenated on stdin of
#             bash -s. earn-net.sh only defines things. honeygain.sh ends with
#             `if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]} == "$0" ]]; then main "$@" </dev/null; fi`
#   lock.sh   $EARN_DIR/lock.sh, generated from earn-net.sh: defines earn_lock load|members and ends with
#             `[[ ${BASH_SOURCE[0]} != "$0" ]] || earn_lock "$@"`. It holds all it needs; load reads lock.nft,
#             adds the uplinks, loads it and writes the table listing to /run/opi-earn.list.
#   main      check | apply | status | confirm CHANGE_ID, and for the units change | rollback | supervise
#   inputs    OPI_IN_HONEYGAIN_EMAIL, OPI_IN_HONEYGAIN_PASSWORD, OPI_IN_HONEYGAIN_DEVICE (apply only),
#             OPI_IN_IMAGE (check and apply). confirm, status and the units get no input.
#   globals   STATE_DIR=/var/lib/honeygain-deploy EARN_DIR=/var/lib/opi-earn UNIT_DIR=/etc/systemd/system
#             LOCK_FILE=/run/opi-tailscale.lock image_re confirm_secs=300
#   function  cpu_percent USAGE_USEC SECONDS prints the percentage of one core with two decimals
#   output and exit codes: plan.md "Script"
#
#   io_* (the only way to touch the device; non-zero on failure; values on stdout)
#     io_arch, io_hostname, io_have CMD, io_systemd, io_free_mb PATH (MB of 10^6 bytes)
#     io_docker_ok, io_docker_memlimit, io_docker_root
#     io_manifest IMAGE, io_pull IMAGE, io_image_version IMAGE (label org.opencontainers.image.version)
#     io_images (sudtanj/honeygain references, one per line), io_rmi IMAGE
#     io_docker_create ARGS...     docker create ARGS...
#     io_ctr_state NAME            running | exited | created; nothing when absent, 2 when Docker does not answer
#     io_net_list NAME             NAME when the network exists, nothing when absent, 2 when Docker does not answer
#     io_ctr_id NAME, io_ctr_image NAME, io_ctr_label NAME KEY, io_ctr_args NAME (.Args, one per line)
#     io_ctr_dns NAME              .HostConfig.Dns, space separated
#     io_ctr_netmode NAME, io_ctr_networks NAME (attached networks, one per line)
#     io_ctr_restart NAME          restart policy name; io_ctr_restart_set NAME POLICY
#     io_ctr_started NAME (StartedAt), io_ctr_oom NAME (true|false), io_ctr_pid NAME
#     io_ctr_start NAME, io_ctr_stop NAME, io_ctr_rm NAME, io_ctr_rename OLD NEW
#     io_ctr_wait NAME SECONDS     0 as soon as NAME is not running, 1 if it still runs after SECONDS. The
#                                  supervisor's only clock: it counts these waits, not SECONDS or date.
#     io_net_inspect NAME          lines "subnet X", "bridge Y", "ipv6 true|false", "icc true|false"; 1 if absent
#     io_net_members NAME          every attached container, stopped ones too, one per line
#     io_ctr_ports NAME, io_ctr_caps NAME (added capabilities; empty when none), io_ctr_privileged NAME
#     io_br_netfilter check|load   check changes nothing
#     io_earn_lock load|members    runs the installed $EARN_DIR/lock.sh
#     io_net_create ARGS..., io_net_rm NAME
#     io_nft_check (ruleset on stdin, nft -c), io_nft_load (ruleset on stdin, nft -f), io_nft_delete
#     io_nft_list                  the inet opi_earn table; 1 when absent, 2 when nft itself fails
#     io_route_dev ADDR (ip route get), io_uplinks (interfaces with a default route, one per line)
#     io_cpu_usage PID (usage_usec of the cgroup), io_cgroup_mem PID (bytes), io_proc_age PID (seconds)
#     io_iptables ARGS..., io_old_lock (runs the lock script of infrastructure-tools)
#     io_systemctl ARGS..., io_lock, io_random_hex (16 hex), io_sleep SECONDS
#     io_exists PATH, io_read PATH, io_write PATH MODE (stdin), io_mkdir PATH MODE, io_rm PATH...,
#     io_mv SRC DST, io_cp SRC DST, io_sync
set -uo pipefail
cd "${0%/*}/.." || exit 1
root=$PWD

script=$root/scripts/opi/honeygain.sh
earn=$root/scripts/opi/earn-net.sh
for x in "$earn" "$script"; do
	[[ -f $x ]] || { echo "FAIL opi-honeygain: ${x#"$root/"} does not exist yet (023 S3)"; exit 1; }
done
dir=${TMPDIR:-/tmp}
[[ -d $dir && -w $dir ]] || dir=$root
id=opihg.$$
world=$dir/$id.world
log=$dir/$id.log
stubs=$dir/$id.stubs
outf=$dir/$id.out
trap 'command -v rm >/dev/null && rm -f "$dir/$id".*' EXIT
# the two files concatenated, as they arrive on the Pi
printf '%s\n' "$(<"$earn")" "$(<"$script")" >"$dir/$id.both"
script=$dir/$id.both
# private addresses are built from fragments, as tests/public.sh does
# the network apply creates or joins; renaming it is a change to this line
net_name=earn-net net_bridge=br-earn net_cidr="10"".213.54.0/27"
# what infrastructure-tools left behind, whatever the script's network is called
old_name=honeygain-net old_bridge=br-honeygain old_subnet="10"".213.53.0/29"

fail=0
cur=""
t() { cur=$1; }
bad() {
	echo "FAIL opi-honeygain: $cur: $*"
	fail=1
}

# the fake Pi: W holds facts, containers (c.NAME.FIELD), units and files (f:PATH, m:PATH). Every stub reloads it,
# so calls made in subshells and in other processes (change unit, supervisor, rollback) see one machine.
IFS= read -r -d '' body <<'EOF'
# sourcing the world is most of the run time, so it is read again only when another process changed it
load() {
	local s
	s=$(<"$WORLD")
	[[ $s == "${seen_world-}" ]] || { seen_world=$s; eval "$s"; }
}
save() {
	local s
	s=$(declare -p W)
	seen_world="declare -gA ${s#declare -A }"
	printf '%s\n' "$seen_world" >"$WORLD"
}
rec() {
	local a s=$1
	for a in "${@:2}"; do s+="|${a//$'\n'/\\n}"; done
	printf '%s\n' "$s" >>"$LOG"
	load
}
# step NAME ARGS...: a call that changes the device. In the mode FAIL_MODE the FAIL_AT-th one fails (FAIL_HOW:
# skip the effect, do it and then fail, or kill the process, as power loss would).
step() {
	rec "$@"
	noise
	[[ $MODE == "${FAIL_MODE:-change}" && -n ${FAIL_AT-} ]] || return 0
	W[steps]=$((${W[steps]:-0} + 1))
	save
	((W[steps] == FAIL_AT)) || return 0
	case $FAIL_HOW in
	skip) return 1 ;;
	after) W[failafter]=1 ;;
	die) W[dieafter]=1 ;;
	esac
	save
}
done_step() {
	if [[ -n ${W[dieafter]-} ]]; then
		unset 'W[dieafter]'
		save
		kill -9 $$
	fi
	if [[ -n ${W[failafter]-} ]]; then
		unset 'W[failafter]'
		save
		return 1
	fi
	save
}
junk() {
	local p
	printf -v p '%05000d' 0
	printf '::add-mask::%s\n::error::%s\n\033[2J%s\n%s\nopi-honeygain: preflight pass %s\n' \
		sentinel-hostile sentinel-hostile sentinel-hostile "$p" sentinel-hostile
}
noise() { [[ -z ${W[hostile]-} ]] || junk >&2; }
out() {
	printf '%s\n' "$1"
	[[ -z ${W[hostile]-} ]] || junk >&2
}
seq_next() {
	W[seq]=$((${W[seq]:-0} + 1))
	save
}
has_ctr() { [[ -n ${W[c.$1.state]-} ]]; }
app_ctr() {
	local k
	for k in "${!W[@]}"; do [[ $k != c.*.state ]] || return 0; done
	return 1
}

io_arch() { rec io_arch; out "${W[arch]}"; }
io_hostname() { rec io_hostname; out "${W[hostname]}"; }
io_have() { rec io_have "$@"; [[ -z ${W[missing:$1]-} ]]; }
io_systemd() { rec io_systemd; [[ -z ${W[nosystemd]-} ]]; }
io_free_mb() { rec io_free_mb "$@"; if [[ $1 == /srv/docker* ]]; then out "${W[free_docker]}"; else out "${W[free_lib]}"; fi; }
io_docker_ok() { rec io_docker_ok; [[ -z ${W[nodocker]-} ]]; }
io_docker_memlimit() { rec io_docker_memlimit; [[ -z ${W[nocgroup]-} ]]; }
io_docker_root() { rec io_docker_root; out /srv/docker; }
io_manifest() { rec io_manifest "$@"; [[ -z ${W[noimage]-} ]]; }
io_pull() {
	step io_pull "$@" || return 1
	[[ -z ${W[noimage]-} ]] || return 1
	W[img:$1]=1
	done_step
}
io_image_version() {
	rec io_image_version "$@"
	local v=${W[imgver:$1]-}
	[[ -n $v ]] || { v=${1#*:}; v=${v%@*}; }
	[[ $v =~ ^[0-9]+\. ]] && out "$v"
}
io_images() {
	rec io_images
	local k
	for k in "${!W[@]}"; do [[ $k != img:* ]] || printf '%s\n' "${k#img:}"; done
}
io_rmi() {
	step io_rmi "$@" || return 1
	[[ -z ${W[normi]-} ]] || return 1
	unset "W[img:$1]"
	done_step
}
io_docker_create() {
	local a name= image= restart=no net= dns= spec= args= after=
	step io_docker_create "$@" || { echo "stderr-sentinel create" >&2; return 125; }
	while (($#)); do
		if [[ -n $after ]]; then args+=$1$'\n'; shift; continue; fi
		case $1 in
		--name) name=$2; shift ;;
		--restart) restart=$2; shift ;;
		--network) net=$2; shift ;;
		--dns) dns+=${dns:+ }$2; shift ;;
		--label) [[ $2 != opi-honeygain.spec=* ]] || spec=${2#*=}; shift ;;
		docker.io/sudtanj/honeygain:*) image=$1 after=1 ;;
		esac
		shift
	done
	[[ -n $name && -n $image && -z ${W[nocreate]-} ]] || return 125
	! has_ctr "$name" || return 125
	[[ $net != "$net_name" || -n ${W[net.$net.subnet]-} ]] || return 125
	seq_next
	printf -v a 'c%063d' "${W[seq]}"
	W[c.$name.state]=created W[c.$name.id]=$a W[c.$name.image]=$image W[c.$name.restart]=$restart
	W[c.$name.net]=$net W[c.$name.nets]=$net W[c.$name.dns]=$dns W[c.$name.spec]=$spec W[c.$name.args]=$args
	done_step
}
io_ctr_state() { rec io_ctr_state "$@"; [[ -z ${W[psfail]-} ]] || return 2; out "${W[c.$1.state]-}"; }
io_net_list() {
	rec io_net_list "$@"
	[[ -z ${W[netlsfail]-} ]] || return 2
	[[ -z ${W[net.$1.subnet]-} ]] || out "$1"
}
ctr_field() { has_ctr "$1" && out "${W[c.$1.$2]-}"; }
io_ctr_id() { rec io_ctr_id "$@"; [[ -z ${W[idfail]-} ]] || return 1; ctr_field "$1" id; }
io_ctr_image() { rec io_ctr_image "$@"; ctr_field "$1" image; }
io_ctr_label() {
	rec io_ctr_label "$@"
	has_ctr "$1" || return 1
	case $2 in
	opi-honeygain.spec) out "${W[c.$1.spec]-}" ;;
	honeygain.config) out "${W[c.$1.cfg]-}" ;;
	*) return 1 ;;
	esac
}
io_ctr_args() { rec io_ctr_args "$@"; has_ctr "$1" && printf '%s' "${W[c.$1.args]-}"; }
io_ctr_dns() { rec io_ctr_dns "$@"; [[ -z ${W[dnsfail]-} ]] || return 1; ctr_field "$1" dns; }
io_ctr_netmode() { rec io_ctr_netmode "$@"; ctr_field "$1" net; }
io_ctr_networks() { rec io_ctr_networks "$@"; has_ctr "$1" && printf '%s\n' ${W[c.$1.nets]-}; }
io_ctr_restart() { rec io_ctr_restart "$@"; ctr_field "$1" restart; }
io_ctr_started() { rec io_ctr_started "$@"; ctr_field "$1" started; }
io_ctr_oom() { rec io_ctr_oom "$@"; has_ctr "$1" && out "${W[c.$1.oom]:-false}"; }
io_ctr_pid() { rec io_ctr_pid "$@"; [[ ${W[c.$1.state]-} == running ]] && out 4242; }
io_ctr_restart_set() {
	step io_ctr_restart_set "$@" || return 1
	has_ctr "$1" || return 1
	W[c.$1.restart]=$2
	done_step
}
io_ctr_start() {
	step io_ctr_start "$@" || return 1
	has_ctr "$1" && [[ -z ${W[nostart]-} ]] || return 1
	local k n=0
	for k in honeygain honeygain-previous honeygain-next; do
		[[ $k != "$1" && ${W[c.$k.state]-} == running ]] && n=1
	done
	((n == 0)) || W[twice]=1
	[[ -n ${W[table]-} ]] || W[naked]=1
	[[ $MODE == supervise ]] || W[unsupervised]=1
	W[c.$1.state]=running W[c.$1.oom]=false
	seq_next
	W[c.$1.started]=t${W[seq]}
	# an image that does not stay up: exit, oom or restart, seen after the next sleep
	[[ -z ${W[badimg:${W[c.$1.image]}]-} ]] || W[pending]="$1 ${W[badimg:${W[c.$1.image]}]}"
	done_step
}
io_ctr_stop() {
	step io_ctr_stop "$@" || return 1
	[[ -z ${W[nostop]-} ]] && has_ctr "$1" || return 1
	W[c.$1.state]=exited
	done_step
}
io_ctr_rm() {
	step io_ctr_rm "$@" || return 1
	[[ -z ${W[norm]-} ]] || return 1
	local k
	for k in "${!W[@]}"; do [[ $k != c."$1".* ]] || unset 'W[$k]'; done
	done_step
}
io_ctr_rename() {
	step io_ctr_rename "$@" || return 1
	local k
	has_ctr "$1" && ! has_ctr "$2" || return 1
	for k in "${!W[@]}"; do
		[[ $k == c."$1".* ]] || continue
		W[c.$2.${k#c."$1".}]=${W[$k]}
		unset 'W[$k]'
	done
	done_step
}
# events: things that happen on the device while a process sleeps or waits
happen() {
	local name=${W[pending]-}
	if [[ -n $name ]]; then
		local how=${name#* }
		name=${name% *}
		unset 'W[pending]'
		case $how in
		exit) W[c.$name.state]=exited ;;
		oom) W[c.$name.state]=exited W[c.$name.oom]=true ;;
		restart) seq_next; W[c.$name.started]=t${W[seq]} ;;
		esac
	fi
	W[ticks]=$((${W[ticks]:-0} + 1))
	local ev=${W[ev:${W[ticks]}]-}
	if [[ -n $ev ]]; then
		unset "W[ev:${W[ticks]}]"
		case $ev in
		droptable) unset 'W[table]' ;;
		network) W[c.honeygain.nets]="$net_name bridge" ;;
		netmode) W[c.honeygain.net]=bridge W[c.honeygain.nets]=bridge ;;
		dns) W[c.honeygain.dns]=192.0.2.53 ;;
		ctrid) W[c.honeygain.id]=sentinel-other-id ;;
		bridge) W[net.$net_name.bridge]=br-other ;;
		ipv6) W[net.$net_name.ipv6]=true ;;
		icc) W[net.$net_name.icc]=true ;;
		member) W[net.$net_name.extra]=sentinel-intruder ;;
		port) W[c.honeygain.ports]=8080/tcp ;;
		cap) W[c.honeygain.caps]=NET_RAW ;;
		priv) W[c.honeygain.priv]=true ;;
		uplink) W[uplinks]="end0 wwan0" ;;
		tablechange) W[table]+=" tampered" ;;
		# another app's supervisor reloaded the lock: table and saved listing change together
		reload) W[table]+=" reloaded" W[f:/run/opi-earn.list]=${W[table]} ;;
		exit) W[c.honeygain.state]=exited ;;
		oom) W[c.honeygain.state]=exited W[c.honeygain.oom]=true ;;
		esac
	fi
	save
}
io_ctr_wait() {
	rec io_ctr_wait "$@"
	W[clock]=$((${W[clock]:-0} + $2))
	save
	[[ ${W[c.$1.state]-} == running ]] || return 0
	[[ -z ${ONESHOT-} ]] || exit 99
	happen
	((W[ticks] < ${W[max_ticks]:-40})) || exit 99
	[[ ${W[c.$1.state]-} == running ]] && return 1
	return 0
}
io_sleep() {
	rec io_sleep "$@"
	W[slept]=$((${W[slept]:-0} + ${1%.*}))
	happen
}
io_net_inspect() {
	rec io_net_inspect "$@"
	[[ -n ${W[net.$1.subnet]-} ]] || return 1
	printf 'subnet %s\nbridge %s\nipv6 %s\nicc %s\n' "${W[net.$1.subnet]}" "${W[net.$1.bridge]}" "${W[net.$1.ipv6]}" \
		"${W[net.$1.icc]}"
}
io_net_members() {
	rec io_net_members "$@"
	[[ ${W[memfail]-} != "$1" ]] || return 1
	[[ -n ${W[net.$1.subnet]-} ]] || return 1
	local k n
	for k in "${!W[@]}"; do
		[[ $k == c.*.nets && " ${W[$k]} " == *" $1 "* ]] || continue
		n=${k#c.}
		printf '%s\n' "${n%.nets}"
	done
	[[ -z ${W[net.$1.extra]-} ]] || printf '%s\n' "${W[net.$1.extra]}"
}
io_net_create() {
	step io_net_create "$@" || return 1
	local s= b= icc=true name=${*: -1}
	[[ -z ${W[net.$name.subnet]-} ]] || return 1
	while (($#)); do
		case $1 in
		--subnet) s=$2; shift ;;
		com.docker.network.bridge.name=*) b=${1#*=} ;;
		com.docker.network.bridge.enable_icc=false) icc=false ;;
		esac
		shift
	done
	W[net.$name.subnet]=$s W[net.$name.bridge]=$b W[net.$name.ipv6]=false W[net.$name.icc]=$icc
	done_step
}
io_net_rm() {
	step io_net_rm "$@" || return 1
	local k
	for k in "${!W[@]}"; do [[ $k != c.*.nets || " ${W[$k]} " != *" $1 "* ]] || return 1; done
	[[ -n ${W[net.$1.subnet]-} && -z ${W[net.$1.extra]-} ]] || return 1
	unset "W[net.$1.subnet]" "W[net.$1.bridge]" "W[net.$1.ipv6]" "W[net.$1.icc]"
	done_step
}
io_ctr_ports() { rec io_ctr_ports "$@"; ctr_field "$1" ports; }
io_ctr_caps() { rec io_ctr_caps "$@"; ctr_field "$1" caps; }
io_ctr_privileged() { rec io_ctr_privileged "$@"; has_ctr "$1" && out "${W[c.$1.priv]:-false}"; }
io_br_netfilter() {
	if [[ $1 == check ]]; then
		rec io_br_netfilter "$@"
		[[ -z ${W[nobr]-} ]]
		return
	fi
	step io_br_netfilter "$@" || return 1
	[[ -z ${W[nobr]-}${W[brfail]-} ]] || return 1
	done_step
}
# run_lock load|members: the installed lock.sh in a process of its own, with none of the test's copy of the scripts
# (its stderr is the journal of the unit, or /dev/null under main, never the CI log)
run_lock() {
	local rc
	[[ -v W[f:$earn_dir/lock.sh] ]] || return 1
	fdata "$earn_dir/lock.sh" >"$WORLD.locksh.$BASHPID"
	save
	PATH='' "$BASH" -c 'source "$1"; source "$2"; earn_lock "$3"' _ "$WORLD.locksh.$BASHPID" "$STUBS" "$1" >>"$WORLD.units" 2>/dev/null
	rc=$?
	load
	return "$rc"
}
io_earn_lock() { rec io_earn_lock "$@"; run_lock "$1"; }
io_nft_check() {
	local r
	r=$(</dev/stdin)
	rec io_nft_check
	[[ -z ${W[nft:base]-} ]] || return 1
	[[ -z ${W[nft:fib]-} || $r != *'fib '* ]] || return 1
	[[ -z ${W[nft:sets]-} || $r != *interval* ]] || return 1
	[[ -z ${W[nft:ipopt]-} || $r != *'ip option'* ]] || return 1
}
io_nft_load() {
	local r
	r=$(</dev/stdin)
	step io_nft_load || return 1
	[[ -z ${W[nftfail]-} && -n $r ]] || { echo "stderr-sentinel nft" >&2; return 1; }
	W[table]=$r
	done_step
}
io_nft_list() {
	rec io_nft_list
	[[ -z ${W[nftbroken]-} ]] || return 2
	[[ -n ${W[table]-} ]] && printf '%s\n' "${W[table]}"
}
io_nft_delete() {
	step io_nft_delete || return 1
	local k
	! app_ctr || W[bare_delete]=1
	unset 'W[table]'
	done_step
}
io_route_dev() { rec io_route_dev "$@"; out "${W[route]:-end0}"; }
io_uplinks() { rec io_uplinks; printf '%s\n' ${W[uplinks]-end0}; }
io_cpu_usage() { rec io_cpu_usage "$@"; [[ -z ${W[nocpu]-} ]] && out "${W[usage_usec]:-200000}"; }
io_cgroup_mem() { rec io_cgroup_mem "$@"; out "${W[mem_bytes]:-22020096}"; }
io_proc_age() { rec io_proc_age "$@"; out "${W[age]:-10}"; }
io_iptables() { step io_iptables "$@" || return 1; done_step; }
io_old_lock() { step io_old_lock || return 1; done_step; }

unit_path() { printf '/etc/systemd/system/%s' "$1"; }
# run_unit MODE: the process systemd would start for a unit, with no input in its environment
run_unit() {
	local mode=$1 rc
	save
	(
		unset ${!OPI_IN_@}
		MODE=$mode PATH='' exec "$BASH" -c 'source "$1"; source "$2"; shift 2; main "$@" </dev/null' _ "$SCRIPT" "$STUBS" "$mode"
	) >>"$WORLD.units" 2>&1
	rc=$?
	load
	return "$rc"
}
start_unit() {
	case $1 in
	opi-honeygain.service)
		[[ -n ${W[f:$(unit_path "$1")]-} ]] || return 1
		MODE=lock run_lock load || return 1
		local rc=0
		ONESHOT=1 run_unit supervise || rc=$?
		if ((rc == 99)) && [[ -z ${W[nostay]-} ]]; then W[active:$1]=1; else unset "W[active:$1]"; fi
		save
		return 0
		;;
	opi-earn-lock.service)
		[[ -n ${W[f:$(unit_path "$1")]-} ]] || return 1
		MODE=lock run_lock load || return 1
		;;
	opi-honeygain-rollback.timer)
		local u=${W[f:$(unit_path "$1")]-}
		[[ $u =~ OnActiveSec=([0-9]+) ]] || return 1
		W[deadline]=$((W[now] + BASH_REMATCH[1]))
		;;
	opi-honeygain-*) ;;
	*) return 0 ;;
	esac
	W[active:$1]=1
}
stop_unit() {
	unset "W[active:$1]"
	case $1 in
	opi-honeygain.service) ! has_ctr honeygain || W[c.honeygain.state]=exited ;;
	opi-honeygain-rollback.timer) unset 'W[deadline]' ;;
	esac
}
io_systemctl() {
	local verb= u units=() now= all="$*"
	for u; do
		case $u in
		--now) now=1 ;;
		-* | NRestarts) ;;
		*) if [[ -z $verb ]]; then verb=$u; else [[ $u == *.* ]] || u+=.service; units+=("$u"); fi ;;
		esac
	done
	case $verb in
	is-active | is-enabled)
		rec io_systemctl "$@"
		for u in "${units[@]}"; do
			if [[ $verb == is-active ]]; then [[ -n ${W[active:$u]-} ]]; else [[ -n ${W[enabled:$u]-} ]]; fi || return 3
		done
		return 0
		;;
	show)
		rec io_systemctl "$@"
		[[ $all != *NRestarts* ]] || out "${W[nrestarts]:-0}"
		return 0
		;;
	esac
	step io_systemctl "$@" || return 1
	[[ $verb != daemon-reload ]] || { done_step; return; }
	for u in "${units[@]}"; do
		[[ -z ${W[nounit:$u]-} ]] || { save; return 1; }
		case $verb in
		start | restart) start_unit "$u" || return 1 ;;
		stop) stop_unit "$u" ;;
		reload) MODE=lock run_lock load || return 1 ;;
		enable) W[enabled:$u]=1; [[ -z $now ]] || start_unit "$u" || return 1 ;;
		disable) unset "W[enabled:$u]"; [[ -z $now ]] || stop_unit "$u" ;;
		esac
	done
	done_step
}
io_lock() {
	rec io_lock
	[[ $MODE != @(lock|supervise) ]] || { W[flock_in_unit]=1; save; }
	[[ -z ${W[lock_busy]-} ]]
}
io_random_hex() {
	rec io_random_hex
	seq_next
	printf '%06x%010x\n' "$((W[seq] * 7919))" "${W[seq]}"
}
fdata() {
	local v=${W[f:$1]-}
	[[ $v != @side:* ]] || v=$(<"$WORLD.side.${v#@side:}")
	printf '%s' "$v"
}
io_exists() { rec io_exists "$@"; [[ -v W[f:$1] || -v W[d:$1] ]]; }
io_read() {
	rec io_read "$@"
	[[ -v W[f:$1] ]] || { echo "stderr-sentinel no file" >&2; return 1; }
	fdata "$1"
}
io_write() {
	local data
	data=$(</dev/stdin)
	step io_write "$@" || return 1
	[[ -z ${W[nowrite]-} ]] || return 1
	[[ $data != *"$PASSWORD_SENTINEL"* ]] || W[pwfile]+=" $1"
	[[ $data != *"$EMAIL_SENTINEL"* ]] || W[emailfile]+=" $1"
	# run.sh is large: kept beside the world, which every call reloads
	if ((${#data} > 4000)); then
		seq_next
		printf '%s' "$data" >"$WORLD.side.${W[seq]}"
		data=@side:${W[seq]}
	fi
	W[f:$1]=$data
	W[m:$1]=$2
	done_step
}
io_mkdir() { step io_mkdir "$@" || return 1; W[d:$1]=$2; done_step; }
io_rm() {
	step io_rm "$@" || return 1
	local p k
	for p; do
		[[ $p != -* ]] || continue
		[[ $p != @("$earn_dir"|"$earn_dir/lock.sh"|"$earn_dir/lock.nft"|*/opi-earn-lock.service) ]] || ! app_ctr ||
			W[bare_delete]=1
		for k in "${!W[@]}"; do
			[[ $k != [fmd]:"$p" && $k != [fmd]:"$p"/* ]] || unset 'W[$k]'
		done
	done
	done_step
}
io_cp() {
	step io_cp "$@" || return 1
	[[ -z ${W[cpfail]-} ]] || return 1
	[[ -v W[f:$1] ]] || return 1
	W[f:$2]=${W[f:$1]}
	W[m:$2]=${W[m:$1]-600}
	done_step
}
io_mv() {
	step io_mv "$@" || return 1
	[[ -v W[f:$1] ]] || return 1
	W[f:$2]=${W[f:$1]}
	W[m:$2]=${W[m:$1]-600}
	unset 'W[f:$1]' 'W[m:$1]'
	done_step
}
io_sync() { step io_sync || return 1; done_step; }
command_not_found_handle() {
	printf 'NOTFOUND|%s\n' "$*" >>"$LOG"
	return 127
}
EOF
earn_dir=/var/lib/opi-earn
printf '%s\n' "net_name=$net_name net_bridge=$net_bridge earn_dir=$earn_dir" "$body" >"$stubs"

# --- driving the script -----------------------------------------------------------------------------
# sentinels: nothing with these values may be printed
email=sentinel.account
email+=@example.invalid
password='sentinel pass;$(reboot) "q"'
device=sentinel-base
host=sentinelhost
hex_a=$(printf 'a%.0s' {1..64})
repo=docker.io/sudtanj/honeygain
img_old=$repo:0.8.0@sha256:${hex_a//a/1}
img=$repo:0.9.0@sha256:$hex_a
img_new=$repo:0.9.1@sha256:${hex_a//a/2}
img_legacy=sudtanj/honeygain:latest
other_subnet="10"".99.0.0/24"
dns1=94.140.14.15 dns2=94.140.15.16 dns_old=94.140.14.16
sd=/var/lib/honeygain-deploy
ts_state=/var/lib/tailscale-docker/change/state
u=/etc/systemd/system/opi-honeygain
timer=opi-honeygain-rollback.timer
old_unit=/etc/systemd/system/honeygain-dns-lock.service
old_script=/usr/local/sbin/honeygain-dns-lock
num='[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}'
grammar="^opi-honeygain: (preflight pass"
grammar+="|preflight fail (arch|tools|systemd|docker|cgroup|firewall-(base|fib|sets|ipopt|bridge)|disk|image|version|network|rollback-failed)"
grammar+="|preflight fail input (HONEYGAIN_EMAIL|HONEYGAIN_PASSWORD|HONEYGAIN_DEVICE|IMAGE)"
grammar+="|change (none|install|takeover|replace|repair)|note credentials-not-compared"
grammar+="|version (deployed|target) ($num|unknown)"
grammar+="|usage (none|memory-mib [0-9]{1,5} cpu-percent (unknown|[0-9]{1,3}\.[0-9]{2} over-seconds [0-9]{1,8}))"
grammar+="|health (running|stopped|unknown) restarts ([0-9]{1,6}|unknown) oom (yes|no|unknown) lock (present|missing|unknown)"
grammar+="|state (idle|changing|awaiting-confirm|confirmed|rolled-back|rollback-failed)( change [0-9a-f]{16})?"
grammar+="|warn (settle-failed|lock-repaired|cleanup-incomplete|tailscale-pending|config-mismatch))\$"

declare -A W=() IN=()
rc=0 out="" calls="" all=""
source "$stubs"
WORLD=$world LOG=$log
: >"$log"

put() { load; W[$1]=$2; save; }
drop() { load; unset "W[$1]"; save; }
get() { load; printf '%s' "${W[$1]-}"; }
file() { load; [[ ! -v W[f:$1] ]] || fdata "$1"; }
inputs() {
	IN=([HONEYGAIN_EMAIL]=$email [HONEYGAIN_PASSWORD]=$password [HONEYGAIN_DEVICE]=$device [IMAGE]=$img)
}
base_world() {
	W=([arch]=aarch64 [hostname]=$host [free_docker]=5000 [free_lib]=5000 [now]=1000)
	: >"$world.units"
	rm_side
}
rm_side() { ! command -v rm >/dev/null || rm -f "$world".side.*; }
# empty_pi: nothing deployed
empty_pi() {
	base_world
	save
	inputs
}
# old_pi: what init-honeygain.sh of infrastructure-tools leaves behind
old_pi() {
	base_world
	local args
	printf -v args '%s\n' -tou-accept -email "$email" -pass "$password" -device "$device-abcdef"
	W+=([c.honeygain.state]=running [c.honeygain.id]=old-container-id [c.honeygain.image]=$img_legacy
		[c.honeygain.restart]=unless-stopped [c.honeygain.net]=$old_name [c.honeygain.nets]=$old_name
		[c.honeygain.dns]="$dns1 $dns_old" [c.honeygain.cfg]=oldsum [c.honeygain.args]=$args
		[c.honeygain.started]=t0 ["img:$img_legacy"]=1 ["imgver:$img_legacy"]=0.8.0
		["net.$old_name.subnet"]=$old_subnet ["net.$old_name.bridge"]=$old_bridge ["net.$old_name.ipv6"]=false
		["net.$old_name.icc"]=true
		["f:$old_script"]=old-lock-script ["f:$old_unit"]=old-lock-unit [enabled:honeygain-dns-lock.service]=1
		[active:honeygain-dns-lock.service]=1)
	save
	inputs
}

# run MODE [ARG]: one process on the device. Sets rc, out and calls; all collects every output of a case.
run() {
	local mode=$1 k
	: >"$log"
	: >"$world.units"
	{ (
		# confirm, status and the units get no input, as in the workflow and the unit files
		case $mode in
		check) export OPI_IN_IMAGE=${IN[IMAGE]-} ;;
		apply) for k in "${!IN[@]}"; do export "OPI_IN_$k=${IN[$k]}"; done ;;
		esac
		export WORLD=$world LOG=$log SCRIPT=$script STUBS=$stubs PASSWORD_SENTINEL=$password EMAIL_SENTINEL=$email
		export FAIL_AT=${FAIL_AT-} FAIL_HOW=${FAIL_HOW-} FAIL_MODE=${FAIL_MODE-} MODE=$mode
		if [[ $mode == lock ]]; then
			# opi-earn-lock.service: the installed lock.sh and nothing else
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
	local mode=$1 l v
	while IFS= read -r l; do
		[[ -z $l || $l =~ $grammar ]] || bad "[$mode] line outside the output grammar: ${l:0:200}"
	done <<<"$2"
	[[ $calls != *NOTFOUND* ]] || bad "[$mode] a command outside io_*: $(grep_calls NOTFOUND)"
	while IFS= read -r l; do
		[[ $l == io_docker_create* ]] && continue
		[[ $l != *"$password"* && $l != *"$email"* ]] || bad "[$mode] a credential is an argument of ${l%%|*}"
		[[ $l != *honeygain-data* ]] || bad "[$mode] the state volume was touched: ${l:0:100}"
	done <<<"$calls"
	[[ -z ${W[twice]-} ]] || bad "[$mode] two Honeygain containers ran at once"
	[[ -z ${W[naked]-} ]] || bad "[$mode] a container was started with no lock loaded"
	[[ -z ${W[unsupervised]-} ]] || bad "[$mode] a container was started by something other than the supervisor"
	[[ -z ${W[bare_delete]-} ]] || bad "[$mode] the lock or its table was removed while an app container existed"
	[[ -z ${W[flock_in_unit]-} ]] || bad "[$mode] lock or supervise took the change flock"
	[[ -z ${W[pwfile]-} ]] || bad "[$mode] the password was written to${W[pwfile]}"
	[[ -z ${W[emailfile]-} ]] || bad "[$mode] the email was written to${W[emailfile]}"
}
check() { run check; }
apply() { run apply; }
status() { run status; }
confirm() { run confirm "${1-$(cid)}"; }
change() {
	put steps 0
	run change
	drop active:opi-honeygain-change.service
}
rollback() {
	put steps 0
	run rollback
}
lock_unit() { run lock; }
supervise() { run supervise; }
cid() { local v; v=$(file "$sd/change/id"); printf '%s' "${v%$'\n'}"; }
state() { local v; v=$(file "$sd/change/state"); printf '%s' "${v%$'\n'}"; }
# tick N: the fake clock moves; systemd fires the armed timer.
tick() {
	load
	W[now]=$((W[now] + $1))
	local due=0
	[[ -z ${W[deadline]-} ]] || ((W[now] < W[deadline])) || due=1
	((due)) && unset 'W[deadline]' "W[active:$timer]"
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
	for k in honeygain honeygain-previous honeygain-next; do
		[[ -n ${W[c.$k.state]-} ]] || continue
		if [[ ${W[c.$k.restart]} == @(always|unless-stopped) && ${W[c.$k.state]} != created ]]; then
			W[c.$k.state]=running
		else
			[[ ${W[c.$k.state]} != running ]] || W[c.$k.state]=exited
		fi
	done
	local en_lock=${W[enabled:opi-earn-lock.service]-} en_boot=${W[enabled:opi-honeygain-boot.service]-}
	local en_sup=${W[enabled:opi-honeygain.service]-}
	save
	[[ -z $en_lock ]] || lock_unit
	[[ -z $en_boot ]] || rollback
	[[ -z $en_sup ]] || {
		put max_ticks 1
		put ticks 0
		supervise
		drop max_ticks
		[[ $rc != 99 ]] || put active:opi-honeygain.service 1
	}
}
grep_calls() {
	local l
	while IFS= read -r l; do [[ $l != *$1* ]] || printf '%s; ' "$l"; done <<<"$calls"
}
# idx PATTERN: line number of the first call that matches the glob, 0 when none does
idx() {
	local l n=0
	while IFS= read -r l; do
		((n++))
		[[ $l != $1 ]] || { echo "$n"; return; }
	done <<<"$calls"
	echo 0
}
mutating='^(io_(write|br_netfilter\|load|earn_lock\|load|mkdir|rm|mv|cp|pull|rmi|docker_create|ctr_(stop|start|rm|rename|restart_set)|net_(create|rm)|nft_(load|delete)|iptables|old_lock)(\||$)|io_systemctl\|([^|]*\|)*(enable|disable|start|stop|restart|reload|daemon-reload)(\||$))'
no_writes() {
	local l
	while IFS= read -r l; do
		[[ ! $l =~ $mutating ]] || { bad "changed the device: ${l:0:120}"; return; }
	done <<<"$calls"
}
says() { [[ $'\n'$out$'\n' == *$'\n'"opi-honeygain: $1"$'\n'* ]] || bad "no line '$1'; exit $rc, output: ${out//$'\n'/ | }"; }
says_like() {
	local l
	while IFS= read -r l; do [[ $l =~ ^opi-honeygain:\ $1$ ]] && return; done <<<"$out"
	bad "no line like '$1'; exit $rc, output: ${out//$'\n'/ | }"
}
silent_on() { [[ $out != *"$1"* ]] || bad "output must not say '$1': ${out//$'\n'/ | }"; }
exits() { [[ $rc == "$1" ]] || bad "exit $rc, expected $1; output: ${out//$'\n'/ | }"; }
is_state() { [[ $(state) == "$1" ]] || bad "change/state should be '$1', is '$(state)'"; }
no_leak() {
	local v
	for v in "$email" "$password" sentinel-base "$host" sentinel-other sentinel-intruder stderr-sentinel \
		sentinel-hostile "$old_subnet" "$other_subnet" oldsum abcdef; do
		[[ $all != *"$v"* ]] || bad "the output holds a sentinel: $v"
	done
	[[ ! $all =~ -[0-9a-f]{6}([^0-9a-f]|$) ]] || bad "the output holds a device suffix"
}
running() { load; [[ ${W[c.$1.state]-} == running ]]; }
count_running() {
	local k n=0
	load
	for k in honeygain honeygain-previous honeygain-next; do
		[[ ${W[c.$k.state]-} != running ]] || ((++n))
	done
	echo "$n"
}
# arg_after FLAG: the value that follows FLAG in the args of the honeygain container
arg_after() {
	local l prev=
	load
	while IFS= read -r l; do
		[[ $prev != "$1" ]] || { printf '%s' "$l"; return; }
		prev=$l
	done <<<"${W[c.honeygain.args]-}"
}
# deploy IMAGE: a whole confirmed apply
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
	[[ ${W[c.honeygain.id]-} == old-container-id && ${W[c.honeygain.state]-} == running ]] ||
		bad "the old container does not run under its name"
	[[ ${W[c.honeygain.restart]-} == no ]] || bad "the restored container keeps restart ${W[c.honeygain.restart]-}"
	[[ ${W[c.honeygain.dns]-} == "$dns1 $dns_old" ]] || bad "its DNS pair changed"
	[[ -n ${W[table]-} ]] || bad "no lock table"
	[[ -n ${W[enabled:opi-honeygain.service]-} && -n ${W[active:opi-honeygain.service]-} ]] ||
		bad "the supervisor does not guard it"
	[[ -n ${W[enabled:opi-earn-lock.service]-} && -v W[f:$earn_dir/lock.sh] ]] || bad "the lock unit or lock.sh is gone"
	[[ ${W[c.honeygain.net]-} == "$old_name" && -n ${W[net.$old_name.subnet]-} ]] || bad "not on $old_name"
	[[ -z ${W[net.$net_name.subnet]-} ]] || bad "an empty $net_name is left"
	local mode
	mode=$(file "$sd/mode")
	[[ ${mode%$'\n'} == "restored $dns1 $dns_old" ]] || bad "mode is '$mode'"
	[[ -v W[f:$old_script] && -v W[f:$old_unit] ]] || bad "the old lock script or unit is gone"
	[[ -z ${W[c.honeygain-next.state]-}${W[c.honeygain-previous.state]-} ]] || bad "a second container is left"
}
own_is_back() { # OLD_ID OLD_IMAGE
	load
	[[ ${W[c.honeygain.id]-} == "$1" && ${W[c.honeygain.image]-} == "$2" && ${W[c.honeygain.state]-} == running ]] ||
		bad "the previous container does not run"
	[[ ${W[c.honeygain.restart]-} == no ]] || bad "restart policy ${W[c.honeygain.restart]-}"
	[[ ${W[c.honeygain.net]-} == "$net_name" && -n ${W[net.$net_name.subnet]-} ]] || bad "not on $net_name"
	[[ -n ${W[active:opi-honeygain.service]-} && -n ${W[table]-} ]] || bad "not supervised or not locked"
	[[ $(file "$sd/mode") == own* ]] || bad "mode is '$(file "$sd/mode")'"
	[[ -z ${W[c.honeygain-next.state]-}${W[c.honeygain-previous.state]-} ]] || bad "a second container is left"
}
nothing_left() {
	load
	[[ -z ${W[c.honeygain.state]-}${W[c.honeygain-next.state]-}${W[c.honeygain-previous.state]-} ]] ||
		bad "a Honeygain container is left"
	[[ -z ${W[table]-} ]] || bad "the table is left"
	[[ -z ${W[net.$net_name.subnet]-} ]] || bad "the network the change created is left"
	local k
	for k in "${!W[@]}"; do [[ $k != [fd]:"$earn_dir"* ]] || bad "${k#?:} is left"; done
	[[ -z ${W[enabled:opi-honeygain.service]-}${W[enabled:opi-earn-lock.service]-} ]] || bad "a unit stays enabled"
	[[ ! -v W[f:/etc/systemd/system/opi-earn-lock.service] ]] || bad "the lock unit file is left"
	[[ ! -v W[f:$u.service] ]] || bad "the supervisor unit file is left"
}

# --- check writes nothing (AC-007, AC-008) ----------------------------------------------------------
for pi in empty_pi old_pi; do
	t "check on $pi"
	all=""
	$pi
	check
	exits 0
	no_writes
	says 'preflight pass'
	says 'note credentials-not-compared'
	says 'version target 0.9.0'
	[[ $calls == *"io_manifest|$img"* ]] || bad "check must ask the registry for the image"
	[[ $calls != *io_pull* ]] || bad "check pulls"
	if [[ $pi == empty_pi ]]; then
		says 'change install'
		says 'version deployed unknown'
		says 'usage none'
	else
		says 'change takeover'
		says 'version deployed 0.8.0'
		says 'usage memory-mib 21 cpu-percent 2.00 over-seconds 10'
		says 'health running restarts 0 oom no lock missing'
	fi
	[[ -z $(state) ]] || bad "check left a change record"
	no_leak
done

# --- usage and CPU arithmetic (AC-008, SC-003) ------------------------------------------------------
cpu() { PATH='' "$BASH" -c 'source "$1"; cpu_percent "$2" "$3"' _ "$script" "$1" "$2" 2>&1; }
while IFS=' ' read -r usec secs want; do
	t "cpu_percent $usec over $secs s"
	got=$(cpu "$usec" "$secs")
	[[ $got == "$want" ]] || bad "got '$got', want '$want'"
done <<'EOF'
200000 10 2.00
0 10 0.00
1000000 1 100.00
250000 10 2.50
30000 600 0.00
1200000 600 0.20
12000000 600 2.00
2500000 10 25.00
51840000000 2592000 2.00
EOF
t "no cgroup v2 file prints unknown"
old_pi
put nocpu 1
check
says 'usage memory-mib 21 cpu-percent unknown'
t "the interval comes from the process age, not from a sample"
old_pi
put usage_usec 12000000
put age 600
check
says 'usage memory-mib 21 cpu-percent 2.00 over-seconds 600'
[[ $calls == *"io_cpu_usage|4242"* && $calls == *"io_proc_age|4242"* ]] || bad "cgroup and start time of the container's PID"
t "a stopped container has no usage"
old_pi
put c.honeygain.state exited
check
says 'usage none'
says_like 'health stopped restarts ([0-9]+|unknown) oom (yes|no) lock missing'

# --- health (AC-008) --------------------------------------------------------------------------------
t "health of a deployed container"
all=""
empty_pi
deploy "$img"
status
says 'health running restarts 0 oom no lock present'
t "health shows a lost table"
drop table
status
says 'health running restarts 0 oom no lock missing'
t "health when nft itself fails"
put nftbroken 1
status
says_like 'health running restarts 0 oom no lock unknown'
t "health when nothing can be read"
empty_pi
put nftbroken 1
put nodocker 1
status
says_like 'health unknown restarts (0|unknown) oom unknown lock unknown'
t "health after the supervisor saw an OOM kill"
empty_pi
deploy "$img"
put ev:1 oom
put ticks 0
supervise
status
says_like 'health stopped restarts [1-9][0-9]* oom yes lock present'
no_leak

# --- preflight (AC-009, AC-010) ---------------------------------------------------------------------
# refused CODE: check and apply both end 10 with the line, and neither writes anything
refused() {
	check
	exits 10
	says "preflight fail $1"
	no_writes
	apply
	exits 10
	says "preflight fail $1"
	local l
	while IFS= read -r l; do
		# apply may pull to read the version label; nothing else may change
		[[ $l == io_pull* || ! $l =~ $mutating ]] || { bad "a refused apply changed: ${l:0:100}"; break; }
	done <<<"$calls"
	no_leak
}
while IFS=' ' read -r code key value; do
	t "preflight $code ($key=$value)"
	all=""
	old_pi
	put "$key" "$value"
	refused "$code"
done <<'EOF'
arch arch x86_64
arch arch armv7l
tools missing:docker 1
tools missing:nft 1
tools missing:ip 1
tools missing:systemctl 1
tools missing:flock 1
tools missing:od 1
tools missing:cp 1
systemd nosystemd 1
docker nodocker 1
cgroup nocgroup 1
firewall-base nft:base 1
firewall-fib nft:fib 1
firewall-sets nft:sets 1
firewall-ipopt nft:ipopt 1
firewall-bridge nobr 1
disk free_docker 199
disk free_lib 199
disk free_docker garbage
image noimage 1
network route tailscale0
network netlsfail 1
EOF
while IFS=' ' read -r key value; do
	t "preflight network (old network, $key=$value)"
	all=""
	old_pi
	put "net.$old_name.$key" "$value"
	refused network
done <<EOF
subnet $other_subnet
bridge br-other
ipv6 true
extra sentinel-intruder
EOF
while IFS=' ' read -r key value; do
	t "preflight network ($net_name, $key=$value)"
	all=""
	empty_pi
	deploy "$img"
	put "net.$net_name.$key" "$value"
	refused network
done <<EOF
subnet $other_subnet
bridge br-other
ipv6 true
icc true
extra sentinel-intruder
EOF
t "preflight network: the old network's members cannot be listed"
all=""
old_pi
put memfail "$old_name"
refused network
t "preflight network: the members of $net_name cannot be listed"
all=""
empty_pi
deploy "$img"
put memfail "$net_name"
refused network
for knob in idfail dnsfail; do
	t "apply with $knob cannot save what runs, and leaves it alone"
	all=""
	old_pi
	put "$knob" 1
	apply
	exits 11
	is_state rolled-back
	[[ $(get c.honeygain.id) == old-container-id && $(get c.honeygain.state) == running &&
		$(get c.honeygain.restart) == unless-stopped ]] || bad "the old container changed"
	[[ $(file "$old_script") == old-lock-script ]] || bad "the old lock script changed"
	[[ $calls != *io_docker_create* && $calls != *'io_ctr_stop|'* ]] || bad "a change went ahead"
	no_leak
done
t "check asks about br_netfilter without loading it"
old_pi
check
[[ $calls == *'io_br_netfilter|check'* && $calls != *'io_br_netfilter|load'* ]] || bad "got: $(grep_calls io_br_netfilter)"
for k in free_docker free_lib; do
	t "200 MB on $k passes"
	empty_pi
	put "$k" 200
	check
	exits 0
	says 'preflight pass'
done
t "disk is asked for Docker's data root and /var/lib"
empty_pi
check
[[ $calls == *"io_free_mb|/srv/docker"* && $calls == *"io_free_mb|/var/lib"* ]] || bad "got: $(grep_calls io_free_mb)"
t "the route is asked for a public address"
[[ $calls == *"io_route_dev|$dns1"* ]] || bad "got: $(grep_calls io_route_dev)"
t "a pulled image that reports another version"
all=""
old_pi
put "imgver:$img" 0.8.9
apply
exits 10
says 'preflight fail version'
[[ $calls != *"|$timer"* && $calls != *io_docker_create* ]] || bad "armed or created before the version check"
no_leak
t "an earlier rollback-failed blocks"
old_pi
put "f:$sd/change/state" rollback-failed
put "f:$sd/change/id" 0123456789abcdef
refused rollback-failed

# --- inputs, validated again on the device (AC-011, AC-012) -----------------------------------------
bad_input() { # NAME VALUE
	t "input $1 of length ${#2}"
	all=""
	old_pi
	IN[$1]=$2
	apply
	exits 10
	says "preflight fail input $1"
	no_writes
	[[ $all != *evil* ]] || bad "the value was printed"
}
long=$(printf 'd%.0s' {1..56})
for v in "" $'evil\nx' $'evil\n'; do bad_input HONEYGAIN_EMAIL "$v"; done
for v in "" $'evil\nx' $'evil\n'; do bad_input HONEYGAIN_PASSWORD "$v"; done
for v in "${long}d" 'evil base' 'evil"' 'evil;x' 'evil/x' $'evil\nx' 'évil'; do bad_input HONEYGAIN_DEVICE "$v"; done
for v in "" "$repo:latest" "$repo:0.9.0" "$repo@sha256:$hex_a" "docker.io/evil/honeygain:0.9.0@sha256:$hex_a" \
	"sudtanj/honeygain:0.9.0@sha256:$hex_a" "$repo:0.9@sha256:$hex_a" "$repo:0.9000.0@sha256:$hex_a" \
	"$repo:0.9.0@sha256:${hex_a^^}" "$repo:0.9.0@sha256:${hex_a:1}" "$img " "$img"$'\n'; do
	bad_input IMAGE "$v"
done
t "image_re is the pin shape"
want_re='^docker\.io/sudtanj/honeygain:[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}@sha256:[0-9a-f]{64}$'
got=$(PATH='' "$BASH" -c 'source "$1"; printf %s "$image_re"' _ "$script" 2>&1)
[[ $got == "$want_re" ]] || bad "image_re is $got"
for v in "$long" A.b_c-9 x; do
	t "device name of ${#v} characters passes"
	empty_pi
	IN[HONEYGAIN_DEVICE]=$v
	deploy "$img"
	[[ $(arg_after -device) =~ ^"$v"-[0-9a-f]{6}$ ]] || bad "device: $(arg_after -device)"
done
t "an empty device name uses the host name"
empty_pi
IN[HONEYGAIN_DEVICE]=""
deploy "$img"
[[ $(arg_after -device) =~ ^"$host"-[0-9a-f]{6}$ ]] || bad "device: $(arg_after -device)"

# --- the container (AC-013, FR-004) -----------------------------------------------------------------
t "container flags and device name"
all=""
empty_pi
apply
exits 0
create=$(grep_calls 'io_docker_create|')
create=${create%; }'|'
net=$(grep_calls 'io_net_create|')
[[ $net == *"|--subnet|$net_cidr|"* && $net == *"com.docker.network.bridge.name=$net_bridge|"* &&
	$net == *"com.docker.network.bridge.enable_icc=false|"* && $net == *"|$net_name; " ]] ||
	bad "network created: $net"
dev=$(load; printf '%s' "${W[c.honeygain-next.args]-}")
[[ $dev =~ -device$'\n'("$device"-[0-9a-f]{6}) ]] || bad "no device argument"
dev=${BASH_REMATCH[1]-none}
for pair in "--name|honeygain-next" "--restart|no" "--hostname|$dev" "--network|$net_name" "--dns|$dns1" \
	"--dns|$dns2" "--sysctl|net.ipv6.conf.all.disable_ipv6=1" "-v|honeygain-data:/home/nonroot" \
	"--tmpfs|/tmp:rw,noexec,nosuid,nodev,size=8m" "--cpus|0.25" "--cpu-shares|256" "--memory|64m" \
	"--memory-swap|64m" "--oom-score-adj|500" "--pids-limit|64" "--user|65532:65532" "--cap-drop|ALL" \
	"--security-opt|no-new-privileges" "--log-driver|json-file" "--log-opt|max-size=1m" "--log-opt|max-file=1"; do
	[[ $create == *"|$pair|"* ]] || bad "docker create lacks ${pair/|/ }"
done
[[ $create == *"|--read-only|"* ]] || bad "no --read-only"
[[ $create == *"|$img|-tou-accept|-email|$email|-pass|$password|-device|$dev|" ]] || bad "client arguments differ"
for v in -p --publish --privileged --cap-add --device --env -e --env-file --entrypoint --pid; do
	[[ $create != *"|$v|"* ]] || bad "docker create has $v"
done
t "the label holds no credential and no hash of one"
load
spec=${W[c.honeygain-next.spec]-}
[[ -n $spec && $spec == *0.9.0* ]] || bad "the spec label names the image: '$spec'"
[[ ! $spec =~ [0-9a-f]{32} || $spec == *"$hex_a"* ]] || bad "the label looks like a hash: $spec"
spec1=$spec
empty_pi
IN[HONEYGAIN_PASSWORD]=other-sentinel-password
apply
load
[[ ${W[c.honeygain-next.spec]-} == "$spec1" ]] || bad "the label depends on the credentials"
t "every replacement gets a fresh suffix"
all=""
empty_pi
deploy "$img"
first=$(arg_after -device)
deploy "$img_new"
[[ $(arg_after -device) =~ ^"$device"-[0-9a-f]{6}$ && $(arg_after -device) != "$first" ]] || bad "suffix reused"

# --- install, takeover, replace (AC-013 to 015, AC-019) ---------------------------------------------
for pi in empty_pi old_pi; do
	t "apply and confirm on $pi"
	all=""
	$pi
	apply
	exits 0
	says 'preflight pass'
	says_like 'state changing change [0-9a-f]{16}'
	load
	[[ -n ${W[deadline]-} && -n ${W[enabled:opi-honeygain-boot.service]-} ]] || bad "timer and boot unit armed"
	[[ -n ${W[enabled:opi-earn-lock.service]-} && -n ${W[active:opi-honeygain-change.service]-} ]] ||
		bad "lock unit enabled and change unit started"
	[[ ${W[d:$sd]-} == 700 ]] || bad "$sd must be mode 700"
	a=$(idx "io_pull|$img") b=$(idx "io_systemctl*$timer*") c=$(idx 'io_write|'"$sd"'/change/state*')
	d=$(idx io_nft_load) e=$(idx 'io_docker_create*')
	[[ $pi == empty_pi || -n $(get "net.$old_name.subnet") ]] || bad "$old_name is gone before the confirmation"
	f=$(idx "io_net_create*")
	((f > d && f < e)) || bad "network create at $f, lock $d, create $e"
	((a > 0 && a < b && b < c && c < d && d < e)) ||
		bad "order: pull $a, arm $b, changing $c, lock $d, create $e"
	! [[ $calls == *'io_ctr_stop|honeygain'* ]] || bad "the SSH session stopped the running container"
	change
	exits 0
	is_state awaiting-confirm
	load
	[[ ${W[c.honeygain.state]-} == running && ${W[c.honeygain.image]-} == "$img" ]] || bad "the new container does not run"
	[[ ${W[c.honeygain.restart]-} == no ]] || bad "restart policy"
	((${W[slept]:-0} >= 20)) || bad "settle window ${W[slept]:-0} s"
	[[ -n ${W[active:opi-honeygain.service]-} && -n ${W[enabled:opi-honeygain.service]-} ]] || bad "supervisor"
	[[ $(file "$sd/container.id") == "${W[c.honeygain.id]}"* ]] || bad "container.id"
	[[ $(file "$sd/mode") == own* ]] || bad "mode"
	if [[ $pi == old_pi ]]; then
		[[ ${W[c.honeygain-previous.id]-} == old-container-id ]] || bad "the old container is kept until confirm"
		[[ ${W[c.honeygain-previous.restart]-} == no && ${W[c.honeygain-previous.state]-} != running ]] ||
			bad "the old container is stopped with restart no"
	fi
	status
	says "state awaiting-confirm change $(cid)"
	confirm
	exits 0
	says "state confirmed change $(cid)"
	is_state confirmed
	load
	[[ -z ${W[deadline]-} && -z ${W[enabled:opi-honeygain-boot.service]-} ]] || bad "confirm disarms"
	[[ -z ${W[c.honeygain-previous.state]-}${W[c.honeygain-next.state]-} ]] || bad "previous container left"
	[[ $(file "$sd/confirmed") == *"$hex_a"* ]] || bad "confirmed lacks the digest"
	[[ $(get c.honeygain.net) == "$net_name" && -n $(get "net.$net_name.subnet") ]] || bad "not on $net_name"
	if [[ $pi == old_pi ]]; then
		[[ ! -v W[f:$old_script] && ! -v W[f:$old_unit] && -z ${W[enabled:honeygain-dns-lock.service]-} ]] ||
			bad "the old lock unit or script is left"
		[[ $calls == *'io_iptables|'*'-X'*'HONEYGAIN-DNS'* ]] || bad "the old chain is left: $(grep_calls io_iptables)"
		[[ -z $(get "net.$old_name.subnet") ]] || bad "$old_name is left after a confirmed takeover"
	fi
	no_leak

	t "second apply on a converged $pi changes nothing"
	load
	before=${W[c.honeygain.id]} name=$(arg_after -device)
	apply
	exits 0
	says 'change none'
	no_writes
	[[ $(load; echo "${W[c.honeygain.id]}") == "$before" && $(arg_after -device) == "$name" ]] || bad "restarted"
	check
	says 'change none'
	no_writes
done
t "a check with a custom base name still says none, without credentials"
empty_pi
deploy "$img"
check
says 'change none'
says 'note credentials-not-compared'

while IFS=' ' read -r key value; do
	t "another $key replaces, one container at a time"
	all=""
	empty_pi
	deploy "$img"
	old_id=$(get c.honeygain.id)
	IN[$key]=${value:-$img_new}
	apply
	exits 0
	says 'change replace'
	change
	exits 0
	is_state awaiting-confirm
	[[ $(get c.honeygain.id) != "$old_id" && $(get c.honeygain-previous.id) == "$old_id" ]] || bad "not replaced"
	confirm
	exits 0
	[[ $(count_running) == 1 ]] || bad "$(count_running) running"
	no_leak
done <<'EOF'
HONEYGAIN_PASSWORD other-sentinel-password
HONEYGAIN_EMAIL other-sentinel-account
HONEYGAIN_DEVICE other-sentinel-base
IMAGE
EOF
t "a spec label from other limits replaces"
empty_pi
deploy "$img"
put c.honeygain.spec old-limits
apply
says 'change replace'
t "no recorded mismatch is compared from a label: the args are read"
empty_pi
deploy "$img"
apply
[[ $calls == *'io_ctr_args|honeygain'* ]] || bad "the credentials were not compared through .Args"

# --- repair -----------------------------------------------------------------------------------------
while read -r what; do
	t "repair: $what"
	all=""
	empty_pi
	deploy "$img"
	load
	before=${W[c.honeygain.id]}
	case $what in
	unit) unset "W[f:$u.service]" ;;
	lockunit) unset "W[f:/etc/systemd/system/opi-earn-lock.service]" ;;
	lockscript) unset "W[f:$earn_dir/lock.sh]" ;;
	lockfile) W[f:$earn_dir/lock.nft]=other ;;
	disabled) unset 'W[enabled:opi-honeygain.service]' ;;
	esac
	save
	apply
	exits 0
	says 'change repair'
	[[ $calls != *io_docker_create* ]] || bad "repair created a container"
	change
	exits 0
	is_state awaiting-confirm
	[[ $(get c.honeygain.id) == "$before" ]] || bad "the container changed"
	confirm
	exits 0
	apply
	says 'change none'
done <<'EOF'
unit
lockunit
lockfile
lockscript
disabled
EOF

# --- the settle window (AC-016) ---------------------------------------------------------------------
for how in exit oom restart; do
	for pi in empty_pi old_pi; do
		t "$pi: the new container does $how in the settle window"
		all=""
		$pi
		put "badimg:$img" "$how"
		apply
		exits 0
		change
		exits 11
		is_state rolled-back
		says_like 'state rolled-back change [0-9a-f]{16}'
		[[ $all == *'opi-honeygain: warn settle-failed'* ]] || bad "no warn settle-failed"
		if [[ $pi == old_pi ]]; then old_is_back; else nothing_left; fi
		[[ -z $(get deadline) ]] || bad "the timer stays armed"
		status
		exits 11
		no_leak
	done
	t "replace: the new container does $how in the settle window"
	all=""
	empty_pi
	deploy "$img"
	old_id=$(get c.honeygain.id)
	put "badimg:$img_new" "$how"
	IN[IMAGE]=$img_new
	apply
	change
	exits 11
	own_is_back "$old_id" "$img"
	no_leak
done
t "the supervisor restarting on its own fails the settle"
empty_pi
put nrestarts 1
apply
change
exits 11

# --- the deadline (AC-017) ---------------------------------------------------------------------------
for pi in empty_pi old_pi; do
	t "$pi confirmed at 299 s stays"
	$pi
	apply
	change
	tick 299
	is_state awaiting-confirm
	confirm
	exits 0
	tick 2
	is_state confirmed
	rollback
	is_state confirmed
	[[ $(get c.honeygain.image) == "$img" ]] || bad "a confirmed change was undone"

	t "$pi not confirmed by 301 s rolls back"
	all=""
	$pi
	apply
	change
	tick 301
	is_state rolled-back
	confirm
	exits 11
	is_state rolled-back
	if [[ $pi == old_pi ]]; then old_is_back; else nothing_left; fi
	no_leak
done
t "replace not confirmed brings back the previous container and its lock"
all=""
empty_pi
deploy "$img"
old_id=$(get c.honeygain.id) old_run=$(file "$sd/run.sh")
IN[IMAGE]=$img_new
apply
change
tick 301
is_state rolled-back
own_is_back "$old_id" "$img"
[[ $(file "$sd/run.sh") == "$old_run" ]] || bad "run.sh was not restored"
no_leak
t "rollback works without the new image"
empty_pi
deploy "$img"
old_id=$(get c.honeygain.id)
IN[IMAGE]=$img_new
apply
change
drop "img:$img_new"
put noimage 1
tick 301
is_state rolled-back
own_is_back "$old_id" "$img"
[[ $calls != *io_pull* && $calls != *io_manifest* ]] || bad "rollback asked the registry"
t "a first-install rollback that finds a disabled supervisor unit leaves it disabled"
empty_pi
apply
tick 301
is_state rolled-back
nothing_left
t "a first-install rollback keeps the network and the lock while a container is attached to it"
all=""
empty_pi
apply
put "net.$net_name.extra" sentinel-intruder
rollback
is_state rolled-back
[[ $(count_running) == 0 && -z $(get c.honeygain.state)$(get c.honeygain-next.state) ]] || bad "a Honeygain container is left"
[[ -n $(get "net.$net_name.subnet") && -n $(get table) && -n $(get enabled:opi-earn-lock.service) ]] ||
	bad "the network or its lock was removed"
no_leak
t "a takeover rollback that runs twice ends the same"
old_pi
apply
change
tick 301
rollback
is_state rolled-back
old_is_back
t "a later apply from restored is a takeover again, and its rollback returns to restored"
apply
says 'change takeover'
change
tick 301
is_state rolled-back
old_is_back

# --- rollback order: load the lock, write the result, start the supervisor, check it (AC-019) -------
for pi in old_pi own; do
	t "$pi: rollback order"
	if [[ $pi == own ]]; then empty_pi; deploy "$img"; IN[IMAGE]=$img_new; else old_pi; fi
	apply
	change
	rollback
	a=$(idx io_nft_load) b=$(idx "io_mv|$sd/change/state.tmp|$sd/change/state")
	c=$(idx 'io_systemctl|*start*opi-honeygain.service*') d=$(idx 'io_systemctl|*is-active*opi-honeygain*')
	((a > 0 && a < b && b < c && c < d)) || bad "lock $a, state $b, start $c, is-active $d"
done
t "takeover rollback runs the old lock script"
old_pi
apply
change
rollback
[[ $calls == *io_old_lock* || $calls == *'io_systemctl|'*'start'*'honeygain-dns-lock'* ]] ||
	bad "the old lock was not run"

# --- a failed rollback (AC-020) ----------------------------------------------------------------------
while read -r knob; do
	for pi in old_pi own; do
		t "$pi: rollback fails ($knob)"
		all=""
		if [[ $pi == own ]]; then empty_pi; deploy "$img"; IN[IMAGE]=$img_new; else old_pi; fi
		apply
		change
		put "$knob" 1
		tick 301
		is_state rollback-failed
		exits 12
		[[ $(count_running) == 0 ]] || bad "a container still runs"
		load
		for k in honeygain honeygain-previous; do
			[[ -z ${W[c.$k.state]-} || ${W[c.$k.restart]} == no ]] || bad "$k keeps restart ${W[c.$k.restart]}"
		done
		[[ -v W[f:$sd/change/prev] && -v W[f:$sd/change/run.sh] ]] || bad "the saved data is gone"
		status
		exits 12
		apply
		exits 10
		says 'preflight fail rollback-failed'
		drop "$knob"
		rollback
		[[ $(state) == @(rolled-back|rollback-failed) ]] || bad "a retry left state $(state)"
		no_leak
	done
done <<'EOF'
nftfail
nostay
nostart
EOF
t "a retried rollback may move rollback-failed to rolled-back"
old_pi
apply
change
put nftfail 1
tick 301
is_state rollback-failed
drop nftfail
rollback
exits 11
is_state rolled-back
old_is_back

# --- the session drops, the run is cancelled, the Pi loses power (AC-018) ----------------------------
# settled: after a sweep step the change ended in a terminal state with at most one container running
settled() { # PI OLD_ID
	case $(state) in
	rolled-back)
		case $1 in
		old_pi) old_is_back ;;
		own) own_is_back "$2" "$img" ;;
		empty_pi) nothing_left ;;
		esac
		;;
	rollback-failed) [[ $(count_running) == 0 ]] || bad "rollback-failed with a container running" ;;
	'' | confirmed)
		# nothing new was armed (confirmed is the earlier deployment's record): what ran before still runs
		[[ $1 != old_pi || $(get c.honeygain.id) == old-container-id ]] || bad "no state, and the setup changed"
		[[ $1 != own || $(get c.honeygain.id) == "$2" ]] || bad "no state, and the setup changed"
		;;
	*) bad "ended in state '$(state)'" ;;
	esac
	[[ $(count_running) -le 1 ]] || bad "$(count_running) containers run"
}
prepare_pi() { # PI: sets before_id
	before_id=
	case $1 in
	old_pi) old_pi ;;
	empty_pi) empty_pi ;;
	own) empty_pi; deploy "$img"; before_id=$(get c.honeygain.id); IN[IMAGE]=$img_new ;;
	esac
}
sweep() { # PI HOW PHASE
	local n=0
	world=$dir/$id.world.$1.$2.$3 log=$dir/$id.log.$1.$2.$3 outf=$dir/$id.out.$1.$2.$3
	WORLD=$world LOG=$log
	: >"$log"
	while ((n < 80)); do
		((n++))
		t "$1: step $n of $3, $2"
		prepare_pi "$1"
		if [[ $3 == apply ]]; then
			FAIL_MODE=apply FAIL_AT=$n FAIL_HOW=$2
			put steps 0
			apply
		else
			apply
			FAIL_MODE=$3 FAIL_AT=$n FAIL_HOW=$2
			if [[ $3 == change ]]; then change; else change; rollback; fi
		fi
		unset FAIL_AT FAIL_HOW FAIL_MODE
		((${W[steps]:-0} >= n)) || break
		boot
		tick 301
		[[ $(state) != changing && $(state) != awaiting-confirm ]] || rollback
		settled "$1" "$before_id"
	done
	t "$1: $3 has a sane number of steps ($2)"
	((n > 2 && n < 80)) || bad "$n"
	exit "$fail"
}
# each combination has its own fake Pi, so they run side by side. The test job has 10 minutes: a power cut is
# swept everywhere, a failing step only through the change unit.
pids=()
for combo in apply:die change:die change:skip rollback:die; do
	for pi in empty_pi old_pi own; do
		# a first install leaves nothing for a rollback to restore
		[[ $combo != rollback:* || $pi != empty_pi ]] || continue
		sweep "$pi" "${combo#*:}" "${combo%:*}" &
		pids+=($!)
	done
done
for p in "${pids[@]}"; do wait "$p" || fail=1; done

t "reboot while awaiting confirmation rolls back, on every kind of Pi"
for pi in empty_pi old_pi own; do
	prepare_pi "$pi"
	apply
	change
	boot
	is_state rolled-back
	settled "$pi" "$before_id"
done
t "rollback stops the change unit and the supervisor before it touches a container"
old_pi
apply
rollback
a=$(idx 'io_systemctl|*stop*opi-honeygain-change*') b=$(idx io_lock)
((a > 0 && b > a)) || bad "stop at call $a, lock at call $b"
t "rollback twice ends as once"
old_pi
apply
change
rollback
load
first=$(declare -p W)
rollback
old_is_back

# --- one change at a time (AC-021) --------------------------------------------------------------------
for v in changing awaiting-confirm; do
	t "a second run while $v is busy"
	all=""
	empty_pi
	apply
	[[ $v == changing ]] || change
	apply
	exits 13
	no_writes
	no_leak
	t "a pending Tailscale change ($v) is busy"
	all=""
	old_pi
	put "f:$ts_state" "$v"
	apply
	exits 13
	says 'warn tailscale-pending'
	no_writes
	no_leak
done
for v in confirmed rolled-back; do
	t "a finished Tailscale change ($v) does not block"
	old_pi
	put "f:$ts_state" "$v"
	apply
	exits 0
done
t "the lock of the Tailscale script is shared"
got=$(PATH='' "$BASH" -c 'source "$1"; printf %s "$LOCK_FILE"' _ "$script" 2>&1)
[[ $got == /run/opi-tailscale.lock ]] || bad "got $got"
t "a held lock is busy"
old_pi
put lock_busy 1
apply
exits 13
no_writes
t "confirm with a wrong or hostile ID"
old_pi
apply
change
for v in 0123456789abcdef "" evil "$(cid)x" '../../x'; do
	confirm "$v"
	[[ $rc != 0 ]] || bad "confirm '$v' succeeded"
	is_state awaiting-confirm
done
[[ -n $(get deadline) ]] || bad "a wrong ID disarmed the timer"
silent_on evil
t "confirm before the change finished is busy"
empty_pi
apply
confirm
exits 13
is_state changing
t "confirm cleanup that fails stays confirmed and warns"
all=""
empty_pi
deploy "$img_old"
deploy "$img"
IN[IMAGE]=$img_new
apply
change
put normi 1
confirm
exits 0
says 'warn cleanup-incomplete'
is_state confirmed
t "confirm keeps the last two confirmed images only"
empty_pi
deploy "$img_old"
deploy "$img"
deploy "$img_new"
[[ -n $(get "img:$img") && -n $(get "img:$img_new") && -z $(get "img:$img_old") ]] || bad "images: $(io_images)"

# --- the supervisor (AC-018, AC-026) ----------------------------------------------------------------
deployed() { empty_pi; deploy "$img"; put ticks 0; put max_ticks 40; }
t "lock loads the table and never refuses"
for v in confirmed rollback-failed changing; do
	deployed
	put "f:$sd/change/state" "$v"
	drop table
	lock_unit
	exits 0
	[[ -n $(get table) ]] || bad "no table with state $v"
done
t "lock that cannot load fails, so ExecStartPre stops the unit"
deployed
put nftfail 1
drop table
lock_unit
[[ $rc != 0 ]] || bad "lock succeeded"
t "the lock loads br_netfilter, and fails without it"
deployed
drop table
lock_unit
exits 0
[[ $calls == *'io_br_netfilter|load'* ]] || bad "br_netfilter was not loaded"
put brfail 1
lock_unit
[[ $rc != 0 ]] || bad "lock succeeded without br_netfilter"
t "supervise starts the container after verifying it, then watches it"
deployed
put c.honeygain.state exited
supervise
running honeygain || bad "not started"
[[ $calls == *'io_ctr_wait|honeygain|5'* ]] || bad "waits: $(grep_calls io_ctr_wait)"
a=$(idx 'io_ctr_id*') b=$(idx 'io_ctr_start*')
((a > 0 && a < b)) || bad "verify at $a, start at $b"
for ev in droptable tablechange network netmode dns ctrid bridge ipv6 icc member port cap priv; do
	t "supervise stops the container on $ev"
	all=""
	deployed
	put "ev:3" "$ev"
	supervise
	[[ $(count_running) == 0 ]] || bad "still running after $ev"
	[[ $rc != 0 && $rc != 99 ]] || bad "exit $rc: systemd would not restart a supervisor that stays"
	[[ $ev == @(droptable|tablechange) || $all == *'opi-honeygain: warn config-mismatch'* ]] || bad "no warn config-mismatch"
	no_leak
done
for ev in network netmode dns ctrid bridge ipv6 icc member port cap priv; do
	t "supervise refuses to start on $ev"
	deployed
	put c.honeygain.state exited
	case $ev in
	network) put c.honeygain.nets "$net_name bridge" ;;
	netmode) put c.honeygain.net bridge ;;
	dns) put c.honeygain.dns "192.0.2.53" ;;
	ctrid) put c.honeygain.id other ;;
	bridge) put "net.$net_name.bridge" br-other ;;
	ipv6) put "net.$net_name.ipv6" true ;;
	icc) put "net.$net_name.icc" true ;;
	member) put "net.$net_name.extra" sentinel-intruder ;;
	port) put c.honeygain.ports 8080/tcp ;;
	cap) put c.honeygain.caps NET_RAW ;;
	priv) put c.honeygain.priv true ;;
	esac
	supervise
	[[ $(count_running) == 0 ]] || bad "started"
done
t "a config mismatch the supervisor saw is reported by status, once"
deployed
put "net.$net_name.extra" sentinel-intruder
supervise
supervise
status
says 'warn config-mismatch'
[[ $(file "$sd/change/warn") == $'\n'config-mismatch ]] || bad "recorded: $(file "$sd/change/warn")"
# --- the other members of the network (AC-040) ---------------------------------------------------------
# previous FIELD VALUE: a stopped honeygain-previous on the network, as during a replace
previous() {
	deployed
	load
	W[c.honeygain-previous.state]=exited W[c.honeygain-previous.nets]=$net_name W[c.honeygain-previous.net]=$net_name
	W[c.honeygain-previous.dns]="$dns1 $dns2" W[c.honeygain-previous.restart]=no
	[[ -z ${1-} ]] || W[c.honeygain-previous.$1]=$2
	save
}
t "a stopped previous container is a known member"
previous
supervise
[[ $rc == 99 && $(count_running) == 1 ]] || bad "exit $rc: a known member tripped the check"
while IFS=' ' read -r field value; do
	t "another member with $field=$value stops Honeygain"
	all=""
	previous "$field" "$value"
	supervise
	[[ $(count_running) == 0 ]] || bad "Honeygain still runs"
	[[ $all == *'opi-honeygain: warn config-mismatch'* ]] || bad "no warn config-mismatch"
	[[ $(get c.honeygain-previous.state) == exited ]] || bad "the other container was touched"
	no_leak
done <<EOF
dns 192.0.2.53
nets $net_name bridge
ports 8080/tcp
caps NET_RAW
priv true
EOF
t "on the old network only honeygain is allowed"
old_pi
apply
change
rollback
put "net.$old_name.extra" sentinel-intruder
put ticks 0
supervise
[[ $(count_running) == 0 ]] || bad "restored Honeygain runs beside an unknown container"
t "a reload by another supervisor does not trip this one"
deployed
put ev:3 reload
supervise
[[ $rc == 99 && $(count_running) == 1 ]] || bad "exit $rc after a reload"

t "the restored pair is accepted in restored mode, and only it"
old_pi
apply
change
rollback
put c.honeygain.state exited
put c.honeygain.dns "$dns1 $dns2"
put ticks 0
supervise
[[ $(count_running) == 0 ]] || bad "a restored container with another DNS pair started"
t "a new uplink reloads the lock"
deployed
put ev:3 uplink
supervise
[[ $calls == *'io_earn_lock|load'* && $calls == *io_nft_load* ]] || bad "not reloaded: $(grep_calls io_earn_lock)"
[[ $(get table) == *wwan0* ]] || bad "the new uplink is not in the table"
[[ $rc == 99 && $(count_running) == 1 ]] || bad "exit $rc: the reload tripped the table check"
t "no default route: no uplink is allowed out"
deployed
put uplinks ""
lock_unit
exits 0
[[ $(get table) != *end0* ]] || bad "a stale uplink stays"
t "supervise refuses on rollback-failed"
deployed
put c.honeygain.state exited
put "f:$sd/change/state" rollback-failed
supervise
[[ $(count_running) == 0 ]] || bad "started on rollback-failed"
t "supervise refuses on changing without the change unit's marker"
deployed
put c.honeygain.state exited
put "f:$sd/change/state" changing
# /run is empty after a boot
load
for k in "${!W[@]}"; do [[ $k != [fm]:/run/* ]] || unset 'W[$k]'; done
save
supervise
[[ $(count_running) == 0 ]] || bad "started on a changing state after a boot"

# --- the network lock (the real traffic tests run in CI; this pins the ruleset) ----------------------
doh='1.1.1.1 1.0.0.1 1.1.1.2 1.0.0.2 1.1.1.3 1.0.0.3 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112 9.9.9.10 149.112.112.10
9.9.9.11 149.112.112.11 208.67.222.222 208.67.220.220 208.67.222.123 208.67.220.123 94.140.14.14 94.140.15.15
94.140.14.140 94.140.14.141 185.228.168.9 185.228.169.9 185.228.168.168 185.228.169.168 45.90.28.0/24
45.90.30.0/24 194.242.2.0/24 76.76.2.0/24 76.76.10.0/24 185.222.222.222 45.11.45.11 223.5.5.5 223.6.6.6
1.12.12.12 120.53.53.53 77.88.8.8 77.88.8.1'
t "ruleset"
empty_pi
deploy "$img"
rules=$(get table)
for v in 'table inet opi_earn' 'delete table inet opi_earn' 'set bridges' 'chain destinations' 'chain prerouting' \
	'chain input' 'chain forward' br-earn br-honeygain 'priority raw' 'lsrr' 'ssrr' 'fib daddr type' 'tailscale0' \
	'end0' 'flags interval' 'policy accept' "$dns1" "$dns2"; do
	[[ $rules == *"$v"* ]] || bad "the ruleset lacks '$v'"
done
[[ $rules != *opi_honeygain* ]] || bad "a Honeygain table of its own"
for v in 0.0.0.0/8 "10"".0.0.0/8" "172"".16.0.0/12" "192"".168.0.0/16" 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 \
	192.0.0.0/24 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4; do
	[[ $rules == *"$v"* ]] || bad "the ruleset does not drop $v"
done
norm=" ${rules//[$',{}\n']/ } "
for v in $doh; do
	[[ $norm == *" $v "* ]] || bad "doh4 lacks $v"
done
[[ $rules != *"$dns_old"* ]] || bad "the ruleset allows the old secondary resolver"
chain() { local r=${rules#*"chain $1"}; printf '%s' "${r%%chain *}"; }
[[ $(chain input) == *'iifname @bridges drop'* ]] || bad "input does not drop the bridges"
fwd=$(chain forward)
for v in br-earn br-honeygain; do
	[[ $fwd =~ iifname\ \"$v\"\ oifname\ \"$v\"\ drop ]] || bad "no drop between containers on $v"
done
dest=${rules#*chain destinations}
dest=${dest%%chain *}
a=${dest%%"$dns1"*} b=${dest%%@doh4*} c=${dest%%dport 25*}
((${#a} < ${#b} && ${#b} < ${#dest} && ${#c} < ${#dest})) || bad "order: AdGuard return, then doh4, then the rest"
t "the lock file on disk matches what was loaded"
[[ $(file "$earn_dir/lock.nft") == *'table inet opi_earn'* ]] || bad "no lock.nft"
[[ $(file /run/opi-earn.list) == *opi_earn* ]] || bad "no saved table listing"

# --- units, run.sh and what is on disk (AC-026, AC-032) ---------------------------------------------
t "units"
empty_pi
apply
ud=/etc/systemd/system
lu=opi-earn-lock.service su=opi-honeygain.service
has() { # UNIT LINE
	local f
	f=$(file "$ud/$1")
	[[ $'\n'$f$'\n' == *$'\n'"$2"$'\n'* ]] || bad "$1 lacks '$2'"
}
word() { # UNIT KEY WORD
	local f l
	f=$(file "$ud/$1")
	while IFS= read -r l; do
		[[ $l != "$2="* || " ${l#*=} " != *" $3 "* ]] || return 0
	done <<<"$f"
	bad "$1: $2 lacks $3"
}
[[ ! -v W[f:$u-lock.service] ]] || bad "a Honeygain lock unit of its own"
has $lu Type=oneshot
has $lu RemainAfterExit=yes
word $lu Before docker.service
word $lu Wants network-online.target
word $lu After network-online.target
word $lu WantedBy multi-user.target
word $lu PartOf nftables.service
word $lu ReloadPropagatedFrom nftables.service
has $lu "ExecStart=/bin/bash $earn_dir/lock.sh load"
f=$(file "$ud/$lu")
[[ $f != *Requires=* && $f != *RequiredBy=* ]] || bad "a lock error would stop Docker"
for w in docker.service $lu opi-honeygain-boot.service nftables.service; do word $su After "$w"; done
word $lu After nftables.service
word $su Requires docker.service
word $su PartOf docker.service
word $su PartOf nftables.service
word $su ReloadPropagatedFrom nftables.service
word $su WantedBy multi-user.target
word $su WantedBy docker.service
has $su "ExecStartPre=/bin/bash $earn_dir/lock.sh load"
has $su "ExecStart=/bin/bash $sd/run.sh supervise"
has $su "ExecReload=/bin/bash $earn_dir/lock.sh load"
has $su Restart=always
has $su RestartSec=60
has $su StartLimitIntervalSec=0
has $su 'ExecStopPost=-/bin/bash -c "docker stop -t 1 honeygain"'
has opi-honeygain-change.service RuntimeMaxSec=200
[[ $(file "$u-change.service") == *"$sd/change/run.sh change"* || $(file "$u-change.service") == *"$sd/run.sh change"* ]] ||
	bad "change unit runs no run.sh"
has $timer OnActiveSec=300
[[ $(file "$ud/$timer") != *OnCalendar* ]] || bad "the timer must be monotonic"
[[ $(file "$u-rollback.service") == *run.sh\ rollback* ]] || bad "rollback unit"
[[ $(file "$u-boot.service") == *run.sh\ rollback* && $(file "$u-boot.service") == *WantedBy=* ]] || bad "boot unit"
[[ $calls == *'io_systemctl|enable|'*$lu* ]] || bad "the lock unit is not enabled"
change
[[ $calls == *'io_systemctl|'*'enable'*'opi-honeygain.service'* ]] || bad "systemctl enable of the supervisor"
t "lock.sh parses, is mode 700 territory and holds no credential"
load
[[ ${W[d:$earn_dir]-} == 700 ]] || bad "$earn_dir must be mode 700"
file "$earn_dir/lock.sh" >"$dir/$id.locksh"
printf '\n' >>"$dir/$id.locksh"
"$BASH" -n "$dir/$id.locksh" || bad "lock.sh does not parse"
l=$(<"$dir/$id.locksh")
[[ $l == *'earn_lock'* && $l != *"$password"* && $l != *"$email"* ]] || bad "lock.sh is not the network's script"
t "the installed io_earn_lock runs the installed lock.sh"
got=$(PATH='' "$BASH" -c 'source "$1"; declare -f io_earn_lock; printf "%s\n" "$EARN_DIR"' _ "$script" 2>&1)
[[ $got == *lock.sh* && ${got##*$'\n'} == "$earn_dir" ]] || bad "got: $got"
t "the network script defines things and does nothing else"
got=$(PATH='' "$BASH" -c 'source "$1"' _ "$earn" 2>&1)
[[ $? == 0 && -z $got ]] || bad "sourcing it printed: $got"
t "both files on stdin of bash -s, as the workflow sends them, run main once"
got=$(PATH='' "$BASH" -s -- status <"$script" 2>&1)
rc=$?
[[ $rc == 0 && $'\n'$got == *$'\n''opi-honeygain: state '* && $got != *$'state '*$'state '* ]] || bad "exit $rc: ${got//$'\n'/ | }"
t "run.sh parses, and drives a change on its own, as the unit would"
empty_pi
apply
run_sh=$(file "$sd/change/run.sh")
[[ -n $run_sh && $run_sh == *'main ()'* && $run_sh == *'main "$@"'* ]] || bad "change/run.sh is not a script"
printf '%s\n' "$run_sh" >"$dir/$id.runsh"
"$BASH" -n "$dir/$id.runsh" || bad "run.sh does not parse"
[[ $run_sh != *"$password"* && $run_sh != *"$email"* ]] || bad "run.sh holds a credential"
# without its call of main, then the fake device, then main: the script as installed, with no source file
printf '%s\n' "${run_sh%main \"\$@\"*}" >"$dir/$id.runsh"
: >"$log"
: >"$world.units"
out=$( (
	export WORLD=$world LOG=$log SCRIPT=$script STUBS=$stubs PASSWORD_SENTINEL=$password EMAIL_SENTINEL=$email
	MODE=change PATH='' "$BASH" -c 'source "$1"; source "$2"; main change </dev/null' _ "$dir/$id.runsh" "$stubs"
) 2>&1)
rc=$?
exits 0
is_state awaiting-confirm
t "no password or suffix in any unit or state file, in any terminal state"
for end in confirm rollback; do
	all=""
	old_pi
	apply
	change
	if [[ $end == confirm ]]; then confirm; else rollback; fi
	boot
	load
	sfx=$(arg_after -device)
	for k in "${!W[@]}"; do
		[[ $k == f:* ]] || continue
		v=$(fdata "${k#f:}")
		[[ $v != *"$password"* && $v != *"$email"* ]] || bad "a credential is in ${k#f:}"
		[[ ! $sfx =~ -[0-9a-f]{6}$ || $v != *"${sfx##*-}"* || $v == *old-container-id* ]] || bad "the suffix is in ${k#f:}"
	done
	[[ -z ${W[c.honeygain-next.state]-} ]] || bad "honeygain-next is left"
done
t "a hostile device command prints nothing outside the grammar"
all=""
old_pi
put hostile 1
apply
change
confirm
status
check
no_leak

# --- a rollback from a unit runs change/run.sh, not the script of the SSH session (AC-018, 019) ---------
# rollback_by_runsh: the installed change/run.sh without its call of main, the fake device, then main rollback
rollback_by_runsh() {
	local r
	r=$(file "$sd/change/run.sh")
	printf '%s\n' "${r%main \"\$@\"*}" >"$dir/$id.runsh"
	: >"$log"
	: >"$world.units"
	(
		export WORLD=$world LOG=$log SCRIPT=$script STUBS=$stubs PASSWORD_SENTINEL=$password EMAIL_SENTINEL=$email
		MODE=rollback PATH='' exec "$BASH" -c 'source "$1"; source "$2"; main rollback </dev/null' _ "$dir/$id.runsh" "$stubs"
	) >"$outf" 2>&1
	rc=$?
	out=$(<"$outf")
	calls=$(<"$log")
	load
	check_invariants rollback "$out"
}
for pi in own old_pi; do
	t "previous=${pi/old_pi/restored}: change/run.sh restores run.sh and the unit"
	if [[ $pi == own ]]; then
		empty_pi
		deploy "$img"
	else
		old_pi
		apply
		change
		rollback
		old_is_back
	fi
	put "f:$sd/run.sh" earlier-run-sh
	put "f:$u.service" earlier-unit
	IN[IMAGE]=$img_new
	apply
	exits 0
	change
	rollback_by_runsh
	exits 11
	is_state rolled-back
	[[ $(file "$sd/run.sh") == earlier-run-sh ]] || bad "run.sh was not restored"
	[[ $(file "$u.service") == earlier-unit ]] || bad "the unit was not restored"
done

# --- arming fails after the previous setup was seen: nothing of it may go ----------------------------
t "a failed copy while arming leaves the deployment as it was"
empty_pi
deploy "$img"
old_id=$(get c.honeygain.id)
run_before=$(file "$sd/run.sh") unit_before=$(file "$u.service")
put cpfail 1
IN[IMAGE]=$img_new
apply
exits 11
is_state rolled-back
own_is_back "$old_id" "$img"
[[ $(file "$sd/run.sh") == "$run_before" && $(file "$u.service") == "$unit_before" ]] || bad "run.sh or the unit changed"
[[ -v W[f:$earn_dir/lock.sh] && -v W[f:$earn_dir/lock.nft] ]] || bad "the lock files are gone"
[[ $calls != *'io_ctr_stop|honeygain'* && $calls != *'|stop|opi-honeygain.service'* ]] || bad "the deployment was stopped"

# --- Docker does not answer: absent is not the same as unknown ---------------------------------------
lock_kept() {
	load
	[[ -n ${W[table]-} && -v W[f:$earn_dir/lock.sh] && -n ${W[enabled:opi-earn-lock.service]-} ]] || bad "the lock is gone"
}
for knob in psfail netlsfail; do
	t "first-install rollback with $knob keeps the lock"
	empty_pi
	apply
	change
	put "$knob" 1
	rollback
	exits 12
	is_state rollback-failed
	lock_kept
	drop "$knob"
	rollback
	exits 11
	nothing_left
done
t "apply cannot tell what runs: nothing is changed or removed"
empty_pi
deploy "$img"
old_id=$(get c.honeygain.id)
put psfail 1
IN[IMAGE]=$img_new
apply
exits 11
drop psfail
own_is_back "$old_id" "$img"
lock_kept
t "the real lookups fail when docker does, and find nothing only when it answers"
for f in io_ctr_state io_net_list; do
	got=$(PATH='' "$BASH" -c 'source "$1"; timeout() { return 1; }; "$2" x; echo $?' _ "$script" "$f" 2>&1)
	[[ $got == 2 ]] || bad "$f with a failing docker: $got"
	got=$(PATH='' "$BASH" -c 'source "$1"; timeout() { :; }; "$2" x; echo $?' _ "$script" "$f" 2>&1)
	[[ $got == 0 ]] || bad "$f with nothing to find: $got"
done
t "the real io_manifest asks by digest alone"
got=$(PATH='' "$BASH" -c 'source "$1"; timeout() { shift; printf "%s " "$@" >&3; }; io_manifest "$2" 3>&1' _ "$script" "$img" 2>&1)
[[ $got == "docker manifest inspect $repo@sha256:$hex_a " ]] || bad "got: $got"

# --- the output is silent about the device (AC-031) ---------------------------------------------------
t "nothing but say prints"
got=$(PATH='' "$BASH" -c 'source "$1"; declare -f main' _ "$script" 2>&1)
[[ $got == *'exec 3>&1'* && $got == *'export -n'* ]] || bad "main must redirect and unexport the inputs"
t "secrets are not exported to children"
old_pi
rm_probe='io_arch() { rec io_arch; local v; for v in $(compgen -e); do [[ $v != OPI_IN_* ]] || echo "$v" >>"$WORLD.exported"; done; out aarch64; }'
printf '%s\n' "$rm_probe" >"$dir/$id.probe"
: >"$world.exported"
(
	export WORLD=$world LOG=$log SCRIPT=$script STUBS=$stubs PASSWORD_SENTINEL=$password EMAIL_SENTINEL=$email
	export OPI_IN_HONEYGAIN_EMAIL=$email OPI_IN_HONEYGAIN_PASSWORD=$password OPI_IN_HONEYGAIN_DEVICE=$device OPI_IN_IMAGE=$img
	MODE=apply PATH='' "$BASH" -c 'source "$1"; source "$2"; source "$3"; main apply </dev/null' _ "$script" "$stubs" "$dir/$id.probe"
) >"$outf" 2>&1
[[ ! -s $world.exported ]] || bad "a child would inherit: $(<"$world.exported")"

((fail)) || echo "ok opi-honeygain: fake Pi scenarios passed"
exit "$fail"
