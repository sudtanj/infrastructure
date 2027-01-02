#!/usr/bin/bash
# Stub tests of scripts/opi/honeygain.sh on the shared network of scripts/opi/earn-net.sh (specs/023-opi-honeygain,
# step S3; AC-007 to 021, 026, 031, 032, 039 to 042). The last part runs the run: blocks of the deploy workflow
# (step S4; AC-011, 028, 030, 031, 034).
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
#     io_ctr_started NAME (StartedAt), io_ctr_oom NAME (true|false), io_ctr_exit NAME, io_ctr_pid NAME
#     io_ctr_start NAME, io_ctr_stop NAME, io_ctr_rm NAME, io_ctr_rename OLD NEW
#     io_ctr_wait NAME SECONDS     0 as soon as NAME is not running, 1 if it still runs after SECONDS. The
#                                  supervisor's only clock: it counts these waits, not SECONDS or date.
#     io_net_inspect NAME          lines "subnet X", "bridge Y", "ipv6 true|false", "icc true|false"; 1 if absent
#     io_net_members NAME          every attached container, stopped ones too, one per line
#     io_ctr_ports NAME, io_ctr_caps NAME (added capabilities; empty when none), io_ctr_privileged NAME
#     io_br_netfilter check|load|live   check and live change nothing; live is 0 only while both
#                                  net.bridge.bridge-nf-call-{iptables,ip6tables} read 1 (no modprobe -n)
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
		# the process and, when the call sits in a subshell of it, that subshell: power loss stops both
		kill -9 $$ $BASHPID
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
	# as the real one: the images of the app's own repository only
	for k in "${!W[@]}"; do [[ $k != img:*sudtanj/"${APP:-honeygain}"[:@]* ]] || printf '%s\n' "${k#img:}"; done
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
		--label) [[ $2 != opi-honeygain.spec=* && $2 != opi-packetstream.spec=* ]] || spec=${2#*=}; shift ;;
		docker.io/sudtanj/honeygain:* | docker.io/sudtanj/packetstream:*) image=$1 after=1 ;;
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
	opi-honeygain.spec | opi-packetstream.spec) out "${W[c.$1.spec]-}" ;;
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
io_ctr_oom() { rec io_ctr_oom "$@"; has_ctr "$1" && out "${W[oomout]-${W[c.$1.oom]:-false}}"; }
io_ctr_exit() { rec io_ctr_exit "$@"; has_ctr "$1" && out "${W[exitout]-${W[c.$1.exit]:-0}}"; }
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
	# startfail:ID: how many starts of that container still fail
	local fails=startfail:${W[c.$1.id]}
	if ((${W[$fails]:-0} > 0)); then
		W[$fails]=$((${W[$fails]} - 1))
		# Docker keeps the code of a start that failed
		W[c.$1.exit]=128
		save
		return 1
	fi
	local k n=0 app=${1%-previous}
	app=${app%-next}
	for k in "$app" "$app-previous" "$app-next"; do
		[[ $k != "$1" && ${W[c.$k.state]-} == running ]] && n=1
	done
	((n == 0)) || W[twice]=1
	[[ -n ${W[table]-} ]] || W[naked]=1
	[[ $MODE == supervise ]] || W[unsupervised]=1
	W[c.$1.state]=running W[c.$1.oom]=false W[c.$1.exit]=0
	seq_next
	W[c.$1.started]=t${W[seq]}
	# an image that does not stay up: exit, oom or restart, seen after the next sleep
	[[ -z ${W[badimg:${W[c.$1.image]}]-} ]] || W[pending]="$1 ${W[badimg:${W[c.$1.image]}]}"
	# one container only, when both run the same image (a repair)
	[[ -z ${W[badid:${W[c.$1.id]}]-} ]] || W[pending]="$1 ${W[badid:${W[c.$1.id]}]}"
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
		exit) W[c.$name.state]=exited W[c.$name.exit]=1 ;;
		oom) W[c.$name.state]=exited W[c.$name.oom]=true W[c.$name.exit]=137 ;;
		restart) seq_next; W[c.$name.started]=t${W[seq]} ;;
		esac
	fi
	W[ticks]=$((${W[ticks]:-0} + 1))
	local ev=${W[ev:${W[ticks]}]-}
	if [[ -n $ev ]]; then
		unset "W[ev:${W[ticks]}]"
		case $ev in
		droptable) unset 'W[table]' ;;
		brnf) W[brnf_off]=1 ;;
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
	if [[ $1 == live ]]; then
		rec io_br_netfilter "$@"
		[[ -z ${W[nobr]-}${W[brnf_off]-} ]]
		return
	fi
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
# the lock of earn_load itself; the real one is tried in tests/opi-packetstream.sh and in packetstream-apply
io_earn_flock() { rec io_earn_flock; [[ -z ${W[flockfail]-} ]]; }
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
	[[ -z ${W[nftfail]-} && -n $r && $r != *sentinel-broken* ]] || { echo "stderr-sentinel nft" >&2; return 1; }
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
	opi-honeygain.service | opi-packetstream.service)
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
	opi-honeygain-rollback.timer | opi-packetstream-rollback.timer)
		local u=${W[f:$(unit_path "$1")]-}
		[[ $u =~ OnActiveSec=([0-9]+) ]] || return 1
		W[deadline]=$((W[now] + BASH_REMATCH[1]))
		;;
	opi-honeygain-* | opi-packetstream-*) ;;
	*) return 0 ;;
	esac
	W[active:$1]=1
}
stop_unit() {
	unset "W[active:$1]"
	case $1 in
	opi-honeygain.service) ! has_ctr honeygain || W[c.honeygain.state]=exited ;;
	opi-packetstream.service) ! has_ctr packetstream || W[c.packetstream.state]=exited ;;
	opi-honeygain-rollback.timer | opi-packetstream-rollback.timer) unset 'W[deadline]' ;;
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
	[[ -z ${W[noblockfail]-} || $all != *--no-block* ]] || { save; return 1; }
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
grammar+="|(settle|start) exit ([0-9]{1,3}|unknown) oom (yes|no|unknown)"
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
	local mode=$1 l v g=$grammar
	if [[ ${app:-honeygain} == packetstream ]]; then
		g=${g/opi-honeygain:/opi-packetstream:}
		g=${g/"(preflight pass"/"(usage peak-mib unknown|preflight fail memory|preflight pass"}
	fi
	while IFS= read -r l; do
		[[ -z $l || $l =~ $g ]] || bad "[$mode] line outside the output grammar: ${l:0:200}"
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
says() { [[ $'\n'$out$'\n' == *$'\n'"opi-${app:-honeygain}: $1"$'\n'* ]] || bad "no line '$1'; exit $rc, output: ${out//$'\n'/ | }"; }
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
	[[ $(arg_after -device) =~ ^"$device"-[0-9a-f]{6}$ && $(arg_after -device) != "$device-abcdef" ]] || bad "suffix reused"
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
	before=${W[c.honeygain.id]} name=$(arg_after -device)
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
	change
	exits 0
	is_state awaiting-confirm
	[[ $(get c.honeygain.id) != "$before" && $(get c.honeygain-previous.id) == "$before" ]] || bad "no new container"
	[[ $(arg_after -device) =~ ^"$device"-[0-9a-f]{6}$ && $(arg_after -device) != "$name" ]] || bad "suffix reused"
	confirm
	exits 0
	[[ -z $(get c.honeygain-previous.state) ]] || bad "the previous container is left after confirm"
	apply
	says 'change none'
	no_leak
done <<'EOF'
unit
lockunit
lockfile
lockscript
disabled
EOF

t "a rolled back repair restores the previous container"
all=""
empty_pi
deploy "$img"
before=$(get c.honeygain.id) name=$(arg_after -device)
put "f:$sd/run.sh" previous-run-sh
apply
says 'change repair'
change
is_state awaiting-confirm
[[ $(get c.honeygain.id) != "$before" ]] || bad "no new container"
rollback
is_state rolled-back
[[ $(get c.honeygain.id) == "$before" && $(arg_after -device) == "$name" ]] || bad "not the previous container"
[[ $(count_running) == 1 && -z $(get c.honeygain-previous.state)$(get c.honeygain-next.state) ]] ||
	bad "$(count_running) running, or a second container is left"
no_leak
t "two repairs in a row use different suffixes"
empty_pi
deploy "$img"
names=$(arg_after -device)
for n in 1 2; do
	put "f:$sd/run.sh" previous-run-sh
	apply
	says 'change repair'
	change
	confirm
	exits 0
	v=$(arg_after -device)
	[[ $v =~ ^"$device"-[0-9a-f]{6}$ && $'\n'$names$'\n' != *$'\n'"$v"$'\n'* ]] || bad "repair $n reused a suffix"
	names+=$'\n'$v
done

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
	t "repair: the new container does $how in the settle window"
	all=""
	empty_pi
	deploy "$img"
	old_id=$(get c.honeygain.id) name=$(arg_after -device)
	put "f:$sd/run.sh" previous-run-sh
	apply
	says 'change repair'
	put "badid:$(get c.honeygain-next.id)" "$how"
	change
	exits 11
	[[ $all == *'opi-honeygain: warn settle-failed'* ]] || bad "no warn settle-failed"
	is_state rolled-back
	own_is_back "$old_id" "$img"
	[[ $(arg_after -device) == "$name" ]] || bad "not the previous device name"
	no_leak
done
# --- the supervisor start inside a rollback is tried twice --------------------------------------------
# bad_release FAILS: a replace whose new container exits, then FAILS failed starts of the previous one
bad_release() {
	all=""
	empty_pi
	deploy "$img"
	old_id=$(get c.honeygain.id)
	put "badimg:$img_new" exit
	IN[IMAGE]=$img_new
	apply
	put "startfail:$old_id" "$1"
	change
}
t "a settle failure records the exit code and the OOM flag"
empty_pi
put "badimg:$img" oom
apply
change
status
says 'settle exit 137 oom yes'
silent_on 'start exit'
t "the supervisor start fails once in a rollback and then succeeds"
bad_release 1
exits 11
is_state rolled-back
own_is_back "$old_id" "$img"
[[ $(count_running) == 1 && $calls == *'io_sleep|90'* ]] || bad "running $(count_running): $(grep_calls io_sleep)"
status
says 'settle exit 1 oom no'
says 'start exit 128 oom no'
no_leak
t "the supervisor start fails twice in a rollback"
bad_release 2
exits 12
is_state rollback-failed
[[ $(count_running) == 0 ]] || bad "a container still runs"
says 'start exit 128 oom no'
no_leak
t "the boot rollback does not wait to start the supervisor again"
empty_pi
deploy "$img"
IN[IMAGE]=$img_new
apply
change
put noblockfail 1
run rollback boot
exits 12
is_state rollback-failed
[[ $calls != *'io_sleep|90'* ]] || bad "waited at boot"

lines_of() { # TEXT PATTERN: lines of TEXT that match the glob
	local l n=0
	while IFS= read -r l; do [[ $l != $2 ]] || ((++n)); done <<<"$1"
	echo "$n"
}
sup_start='io_systemctl|start|opi-honeygain.service'
t "the retry in a rollback: the lock first, then two starts with one 90 s wait between"
bad_release 1
back=${calls#*"io_ctr_rename|honeygain-previous|honeygain"$'\n'}
[[ $back != "$calls" && ${back%%"$sup_start"*} == *io_nft_load* ]] || bad "no lock load before the supervisor start"
[[ $(lines_of "$back" "$sup_start") == 2 && $(lines_of "$back" 'io_sleep|90') == 1 ]] ||
	bad "starts $(lines_of "$back" "$sup_start"), waits $(lines_of "$back" 'io_sleep|90')"
[[ $(lines_of "$out" '*start exit*') == 1 ]] || bad "one start failed: ${out//$'\n'/ | }"
apply
status
silent_on ' exit '
t "two failed starts print two lines"
bad_release 2
[[ $(lines_of "$out" 'opi-honeygain: start exit 128 oom no') == 2 ]] || bad "output: ${out//$'\n'/ | }"
[[ $(lines_of "$calls" 'io_sleep|90') == 1 ]] || bad "waits: $(grep_calls 'io_sleep|90')"
t "a failed start at boot prints one line and tries once"
empty_pi
deploy "$img"
IN[IMAGE]=$img_new
apply
change
put noblockfail 1
run rollback boot
[[ $(lines_of "$out" '*start exit*') == 1 && $(lines_of "$calls" '*|--no-block|*') == 1 ]] ||
	bad "output: ${out//$'\n'/ | }"
# what Docker may answer instead of a code and a flag; none of it may reach the log
for v in '' abc -1 1234 '1 sentinel-hostile' $'1\nsentinel-hostile'; do
	t "an unusable exit code or OOM flag prints unknown: ${v//$'\n'/\\n}"
	all=""
	empty_pi
	put "badimg:$img" exit
	put exitout "$v"
	put oomout "$v"
	apply
	change
	says 'settle exit unknown oom unknown'
	status
	says 'settle exit unknown oom unknown'
	no_leak
done

# a dropped SSH session: stdout is a pipe nobody reads. A runner may start us with SIGPIPE ignored, which bash
# cannot undo, so env restores the default where it can.
unpipe=()
! env --default-signal=PIPE "$BASH" -c : 2>/dev/null || unpipe=("$(command -v env)" --default-signal=PIPE)
exec {gone}> >(:)
wait $!
sig=0
"${unpipe[@]}" "$BASH" -c 'echo x' >&"$gone" 2>/dev/null || sig=$?
((sig == 141)) || echo "NOTE opi-honeygain: SIGPIPE stays ignored here, the closed-stdout cases cannot show a kill"
rollback_unread() { # the rollback of a change awaiting confirmation, with no reader
	: >"$log"
	(
		export WORLD=$world LOG=$log SCRIPT=$script STUBS=$stubs PASSWORD_SENTINEL=$password EMAIL_SENTINEL=$email MODE=rollback
		PATH='' exec "${unpipe[@]}" "$BASH" -c 'source "$1"; source "$2"; main rollback </dev/null' _ "$script" "$stubs"
	) >&"$gone" 2>/dev/null
	rc=$?
	calls=$(<"$log")
	load
}
for fails in 1 2; do
	t "a rollback whose output nobody reads still ends, with $fails failed start(s)"
	empty_pi
	deploy "$img"
	old_id=$(get c.honeygain.id)
	IN[IMAGE]=$img_new
	apply
	change
	put "startfail:$old_id" "$fails"
	rollback_unread
	[[ $(lines_of "$calls" 'io_sleep|90') == 1 ]] || bad "exit $rc, never reached the second start"
	if ((fails == 1)); then
		exits 11
		is_state rolled-back
		own_is_back "$old_id" "$img"
	else
		exits 12
		is_state rollback-failed
		[[ $(count_running) == 0 ]] || bad "a container still runs"
	fi
done
exec {gone}>&-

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
		own | repair) own_is_back "$2" "$img" ;;
		empty_pi) nothing_left ;;
		esac
		;;
	rollback-failed) [[ $(count_running) == 0 ]] || bad "rollback-failed with a container running" ;;
	'' | confirmed)
		# nothing new was armed (confirmed is the earlier deployment's record): what ran before still runs
		[[ $1 != old_pi || $(get c.honeygain.id) == old-container-id ]] || bad "no state, and the setup changed"
		[[ $1 != @(own|repair) || $(get c.honeygain.id) == "$2" ]] || bad "no state, and the setup changed"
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
	# an outdated run.sh and nothing else: apply classifies it as a repair
	repair) empty_pi; deploy "$img"; before_id=$(get c.honeygain.id); put "f:$sd/run.sh" previous-run-sh ;;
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
for pi in empty_pi old_pi own repair; do
	prepare_pi "$pi"
	apply
	[[ $pi != repair ]] || says 'change repair'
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
has opi-honeygain-change.service RuntimeMaxSec=360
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


# --- 024 P3: one change machinery for two apps (specs/024-opi-packetstream, plan.md "Parameterised") --
# A stand-in for packetstream.sh (P4): it sets the variables and redefines the hooks, nothing else.
IFS= read -r -d '' standin <<'EOF' || true
APP=packetstream
STATE_DIR=/var/lib/packetstream-deploy
CHANGE_MARK=/run/opi-packetstream.change
CTR=packetstream
CTR_PREV=packetstream-previous
CTR_NEXT=packetstream-next
UNIT=opi-packetstream
OLD_SCRIPT=/usr/local/sbin/packetstream-dns-lock
OLD_UNIT=packetstream-dns-lock.service
OLD_CHAIN=PACKETSTREAM-DNS
OLD_NET=${PS_OLD_NET-}
OLD_BRIDGE=${PS_OLD_BRIDGE-}
OLD_SUBNET=${PS_OLD_SUBNET-}
PEER_STATE=/var/lib/honeygain-deploy/change/state
settle_secs=60
image_re='^docker\.io/sudtanj/packetstream:[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}@sha256:[0-9a-f]{64}$'
LIMITS=1
app_env() { cid=${OPI_IN_PACKETSTREAM_CID-} device=${OPI_IN_PACKETSTREAM_DEVICE-}; }
read_inputs() {
	[[ $image =~ $image_re ]] || { refuse 'input IMAGE'; return; }
	version=${image%@*}
	version=${version##*:}
	[[ $mode != apply || -n $device ]] || device=$(io_hostname)
}
create_container() {
	CID=$cid io_docker_create --name "$1" --label "opi-$APP.spec=$(spec_of)" --restart no --hostname "$2" \
		--network "$EARN_NET" --dns "${EARN_DNS% *}" --dns "${EARN_DNS#* }" -e CID "$image"
}
args_match() { :; }
is_old() { [[ $(io_ctr_netmode "$CTR") == "$OLD_NET" ]]; }
app_preflight() { io_have ps-extra || refuse memory; }
app_usage() { say 'usage peak-mib unknown'; }
if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]} == "$0" ]] && [[ ${OPI_IN_APP-} == packetstream ]]; then
	main "$@" </dev/null
fi
EOF
printf '%s' "$standin" >"$dir/$id.app"
hg_script=$script
ps_script=$dir/$id.ps
printf '%s\n' "$(<"$hg_script")" "$(<"$dir/$id.app")" >"$ps_script"
hg_sd=$sd
ps_sd=/var/lib/packetstream-deploy
ps_img=docker.io/sudtanj/packetstream:2.5.2@sha256:${hex_a//a/5}
ps_img_new=docker.io/sudtanj/packetstream:2.5.3@sha256:${hex_a//a/6}
ps_cid=SentinelCid
ps_old_name=packetstream-net ps_old_bridge=br-pstream ps_old_subnet="10"".213.53.40/29"
ps_old_script=/usr/local/sbin/packetstream-dns-lock
ps_old_unit=/etc/systemd/system/packetstream-dns-lock.service
as_ps() {
	script=$ps_script app=packetstream sd=$ps_sd
	IN=([PACKETSTREAM_CID]=$ps_cid [PACKETSTREAM_DEVICE]=sentinel-base [IMAGE]=$ps_img)
}
as_hg() {
	script=$hg_script app=honeygain sd=$hg_sd
	inputs
}
ps_empty() { base_world; save; as_ps; }
# what init-packetstream.sh of infrastructure-tools leaves behind
ps_old() {
	base_world
	W+=([c.packetstream.state]=running [c.packetstream.id]=ps-old-id [c.packetstream.image]=packetstream/psclient:latest
		[c.packetstream.restart]=unless-stopped [c.packetstream.net]=$ps_old_name [c.packetstream.nets]=$ps_old_name
		[c.packetstream.dns]="$dns1 $dns_old" [c.packetstream.started]=t0
		["net.$ps_old_name.subnet"]=$ps_old_subnet ["net.$ps_old_name.bridge"]=$ps_old_bridge
		["net.$ps_old_name.ipv6"]=false ["net.$ps_old_name.icc"]=true
		["f:$ps_old_script"]=old-lock-script ["f:$ps_old_unit"]=old-lock-unit
		[enabled:packetstream-dns-lock.service]=1)
	save
	as_ps
}
hg_snapshot() { printf '%s|%s|%s' "$(get c.honeygain.id)" "$(get c.honeygain.state)" "$(get c.honeygain.image)"; }
# no call that changes the device names the other app
never_touches() { # APP
	local l
	while IFS= read -r l; do
		[[ ! $l =~ $mutating || $l != *"$1"* ]] ||
			{ bad "touched $1: ${l:0:140}"; return; }
	done <<<"$calls"
}

t "the three scripts on one stdin run exactly one main"
while IFS=' ' read -r sel want; do
	t "OPI_IN_APP=$sel on bash -s with all three scripts"
	[[ $sel != empty ]] || sel=
	if [[ $sel == unset ]]; then
		got=$(PATH='' "$BASH" -s -- status <"$ps_script" 2>&1)
	else
		got=$(OPI_IN_APP=$sel PATH='' "$BASH" -s -- status <"$ps_script" 2>&1)
	fi
	lines=
	while IFS= read -r l; do [[ $l != *': state '* ]] || lines+="${l%%:*} "; done <<<"$got"
	[[ $lines == "${want:+$want }" ]] || bad "state lines from '$lines', want '$want'"
done <<'EOF'
unset opi-honeygain
honeygain opi-honeygain
empty opi-honeygain
packetstream opi-packetstream
other
EOF

for v in evil '' '../honeygain' 'honeygain packetstream' Honeygain; do
	for m in status apply rollback supervise; do
		t "main refuses APP='$v' in $m"
		empty_pi
		: >"$log"
		got=$( (
			export WORLD=$world LOG=$log SCRIPT=$script STUBS=$stubs PASSWORD_SENTINEL=$password EMAIL_SENTINEL=$email
			export OPI_IN_HONEYGAIN_EMAIL=$email OPI_IN_HONEYGAIN_PASSWORD=$password OPI_IN_IMAGE=$img
			MODE=$m PATH='' "$BASH" -c 'source "$1"; source "$2"; APP=$3; main "$4" </dev/null' _ "$script" "$stubs" "$v" "$m"
		) 2>&1)
		rc=$?
		calls=$(<"$log")
		[[ $rc != 0 && $rc != 99 && -z $got ]] || bad "exit $rc, output: ${got//$'\n'/ | }"
		[[ -z $calls ]] || bad "called the device: ${calls:0:140}"
	done
done

for probe in 'main apply' 'had=none; restore_setup' 'had=none old_id= enabled=0; kept=1; unarm'; do
	t "an empty STATE_DIR removes nothing ($probe)"
	empty_pi
	: >"$log"
	(
		export WORLD=$world LOG=$log SCRIPT=$script STUBS=$stubs PASSWORD_SENTINEL=$password EMAIL_SENTINEL=$email
		export OPI_IN_HONEYGAIN_EMAIL=$email OPI_IN_HONEYGAIN_PASSWORD=$password OPI_IN_IMAGE=$img
		MODE=apply PATH='' "$BASH" -c 'source "$1"; source "$2"; STATE_DIR=; mode=apply; eval "$3" </dev/null' _ "$script" "$stubs" "$probe"
	) >/dev/null 2>&1
	calls=$(<"$log")
	for l in '|/change' '|/run.sh' '|/mode' '|/container.id' '|/health'; do
		[[ $(grep_calls 'io_rm|') != *"$l"* ]] || bad "io_rm of a path built from an empty STATE_DIR: $(grep_calls 'io_rm|')"
	done
done

# --- the shared network knows both apps ---------------------------------------------------------------
t "earn-net.sh names both apps and both old networks, and lists its variables"
got=$(PATH='' "$BASH" -c 'source "$1"; printf "%s\n" "${EARN_APPS[*]}" \
	"${HG_OLD_NET-}|${HG_OLD_BRIDGE-}|${HG_OLD_SUBNET-}" "${PS_OLD_NET-}|${PS_OLD_BRIDGE-}|${PS_OLD_SUBNET-}" \
	" ${EARN_VARS[*]-} "' _ "$earn" 2>&1)
mapfile -t e <<<"$got"
[[ " ${e[0]-} " == *' honeygain '* && " ${e[0]-} " == *' packetstream '* ]] || bad "EARN_APPS: ${e[0]-}"
[[ ${e[1]-} == "$old_name|$old_bridge|$old_subnet" ]] || bad "HG_OLD_* differ"
[[ ${e[2]-} == "$ps_old_name|$ps_old_bridge|$ps_old_subnet" ]] || bad "PS_OLD_* differ"
while IFS= read -r l; do
	[[ ! $l =~ ^([A-Z][A-Z0-9_]*)= || ${BASH_REMATCH[1]} == EARN_VARS ]] ||
		[[ ${e[3]-} == *" ${BASH_REMATCH[1]} "* ]] || bad "EARN_VARS lacks ${BASH_REMATCH[1]}"
done <"$earn"
t "both apps write the same ruleset, with the extra bridge"
a=$(PATH='' "$BASH" -c 'source "$1"; earn_ruleset' _ "$hg_script" 2>&1)
b=$(PATH='' "$BASH" -c 'source "$1"; earn_ruleset' _ "$ps_script" 2>&1)
[[ $a == "$b" ]] || bad "the ruleset depends on the app"
[[ $a == *"elements = { "*"\"br-pstream\""*" }"* ]] || bad "br-pstream is not in the bridge set"
for v in br-earn br-honeygain br-pstream; do
	[[ $a =~ iifname\ \"$v\"\ oifname\ \"$v\"\ drop ]] || bad "no drop between containers on $v"
done
for v in packetstream packetstream-next packetstream-previous; do
	t "a well shaped $v on $net_name does not stop Honeygain"
	deployed
	load
	W[c.$v.state]=exited W[c.$v.nets]=$net_name W[c.$v.net]=$net_name W[c.$v.dns]="$dns1 $dns2" W[c.$v.restart]=no
	save
	supervise
	[[ $rc == 99 && $(count_running) == 1 ]] || bad "exit $rc: the other app tripped the member check"
done
t "a Honeygain rollback keeps the lock while a PacketStream container exists off $net_name"
ps_old
as_hg
apply
change
rollback
is_state rolled-back
lock_kept

# --- the lock rule of restore_files (AC-048) --------------------------------------------------------
t "a rollback keeps an installed lock that loads, not the saved one"
empty_pi
deploy "$img"
IN[IMAGE]=$img_new
apply
change
put "f:$earn_dir/lock.nft" "$(file "$earn_dir/lock.nft")"$'\n# newer-nft'
put "f:$earn_dir/lock.sh" "$(file "$earn_dir/lock.sh")"$'\n# newer-sh'
tick 301
is_state rolled-back
[[ $(file "$earn_dir/lock.nft") == *'# newer-nft'* ]] || bad "the saved lock.nft was put over a loading one"
[[ $(file "$earn_dir/lock.sh") == *'# newer-sh'* ]] || bad "the saved lock.sh was put over a loading one"
[[ $(count_running) == 1 ]] || bad "$(count_running) running"
for v in nft sh; do
	t "a rollback restores the saved lock over a lock.$v that does not load"
	empty_pi
	deploy "$img"
	before=$(file "$earn_dir/lock.$v")
	IN[IMAGE]=$img_new
	apply
	change
	if [[ $v == nft ]]; then put "f:$earn_dir/lock.nft" sentinel-broken; else put "f:$earn_dir/lock.sh" 'exit 1'; fi
	tick 301
	is_state rolled-back
	[[ $(file "$earn_dir/lock.$v") == "$before" ]] || bad "lock.$v was not restored"
done
for v in lock.sh lock.nft; do
	t "a rollback never deletes $v, although none was saved"
	empty_pi
	deploy "$img"
	drop "f:$earn_dir/$v"
	apply
	change
	rollback
	is_state rolled-back
	[[ -v W[f:$earn_dir/$v] ]] || bad "$v was deleted"
done

# --- the live Honeygain deployment takes the new scripts as a repair -------------------------------
t "a deployment with the lock and run.sh of the previous script is a repair"
empty_pi
deploy "$img"
before=$(get c.honeygain.id)
[[ $(get c.honeygain.spec) == "$img|1" ]] || bad "the spec label changed: $(get c.honeygain.spec)"
r=$(file "$earn_dir/lock.nft")
r=${r//', "br-pstream"'/}
put "f:$earn_dir/lock.nft" "$r"
put "f:$sd/run.sh" previous-run-sh
check
says 'change repair'
no_writes
apply
says 'change repair'
change
confirm
exits 0
[[ $(get c.honeygain.id) != "$before" && -z $(get c.honeygain-previous.state) ]] || bad "no new container"
[[ $(file "$earn_dir/lock.nft") == *br-pstream* ]] || bad "the new lock was not installed"

# --- one change at a time, across both apps (AC-029) --------------------------------------------------
for v in changing awaiting-confirm; do
	t "a pending PacketStream change ($v) makes Honeygain busy"
	all=""
	old_pi
	put "f:$ps_sd/change/state" "$v"
	apply
	exits 13
	no_writes
	no_leak
done
for v in confirmed rolled-back rollback-failed; do
	t "a finished PacketStream change ($v) does not block"
	old_pi
	put "f:$ps_sd/change/state" "$v"
	apply
	exits 0
done
t "a pending PacketStream change does not stop a Honeygain confirm"
old_pi
apply
change
put "f:$ps_sd/change/state" changing
confirm
exits 0
for v in changing awaiting-confirm; do
	t "a pending Honeygain change ($v) makes PacketStream busy"
	as_hg
	empty_pi
	apply
	[[ $v == changing ]] || change
	as_ps
	apply
	exits 13
	no_writes
	t "a pending Tailscale change ($v) makes PacketStream busy"
	ps_empty
	put "f:$ts_state" "$v"
	apply
	exits 13
	no_writes
done
as_hg

# --- PacketStream through the same machinery, beside Honeygain (AC-034) ------------------------------
t "PacketStream install and confirm leave a running Honeygain alone"
empty_pi
deploy "$img"
snap=$(hg_snapshot)
as_ps
apply
exits 0
says 'change install'
never_touches honeygain
change
exits 0
is_state awaiting-confirm
never_touches honeygain
((${W[slept]:-0} >= 60)) || bad "settle window ${W[slept]:-0} s"
[[ $calls == *'io_sleep|60'* ]] || bad "PacketStream settles for settle_secs: $(grep_calls io_sleep)"
confirm
exits 0
is_state confirmed
never_touches honeygain
[[ $(get c.packetstream.spec) == "$ps_img|1" && $(get c.packetstream.state) == running ]] || bad "no PacketStream container"
apply
says 'change none'
check
says 'change none'
says 'usage peak-mib unknown'
for k in "${!W[@]}"; do
	[[ $k != f:*packetstream* ]] || { v=$(fdata "${k#f:}"); [[ ${v,,} != *honeygain-deploy/change/run* && $v != *"$ps_cid"* ]] || bad "${k#f:} holds the CID or a Honeygain path"; }
	[[ $k != f:/etc/systemd/system/opi-packetstream* ]] || { v=$(fdata "${k#f:}"); [[ ${v,,} != *honeygain* ]] || bad "${k#f:} names Honeygain"; }
done
[[ $(hg_snapshot) == "$snap" ]] || bad "Honeygain changed: $(hg_snapshot)"
as_hg
check
says 'change none'
says 'health running restarts 0 oom no lock present'
t "app_preflight refuses at the end of preflight"
ps_empty
put missing:ps-extra 1
check
exits 10
says 'preflight fail memory'
apply
exits 10
no_writes
as_hg
t "Honeygain still settles for 20 s"
empty_pi
apply
change
[[ $calls == *'io_sleep|20'* ]] || bad "got: $(grep_calls io_sleep)"
for end in failing missed; do
	t "a PacketStream first install that ends $end leaves Honeygain, its network and the lock"
	empty_pi
	deploy "$img"
	snap=$(hg_snapshot)
	as_ps
	[[ $end == missed ]] || put "badimg:$ps_img" exit
	apply
	change
	never_touches honeygain
	[[ $end == failing ]] || tick 301
	is_state rolled-back
	never_touches honeygain
	[[ -z $(get c.packetstream.state)$(get c.packetstream-next.state) ]] || bad "a PacketStream container is left"
	[[ $(hg_snapshot) == "$snap" && -n $(get "net.$net_name.subnet") ]] || bad "Honeygain or its network changed"
	lock_kept
	as_hg
done
t "a PacketStream takeover rollback returns to packetstream-net"
ps_old
apply
says 'change takeover'
change
tick 301
is_state rolled-back
[[ $(get c.packetstream.id) == ps-old-id && $(get c.packetstream.state) == running &&
	$(get c.packetstream.restart) == no && $(get c.packetstream.net) == "$ps_old_name" ]] ||
	bad "the old PacketStream container is not back"
[[ $(file "$ps_sd/mode") == "restored $dns1 $dns_old"* ]] || bad "mode is '$(file "$ps_sd/mode")'"
[[ -n $(get active:opi-packetstream.service) ]] || bad "not supervised"
t "a PacketStream takeover retires its own old network, unit and chain only"
ps_old
put "f:$old_script" honeygain-old-script
apply
change
confirm
exits 0
is_state confirmed
load
[[ ! -v W[f:$ps_old_script] && ! -v W[f:$ps_old_unit] && -z ${W[net.$ps_old_name.subnet]-} ]] ||
	bad "the old PacketStream deployment is left"
[[ -v W[f:$old_script] ]] || bad "Honeygain's old lock script was removed"
[[ $calls == *"|-s|$ps_old_subnet|-j|PACKETSTREAM-DNS"* && $calls != *HONEYGAIN-DNS* ]] ||
	bad "chain: $(grep_calls io_iptables)"
as_hg
t "a Honeygain change beside PacketStream leaves it alone"
ps_empty
apply
change
confirm
snap=$(get c.packetstream.id)
as_hg
apply
never_touches packetstream
change
never_touches packetstream
confirm
never_touches packetstream
IN[IMAGE]=$img_new
apply
change
tick 301
never_touches packetstream
[[ $(get c.packetstream.id) == "$snap" && $(get c.packetstream.state) == running ]] || bad "PacketStream changed"

# --- image pruning is by repository, with the real io_images -----------------------------------------
for pair in "$hg_script honeygain" "$ps_script packetstream"; do
	read -r s want <<<"$pair"
	t "io_images of $want lists sudtanj/$want only"
	got=$(PATH='' "$BASH" -c 'source "$1"; timeout() { printf "%s\n" "sudtanj/honeygain 0.9.0 sha256:aa" \
		"sudtanj/packetstream 2.5.2 sha256:bb" "packetstream/psclient latest sha256:cc" "sudtanj/tailscale 1.0.0 sha256:dd"; }
		io_images' _ "$s" 2>&1)
	d=aa
	[[ $want == honeygain ]] || d=bb
	[[ $got == "docker.io/sudtanj/$want@sha256:$d" ]] || bad "got: ${got//$'\n'/ | }"
done

# --- run.sh as a unit starts it: empty environment, nounset ------------------------------------------
# unit_by_runsh ARGS...: the installed run.sh without its call of main, the fake device, then main ARGS
unit_by_runsh() {
	local r
	r=$(file "$sd/change/run.sh")
	printf '%s\n' "${r%main \"\$@\"*}" >"$dir/$id.runsh"
	: >"$log"
	: >"$world.units"
	(
		exec -c "$BASH" --noprofile --norc -c 'PATH=; WORLD=$3 LOG=$4 SCRIPT=$5 STUBS=$2 PASSWORD_SENTINEL=$6 EMAIL_SENTINEL=$7 MODE=$8
			export WORLD LOG SCRIPT STUBS PASSWORD_SENTINEL EMAIL_SENTINEL MODE
			source "$1"; source "$2"; shift 7; set -u; main "$@" </dev/null' \
			_ "$dir/$id.runsh" "$stubs" "$world" "$log" "$script" "$password" "$email" "$@"
	) >"$outf" 2>&1
	rc=$?
	out=$(<"$outf")
	calls=$(<"$log")
	load
	check_invariants "$1" "$out"
}
for who in hg ps; do
	for m in change rollback 'rollback boot' supervise; do
		t "$who: run.sh $m with an empty environment and set -u"
		if [[ $who == hg ]]; then old_pi; else ps_old; fi
		apply
		exits 0
		case $m in
		change)
			unit_by_runsh change
			exits 0
			is_state awaiting-confirm
			;;
		supervise)
			change
			confirm
			put ticks 0
			put max_ticks 1
			unit_by_runsh supervise
			exits 99
			drop max_ticks
			;;
		*)
			change
			unit_by_runsh $m
			exits 11
			is_state rolled-back
			;;
		esac
	done
done
as_hg

# --- 023 follow-up L1: arming that fails during a takeover puts everything back ----------------------
for knob in opi-honeygain-rollback.timer opi-honeygain-boot.service opi-earn-lock.service; do
	t "takeover: arming fails at $knob and nothing new stays"
	all=""
	old_pi
	put "nounit:$knob" 1
	apply
	exits 11
	is_state rolled-back
	load
	[[ ! -v W[f:$u.service] && ! -v W[f:$sd/run.sh] ]] || bad "the new unit or run.sh stays"
	[[ -z ${W[enabled:opi-earn-lock.service]-} ]] || bad "opi-earn-lock.service stays enabled"
	[[ -z ${W[enabled:opi-honeygain.service]-}${W[enabled:opi-honeygain-boot.service]-} ]] || bad "a unit stays enabled"
	[[ $(get c.honeygain.id) == old-container-id && $(get c.honeygain.state) == running &&
		$(get c.honeygain.restart) == unless-stopped ]] || bad "the old container changed"
	[[ $(file "$old_script") == old-lock-script && -n ${W[enabled:honeygain-dns-lock.service]-} ]] ||
		bad "the old lock changed"
	no_leak
done
t "takeover: arming fails and the files saved before it go back"
old_pi
put "f:$sd/run.sh" earlier-run-sh
put "f:$u.service" earlier-unit
put nounit:opi-honeygain-rollback.timer 1
apply
exits 11
[[ $(file "$sd/run.sh") == earlier-run-sh && $(file "$u.service") == earlier-unit ]] || bad "the saved copies did not go back"
t "takeover: failed arming keeps the lock unit that PacketStream uses"
old_pi
load
W[c.packetstream.state]=running W[c.packetstream.nets]=$net_name W[c.packetstream.net]=$net_name
W[c.packetstream.dns]="$dns1 $dns2" W[c.packetstream.restart]=no
W["net.$net_name.subnet"]=$net_cidr W["net.$net_name.bridge"]=$net_bridge W["net.$net_name.ipv6"]=false
W["net.$net_name.icc"]=false W[enabled:opi-earn-lock.service]=1
save
put nounit:opi-honeygain-rollback.timer 1
apply
exits 11
load
[[ -n ${W[enabled:opi-earn-lock.service]-} && -v W[f:$earn_dir/lock.sh] ]] || bad "PacketStream lost its lock at boot"

# --- 023 follow-up L2: an uplink that changes between the lock load and the supervisor --------------
for up in 'end0 wwan0' wwan0; do
	t "uplinks become '$up' after the lock loaded, before supervise"
	deployed
	lock_unit
	put uplinks "$up"
	supervise
	[[ $(get table) == *'uplinks { "wwan0" }'* ]] || bad "the new uplink is not in the table"
	[[ $up == *end0* || $(get table) != *'uplinks { "end0" }'* ]] || bad "the old uplink stays in the table"
	[[ $rc == 99 && $(count_running) == 1 ]] || bad "exit $rc, $(count_running) running"
done

# --- 023 follow-up L4: the bridge-nf sysctls are part of the lock ------------------------------------
t "supervise stops the container when the bridge-nf sysctls go off"
all=""
deployed
put ev:3 brnf
supervise
[[ $(count_running) == 0 && $rc != 0 && $rc != 99 ]] || bad "exit $rc, $(count_running) running"
[[ $calls == *'io_ctr_stop|honeygain|1'* ]] || bad "without the lock there is no wind down: $(grep_calls io_ctr_stop)"
no_leak
t "supervise does not start a container while the bridge-nf sysctls are off"
deployed
put c.honeygain.state exited
put brnf_off 1
supervise
[[ $(count_running) == 0 && $calls != *'io_ctr_start|'* ]] || bad "started without bridge filtering"
t "the real io_br_netfilter live reads both sysctls and loads nothing"
want=0
for v in iptables ip6tables; do
	x=
	{ read -r x <"/proc/sys/net/bridge/bridge-nf-call-$v"; } 2>/dev/null
	[[ $x == 1 ]] || want=1
done
got=$(PATH='' "$BASH" -c 'source "$1"; timeout() { echo ran; }; io_br_netfilter live; echo $?' _ "$hg_script" 2>&1)
[[ $got == "$want" ]] || bad "got '${got//$'\n'/ | }', want '$want'"
f=$(PATH='' "$BASH" -c 'source "$1"; declare -f io_br_netfilter' _ "$hg_script" 2>&1)
[[ $f == *live* && $f == *ip6tables* ]] || bad "io_br_netfilter has no live check of both sysctls"

# --- the job blocks of .github/workflows/opi-honeygain.yml (023 S4; AC-011, 028, 030, 031, 034) -----------
# The golden copy's run: blocks run as the job runs them: an empty PATH, only the keys DILU_KEYS lists (the OAuth
# secret only with DILU_TAILNET_PASS_KEY=1), dilu-ssh and dilu's private curl as functions, and a fake clock.
#
# INTERFACE the workflow must provide
#   steps     1 the guard (run:, its env: holds the github.* values), checkout, the step that calls dilu-ssh, cleanup
#   values    HONEYGAIN_EMAIL, HONEYGAIN_PASSWORD, HONEYGAIN_DEVICE move into unexported variables and the
#             originals are unset before any program starts. Both modes need email and password. A device name is
#             empty or [A-Za-z0-9._-]{1,56}. A refused value is named by its key, before any connection.
#   http      only /usr/local/libexec/dilu/curl, called directly, with --max-time; no credential in its argv
#   image     as opi-tailscale.yml does, for sudtanj/honeygain:current, any x.y.z: prints
#             "opi-honeygain: image <x.y.z> sha256:<64 hex>" and sends OPI_IN_IMAGE
#             docker.io/sudtanj/honeygain:<x.y.z>@sha256:<64 hex>
#   ssh       first --command "sudo -k -S -p '' true" with only the password on stdin; then check, or apply,
#             status and confirm ID, or rollback and status, as "bash -s -- MODE [ID]" with no client address
#   stdin     password, OPI_IN_* lines (Honeygain values for apply only), OPI_BEGIN, earn-net.sh then honeygain.sh
#   waits     sleep N or read -t N, 10 s between status connections, at most 8 minutes
#   output    script grammar lines without the change ID, known dilu-ssh error lines, and "opi-honeygain: ..." lines
golden=$root/tests/golden/opi-honeygain.yml
jobf=$dir/$id.job
guardf=$dir/$id.guard
jstubs=$dir/$id.jstubs
jlogf=$dir/$id.jlog
jio=$dir/$id.io

IFS= read -r -d '' jbody <<'EOF'
jl() { printf '%s\n' "$*" >>"$JLOG"; }
command_not_found_handle() { jl "NOTFOUND $*"; return 127; }
# the clock: a wait costs no real time, moves SECONDS and is bounded so that an endless poll ends
jwait() {
	local n=${1%%.*} l w=0
	jl "WAIT $n"
	SECONDS=$((SECONDS + n))
	while IFS= builtin read -r l; do [[ $l != WAIT* ]] || ((++w)); done <"$JLOG"
	((w < 150)) || { jl RUNAWAY; exit 99; }
}
sleep() { jwait "$1"; }
read() {
	local a t= u= prev=
	for a; do
		[[ $prev != t ]] || t=$a
		prev=
		case $a in
		-*u*) u=1 ;;
		-*t) prev=t ;;
		-*t[0-9]*) t=${a##*t} ;;
		esac
	done
	if [[ -n $t && -z $u ]]; then
		jwait "$t"
		return 142
	fi
	builtin read "$@"
}
# leaks WHERE: no program may inherit a secret, and the Honeygain keys are gone once the first one starts
leaks() {
	local e v
	e=$(export -p)
	for v in "$J_S1$J_S2" mail-sentinel hgpw-sentinel device-sentinel; do
		[[ $e != *"$v"* ]] || jl "SECRETENV $1 $v"
	done
	[[ ! -v HONEYGAIN_EMAIL && ! -v HONEYGAIN_PASSWORD && ! -v HONEYGAIN_DEVICE ]] || jl "HGKEYLEFT $1"
}
# argv WHERE TEXT
argv() {
	local v
	for v in "$J_S1$J_S2" mail-sentinel hgpw-sentinel device-sentinel; do
		[[ $2 != *"$v"* ]] || jl "SECRETARGV $1 $v"
	done
}
/usr/local/libexec/dilu/curl() {
	local args=("$@") i a url= bounded= l text
	local headers= include= failing= status=200 hdrs=
	leaks curl
	argv curl "$*"
	[[ "$*" != *tok-sentinel* ]] || jl "SECRETARGV curl token"
	for ((i = 0; i < ${#args[@]}; i++)); do
		a=${args[i]}
		case $a in
		https://* | http://*) url=$a ;;
		--max-time* | -m | -m[0-9]*) bounded=1 ;;
		-i | --include) include=1 ;;
		-f | --fail | --fail-with-body) failing=1 ;;
		-H | --header) headers+=${args[i + 1]}$'\n' ;;
		-K | --config)
			a=${args[i + 1]}
			[[ $a != - ]] || a=/dev/stdin
			text=$(<"$a")
			headers+=$text$'\n'
			;;
		esac
	done
	[[ -n $bounded ]] || jl NOMAXTIME
	[[ $1 == -q && " $* " == *" --noproxy * "* && " $* " == *" --proto =https "* && " $* " == *" --tlsv1.2 "* &&
		" $* " == *" --max-redirs 0 "* ]] || jl BADCURL
	[[ -z ${F_curlrc-} ]] || { echo "curl: (22) stderr-sentinel" >&2; jl "CURL fail"; return "$F_curlrc"; }
	case ${url%%\?*} in
	https://auth.docker.io/token | https://registry-1.docker.io/*)
		[[ "$* $headers" != *tok-sentinel-1* && "$* $headers" != *"$J_S2"* ]] || jl SECRETREGISTRY
		if [[ $url == https://auth.docker.io/* ]]; then
			jl "CURL regtoken"
			[[ "$url $*" == *service=registry.docker.io* && "$url $*" == *scope=repository:sudtanj/honeygain:pull* ]] || jl BADSCOPE
			status=${F_REG_TSTATUS-200}
			text=${F_REG_TOKEN-'{"token":"regpull-sentinel","access_token":"regpull-sentinel","expires_in":300}'}
		else
			jl "CURL manifest $url"
			[[ "$headers" == *"Bearer regpull-sentinel"* ]] || jl NOREGTOKEN
			status=${F_REG_STATUS-200}
			# a client that does not accept an index gets a single-platform manifest, which has no annotation
			if [[ "$headers" == *application/vnd.oci.image.index.v1+json* ]]; then
				text=$F_REG_BODY
				[[ -z $F_REG_DIGEST ]] || hdrs="docker-content-digest: $F_REG_DIGEST"$'\r\n'
			else
				text='{"schemaVersion":2,"config":{},"layers":[]}'
				hdrs="docker-content-digest: sha256:$J_S2"$'\r\n'
			fi
		fi
		;;
	https://api.tailscale.com/api/v2/oauth/token)
		jl "CURL token"
		text=${F_token-'{"access_token": "tok-sentinel-1", "token_type": "Bearer", "expires_in": 3600}'}
		;;
	https://api.tailscale.com/api/v2/tailnet/-/devices)
		jl "CURL devices"
		text=${F_DEV-}
		while IFS= builtin read -r l; do
			[[ $l == 'SSH '* ]] || continue
			l=${l#SSH }
			a=F_DEV_after_${l%% *}
			[[ ! -v $a ]] || text=${!a}
		done <"$JLOG"
		;;
	*) jl CURLBAD; return 22 ;;
	esac
	if [[ $failing && $status != 2* ]]; then return 22; fi
	[[ -z $include ]] || text="HTTP/2 $status "$'\r\n'"content-type: application/vnd.oci.image.index.v1+json"$'\r\n'"$hdrs"$'\r\n'$text
	printf '%s\n' "$text"
}
dilu-ssh() {
	local host= port= user= cmd= mode=unknown cid= n=1 seq=1 l in= v
	leaks dilu-ssh
	while (($#)); do
		case $1 in
		--host) host=$2; shift ;;
		--port) port=$2; shift ;;
		--user) user=$2; shift ;;
		--command) cmd=$2; shift ;;
		*) jl "BADARG" ;;
		esac
		shift
	done
	IFS= builtin read -r -d '' in || true
	if [[ $cmd == "sudo -k -S -p '' true" ]]; then
		mode=probe
	elif [[ $cmd =~ bash\ -s\ --\ ([a-z]+)(\ ([0-9a-f]{16}))? ]]; then
		mode=${BASH_REMATCH[1]} cid=${BASH_REMATCH[3]}
	fi
	while IFS= builtin read -r l; do
		[[ $l != 'SSH '* ]] || ((++seq))
		[[ $l != "SSH $mode "* ]] || ((++n))
	done <"$JLOG"
	jl "SSH $mode host=$host port=$port user=$user id=$cid key=${DILU_SSH_HOST_KEY-}"
	printf '%s' "$in" >"$JIO.stdin.$seq"
	printf '%s' "$cmd" >"$JIO.cmd.$seq"
	argv dilu-ssh "$host $port $user $cmd"
	[[ ! -v OPI_SSH_PASSWORD ]] || jl PASSWORDLEFT
	[[ ${DILU_SSH_PASSWORD-} == "${J_PW-}" && ${DILU_SSH_PASSWORD@a} == *x* ]] || jl BADPW
	v=F_out_${mode}_$n
	[[ -v $v ]] || v=F_out_$mode
	if [[ -v $v ]]; then
		printf '%s\n' "${!v}"
	else
		case $mode in
		check) printf 'opi-honeygain: %s\n' 'preflight pass' 'change replace' 'note credentials-not-compared' 'version deployed 0.8.0' 'version target 0.9.0' ;;
		apply) printf 'opi-honeygain: %s\n' 'preflight pass' 'change replace' 'version target 0.9.0' "state changing change $J_ID" ;;
		status) printf 'opi-honeygain: %s\n' 'health running restarts 0 oom no lock present' "state awaiting-confirm change $J_ID" ;;
		confirm) printf 'opi-honeygain: state confirmed change %s\n' "$cid" ;;
		esac
	fi
	v=F_err_${mode}_$n
	[[ -v $v ]] || v=F_err_${mode}
	[[ ! -v $v ]] || printf '%s\n' "${!v}" >&2
	v=F_rc_${mode}_$n
	[[ -v $v ]] || v=F_rc_$mode
	return "${!v-0}"
}
EOF
printf '%s\n' "$jbody" >"$jstubs"

# steps of the golden file: SENV[n] holds "NAME: value" lines, SRUN[n] the dedented run: block
declare -a G=() SENV=() SRUN=()
if [[ -f $golden ]]; then
	mapfile -t G <"$golden"
	ns=0 part=
	for l in "${G[@]}"; do
		if [[ $l == '      - '* ]]; then
			((++ns))
			part=
		elif [[ $l == '        env:' ]]; then
			part=env
		elif [[ $l == '        run: |' ]]; then
			part=run
		elif [[ $part == env && $l =~ ^\ {10}([A-Za-z_][A-Za-z0-9_]*):\ +(.*)$ ]]; then
			SENV[ns]+="${BASH_REMATCH[1]}: ${BASH_REMATCH[2]}"$'\n'
		elif [[ $part == run && (-z $l || $l == '          '*) ]]; then
			SRUN[ns]+=${l:10}$'\n'
		else
			part=
		fi
	done
fi
mstep=0
for i in "${!SRUN[@]}"; do [[ ${SRUN[i]} != *dilu-ssh* ]] || mstep=$i; done

# GH: what GitHub puts into ${{ }}
declare -A GH=() ME=() E=()
greset() {
	GH=([github.ref]=refs/heads/main [github.event_name]=workflow_dispatch [github.actor]=sentinelowner
		[github.triggering_actor]=sentinelowner [github.repository_owner]=sentinelowner [inputs.mode]=check
		[secrets.BWS_ACCESS_TOKEN]=bws-sentinel)
}
# step_env N: ME gets the env: of step N with every ${{ }} replaced
step_env() {
	local line k v
	ME=()
	while IFS= read -r line; do
		[[ -n $line ]] || continue
		k=${line%%:*} v=${line#*: }
		if [[ $v =~ ^\$\{\{\ *([a-zA-Z0-9_.]+)\ *\}\}$ ]]; then
			[[ -v GH[${BASH_REMATCH[1]}] ]] || bad "env $k uses an unexpected expression: $v"
			v=${GH[${BASH_REMATCH[1]}]-}
		else
			v=${v#[\"\']} v=${v%[\"\']}
		fi
		ME[$k]=$v
	done <<<"${SENV[$1]-}"
}

jsecret=tskey-client-kSENTINELCLIENT-sentinelsecretvalue
jpw=password-sentinel
# the sentinels a leak check looks for; the address is joined so that tests/public.sh sees none
jmail=mail-sentinel
jmail+=@example.invalid
jhgpw='hgpw-sentinel $x "y" \z *;$(reboot)'
jdevice=device-sentinel
jhost=sentinelhost
juser=sentineluser
jtag=tag:sentineltag
jkey='ssh-ed25519 AAAAsentinelkey'
jnode=nSENTINELNODE1
jnode2=nSENTINELNODE2
jnet=100
jip=$jnet.101.102.103
jip2=$jnet.99.98.97
jida=aaaaaaaaaaaaaaaa
jidb=bbbbbbbbbbbbbbbb
# what current resolves to; its digest is not one of the change IDs
rdig=sha256:$(printf '0123456789abcdef%.0s' {1..4})
pin_line=docker.io/sudtanj/honeygain:0.9.0@$rdig
# index VERSION: the manifest index as the registry returns it
index() {
	printf '{\n  "schemaVersion": 2,\n  "mediaType": "application/vnd.oci.image.index.v1+json",\n  "manifests": [\n    {"digest": "sha256:%s", "platform": {"architecture": "arm64", "os": "linux"}}\n  ],\n  "annotations": {\n    "org.opencontainers.image.version": "%s"\n  }\n}' "$hex_a" "$1"
}
errline='^dilu-ssh: error\[(usage|auth|hostkey|tunnel|ssh|status|lost|internal)\]: [A-Za-z0-9_ ,;-]{1,100}$'
own='^opi-honeygain: [A-Za-z0-9_ ,;:()?.=-]{1,120}$'

# dev ID HOSTNAME TAGS IPV4 [AUTHORIZED] [EXPIRES] [KEY_EXPIRY_DISABLED] [CONNECTED]: one device of the API
dev() {
	local t= a=
	[[ -z $3 ]] || t=$',\n      "tags": ["'"${3//,/\",\"}"'"]'
	[[ ${5-true} == - ]] || a=$'\n      "authorized": '"${5-true},"
	printf '    {\n      "addresses": ["fd7a:115c:a1e0::1","%s"],%s\n      "connectedToControl": %s,\n      "expires": "%s",\n      "hostname": "%s",\n      "keyExpiryDisabled": %s,\n      "name": "%s.sentinel-net.example.test",\n      "id": "100%s",\n      "nodeId": "%s"%s\n    }' \
		"$4" "$a" "${8-true}" "${6-2099-01-01T00:00:00Z}" "$2" "${7-false}" "$2" "${#1}" "$1" "$t"
}
devs() {
	local IFS=,
	printf '{\n  "devices": [\n%s\n  ]\n}' "$*"
}
pi_dev() { dev "${1-$jnode}" "$jhost" "$jtag" "${2-$jip}" "${@:3}"; }
other_dev() { dev nSENTINELOTHER sentinelother tag:sentinelother "$jnet.111.112.113"; }

jreset() {
	greset
	E=([HONEYGAIN_EMAIL]=$jmail [HONEYGAIN_PASSWORD]=$jhgpw [HONEYGAIN_DEVICE]=$jdevice
		[TAILSCALE_OAUTH_CLIENT_SECRET]=$jsecret [OPI_TS_TAGS]=$jtag [OPI_TS_HOSTNAME]=$jhost
		[OPI_SSH_USER]=$juser [OPI_SSH_PASSWORD]=$jpw)
	unset "${!F_@}"
	F_DEV=$(devs "$(other_dev)" "$(pi_dev)")
	F_REG_BODY=$(index 0.9.0)
	F_REG_DIGEST=$rdig
}

# jrun [MODE]: the dilu-ssh step. Sets jrc, jout, jlog, seq (SSH modes without the password probes).
jrun() {
	local k v l
	GH[inputs.mode]=${1-check}
	step_env "$mstep"
	: >"$jlogf"
	(
		unset ALL_PROXY all_proxy TZ "${!OPI_@}" "${!HONEYGAIN_@}" TAILSCALE_OAUTH_CLIENT_SECRET DILU_SSH_PASSWORD DILU_SSH_HOST_KEY
		for k in "${!ME[@]}"; do export "$k=${ME[$k]}"; done
		for k in ${ME[DILU_KEYS]-}; do
			k=${k%\?}
			[[ -v E[$k] ]] || continue
			[[ $k != TAILSCALE_OAUTH_CLIENT_SECRET || ${ME[DILU_TAILNET_PASS_KEY]-} == 1 ]] || continue
			export "$k=${E[$k]}"
		done
		for k in ALL_PROXY all_proxy; do [[ -z ${E[$k]-} ]] || export "$k=${E[$k]}"; done
		for v in "${!F_@}"; do export "$v"; done
		# the secret reaches the stubs in two halves, so that their own variables never look like a leak
		export JLOG=$jlogf JIO=$jio BASH_ENV=$jstubs J_S1=tskey-client- J_S2=${jsecret#tskey-client-} \
			J_PW=${E[OPI_SSH_PASSWORD]-} J_ID=$jida
		PATH='' "$BASH" --noprofile --norc -euo pipefail "$jobf"
	) >"$outf" 2>&1
	jrc=$?
	jout=$(<"$outf")
	jlog=$(<"$jlogf")
	seq=
	local nssh=0 fresh=0
	while IFS= read -r l; do
		case $l in
		'CURL devices') fresh=1 ;;
		'SSH '*)
			((fresh)) || bad "a connection without a device lookup since the last one: ${l%% host=*}"
			fresh=0
			((++nssh != 1)) || [[ $l == 'SSH probe '* ]] || bad "the first connection must be the sudo probe: ${l%% host=*}"
			[[ $l == 'SSH probe '* ]] || { l=${l#SSH }; seq+=${seq:+ }${l%% *}; }
			;;
		NOTFOUND* | SECRET* | HGKEYLEFT* | NOMAXTIME | BADPW | PASSWORDLEFT | CURLBAD | BADCURL | BADARG | BADSCOPE | NOREGTOKEN | RUNAWAY) bad "$l" ;;
		esac
	done <<<"$jlog"
	while IFS= read -r l; do
		[[ -z $l ]] && continue
		[[ $l =~ $grammar || $l =~ $errline || $l =~ $own ]] || bad "output line outside the allowed forms: ${l:0:160}"
	done <<<"$jout"
	v=${jout,,}
	[[ $v != *sentinel* && $jout != *"$jnet.1"* && $jout != *"$jnet.9"* && $jout != *fd7a:* ]] ||
		bad "a value reached the public log: ${jout//$'\n'/ | }"
	# whoever reads a change ID in the log can pose as the node that runs that change
	[[ $jout != *"$jida"* && $jout != *"$jidb"* ]] || bad "a change ID reached the public log: ${jout//$'\n'/ | }"
}
green() { [[ $jrc == 0 ]] || bad "exit $jrc, expected 0; calls: $seq; output: ${jout//$'\n'/ | }"; }
red() { [[ $jrc != 0 && $jrc != 99 && $jrc != 127 ]] || bad "exit $jrc, expected a failure; calls: $seq; output: ${jout//$'\n'/ | }"; }
modes() { [[ $seq == "$*" ]] || bad "connections should be '$*', were '$seq'; output: ${jout//$'\n'/ | }"; }
nossh() { [[ $jlog != *'SSH '* ]] || bad "connected although it must not: $seq"; }
nconn() {
	local l n=0
	while IFS= read -r l; do [[ $l != 'SSH '* ]] || ((++n)); done <<<"$jlog"
	REPLY=$n
}
jsays() { [[ $'\n'$jout$'\n' == *$'\n'"opi-honeygain: $1"$'\n'* ]] || bad "no line '$1': ${jout//$'\n'/ | }"; }
# lines PATTERN: REPLY counts the log lines that match the glob
lines() {
	local l n=0
	while IFS= read -r l; do [[ $l != $1 ]] || ((++n)); done <<<"$jlog"
	REPLY=$n
}
hosts_of() {
	local l out=
	while IFS= read -r l; do
		[[ $l != "SSH $1 "* ]] || { l=${l#*host=}; out+=${out:+ }${l%% *}; }
	done <<<"$jlog"
	REPLY=$out
}
# stdin_of N: the Nth connection's stdin (1 is the first)
stdin_of() {
	REPLY=
	IFS= read -r -d '' REPLY <"$jio.stdin.$1" || true
}
# conn MODE: the number of the first connection of that mode, 0 when none
conn() {
	local l n=0
	while IFS= read -r l; do
		[[ $l == 'SSH '* ]] || continue
		((++n))
		[[ $l != "SSH $1 "* ]] || { REPLY=$n; return; }
	done <<<"$jlog"
	REPLY=0
}
# each_conn: sets REPLY to "MODE N" lines, one per connection
each_conn() {
	local l n=0 out=
	while IFS= read -r l; do
		[[ $l == 'SSH '* ]] || continue
		l=${l#SSH }
		out+="${l%% *} $((++n))"$'\n'
	done <<<"$jlog"
	REPLY=${out%$'\n'}
}

# the guard and the step that reaches the Pi; run only when the golden file exists
job_cases() {
	local d56 sent want head got_script earn_text app_text all m n k v l w rc eats rest args cmd
	printf '%s' "${SRUN[1]-}" >"$guardf"
	jobsrc=${SRUN[mstep]-}
	printf '%s' "$jobsrc" >"$jobf"

	t "job: the golden file has a guard step and one dilu-ssh step"
	((mstep > 1)) || bad "no run: block after the first step calls dilu-ssh"
	[[ $jobsrc == *scripts/opi/earn-net.sh*scripts/opi/honeygain.sh* ]] ||
		bad "the step must send scripts/opi/earn-net.sh and then scripts/opi/honeygain.sh"
	[[ $jobsrc != *SSH_CONNECTION* ]] || bad "the script takes no client address"

	# --- the guard step (AC-028) ---------------------------------------------------------------------------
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
		jlog=$(<"$jlogf")
		seq=
		[[ -z $jlog ]] || bad "the guard step ran something: $jlog"
		[[ $jout != *sentinel* ]] || bad "the guard printed a value: $jout"
	}
	t "job guard: an owner dispatch on main passes"
	greset
	guard
	green
	while IFS='|' read -r what key value; do
		t "job guard: $what fails"
		greset
		GH[$key]=$value
		guard
		red
	done <<'EOF'
another branch|github.ref|refs/heads/sentinel
a tag named main|github.ref|refs/tags/main
a push|github.event_name|push
a schedule|github.event_name|schedule
a bot actor|github.actor|github-actions[bot]
another triggering actor|github.triggering_actor|sentinelintruder
an empty actor|github.actor|
EOF
	t "job guard: an empty owner with empty actors fails"
	greset
	for k in github.actor github.triggering_actor github.repository_owner; do GH[$k]=; done
	guard
	red

	# --- values from Bitwarden (AC-011, AC-012) ------------------------------------------------------------
	# refused_key KEY: red in both modes before any connection, naming the key
	refused_key() {
		local m
		for m in check apply; do
			jrun "$m"
			red
			nossh
			[[ $jout == *"$1"* ]] || bad "$m: the message must name $1: ${jout//$'\n'/ | }"
		done
	}
	for k in HONEYGAIN_EMAIL HONEYGAIN_PASSWORD TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_SSH_USER OPI_SSH_PASSWORD; do
		t "job: $k missing"
		jreset
		unset 'E[$k]'
		refused_key "$k"
		t "job: $k empty"
		jreset
		E[$k]=
		refused_key "$k"
	done
	for k in HONEYGAIN_EMAIL HONEYGAIN_PASSWORD HONEYGAIN_DEVICE TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS \
		OPI_TS_HOSTNAME OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_HOST_KEY OPI_SSH_PORT; do
		t "job: newline in $k"
		jreset
		E[$k]=${E[$k]-x}$'\nOPI_BEGIN'
		refused_key "$k"
	done
	d56=$(printf 'd%.0s' {1..56})
	for v in "${d56}d" 'device-sentinel two' 'device-sentinel;x' 'device-sentinel$(id)' 'device-sentinél' 'device-sentinel/x'; do
		t "job: device name '${v:0:60}' is refused"
		jreset
		E[HONEYGAIN_DEVICE]=$v
		refused_key HONEYGAIN_DEVICE
	done
	for v in d "$d56" 'Sentinel_1.a-b'; do
		t "job: device name of ${#v} characters is accepted"
		jreset
		E[HONEYGAIN_DEVICE]=$v
		jrun apply
		green
		conn apply
		stdin_of "$REPLY"
		[[ $REPLY == *$'\n'"OPI_IN_HONEYGAIN_DEVICE=$v"$'\n'* ]] || bad "the name was not sent"
	done
	for v in unset empty; do
		t "job: an $v device name leaves the Pi's host name to the script"
		jreset
		if [[ $v == unset ]]; then unset 'E[HONEYGAIN_DEVICE]'; else E[HONEYGAIN_DEVICE]=; fi
		jrun apply
		green
		conn apply
		stdin_of "$REPLY"
		[[ $REPLY != *OPI_IN_HONEYGAIN_DEVICE=?[A-Za-z0-9]* ]] || bad "a device name was sent"
	done
	while IFS='|' read -r k v; do
		t "job: malformed $k '$v'"
		jreset
		E[$k]=$v
		refused_key "$k"
	done <<'EOF'
TAILSCALE_OAUTH_CLIENT_SECRET|tskey-auth-sentinel
OPI_TS_TAGS|sentineltag
OPI_TS_TAGS|tag:sentineltag,
OPI_SSH_USER|-sentinel
OPI_SSH_USER|sentinel user
OPI_SSH_PORT|0
OPI_SSH_PORT|65536
OPI_TS_HOSTNAME|-sentinel
OPI_TS_HOSTNAME|sentinel.host
EOF
	for k in ALL_PROXY all_proxy; do
		t "job: $k set is refused before any request"
		jreset
		E[$k]=socks5://sentinel:1055
		jrun apply
		red
		nossh
		[[ $jout == *ALL_PROXY* && $jlog != *CURL* ]] || bad "a request went out with a proxy set, or it is not named"
	done
	for v in "" confirm status supervise change APPLY ROLLBACK ' check' 'check apply' 'apply; true' '$(true)' $'check\napply'; do
		t "job: mode '$v' is refused"
		jreset
		jrun "$v"
		red
		nossh
	done

	# --- rollback mode: the script's rollback, then status to name the state -------------------------------
	# rollback_job RC LINE STATE STATUS_RC: LINE is what rollback prints, STATE what status reports
	rollback_job() {
		jreset
		F_rc_rollback=$1 F_out_rollback=$2 F_rc_status=$4
		F_out_status='opi-honeygain: settle exit 137 oom yes'$'\n''opi-honeygain: health running restarts 0 oom no lock present'$'\n'"opi-honeygain: state $3"
		jrun rollback
	}
	t "job: rollback that rolls back ends green and shows the health, with no input sent"
	rollback_job 11 "opi-honeygain: state rolled-back change $jida" "rolled-back change $jida" 11
	green
	modes rollback status
	jsays 'state rolled-back'
	jsays 'settle exit 137 oom yes'
	jsays 'health running restarts 0 oom no lock present'
	conn rollback
	stdin_of "$REPLY"
	[[ $REPLY != *$'\nOPI_IN_'*$'\nOPI_BEGIN\n'* && $REPLY == "$jpw"$'\nOPI_BEGIN\n'* ]] || bad "rollback sent an input"
	for v in "confirmed change $jida" idle; do
		t "job: rollback with nothing to roll back, state ${v%% *}, ends green"
		rollback_job 0 '' "$v" 0
		green
		modes rollback status
	done
	t "job: rollback that ends rollback-failed fails and says so"
	rollback_job 12 "opi-honeygain: state rollback-failed change $jida" "rollback-failed change $jida" 12
	red
	modes rollback
	jsays 'state rollback-failed'
	jsays 'rollback failed, restore by console or LAN (README)'
	t "job: rollback while another run holds the lock fails"
	rollback_job 13 '' idle 0
	red
	modes rollback
	t "job: rollback sends no Honeygain value on either connection"
	rollback_job 11 "opi-honeygain: state rolled-back change $jida" "rolled-back change $jida" 11
	each_conn
	while read -r m n; do
		stdin_of "$n"
		[[ $REPLY != *"$jmail"* && $REPLY != *"$jhgpw"* && $REPLY != *"$jdevice"* ]] || bad "$m was sent an account value"
	done <<<"$REPLY"
	[[ $jlog != *"$jmail"* && $jlog != *"$jhgpw"* ]] || bad "an account value is an argument of a call"
	for v in 203 206; do
		t "job: rollback whose own connection fails with $v is red and asks no status"
		rollback_job "$v" '' "confirmed change $jida" 0
		red
		modes rollback
	done
	for v in rollback-failed changing awaiting-confirm; do
		t "job: rollback that exits 0 while status says $v fails"
		rollback_job 0 '' "$v change $jida" 0
		red
	done
	t "job: rollback whose status connection is lost fails"
	rollback_job 11 "opi-honeygain: state rolled-back change $jida" rolled-back 206
	F_out_status=
	jrun rollback
	red

	# --- the image: current, resolved once before the Pi (AC-034) ------------------------------------------
	printed_image() {
		local l n=0
		while IFS= read -r l; do [[ $l != "opi-honeygain: image ${1-0.9.0} $rdig" ]] || ((++n)); done <<<"$jout"
		((n == 1)) || bad "the image line must be printed once, was $n times: ${jout//$'\n'/ | }"
	}
	sent_image() { # every check or apply connection carries exactly this pin
		local m n all
		each_conn
		all=$REPLY
		while read -r m n; do
			[[ $m == check || $m == apply ]] || continue
			stdin_of "$n"
			[[ $REPLY == *$'\n'"OPI_IN_IMAGE=docker.io/sudtanj/honeygain:${1-0.9.0}@$rdig"$'\n'* ]] ||
				bad "$m: OPI_IN_IMAGE is not what current resolved to"
		done <<<"$all"
	}
	for m in check apply; do
		t "job: $m resolves current once and prints version and digest"
		jreset
		jrun "$m"
		green
		lines 'CURL regtoken'
		((REPLY == 1)) || bad "token requests: $REPLY, want 1"
		lines 'CURL manifest *'
		((REPLY == 1)) || bad "manifest requests: $REPLY, want 1"
		lines 'CURL manifest https://registry-1.docker.io/v2/sudtanj/honeygain/manifests/current'
		((REPLY == 1)) || bad "the manifest read must be of current"
		[[ ${jlog%%'SSH '*} == *'CURL manifest '* ]] || bad "current must be resolved before the first connection"
		printed_image
		sent_image
	done
	# upstream is below 1.0, so the Tailscale version pattern would refuse every Honeygain image
	for v in 0.0.1 1.0.0 12.34.567 999.999.999; do
		t "job: version $v is deployable"
		jreset
		F_REG_BODY=$(index "$v")
		jrun check
		green
		printed_image "$v"
		sent_image "$v"
	done
	t "job: a compact index on one line resolves the same"
	jreset
	F_REG_BODY=${F_REG_BODY//$'\n'/}
	F_REG_BODY=${F_REG_BODY// /}
	jrun check
	green
	printed_image
	unresolved() {
		jrun apply
		red
		nossh
		[[ $jlog == *'CURL regtoken'* ]] || bad "the registry was not asked"
		[[ $jout != *'opi-honeygain: image '* ]] || bad "an image line for an unresolved current: ${jout//$'\n'/ | }"
		[[ $jout == *'opi-honeygain: '* ]] || bad "no message"
	}
	while IFS='|' read -r what var val; do
		t "job: $what"
		jreset
		printf -v "$var" '%s' "$val"
		unresolved
	done <<EOF2
the token request fails|F_REG_TSTATUS|503
the token answer has no token|F_REG_TOKEN|{"details":"sentinel"}
the token answer is empty|F_REG_TOKEN|
there is no current tag (404)|F_REG_STATUS|404
the registry errs (500)|F_REG_STATUS|500
there is no digest header|F_REG_DIGEST|
the digest is short|F_REG_DIGEST|${rdig%?}
the digest is long|F_REG_DIGEST|${rdig}0
the digest is upper case|F_REG_DIGEST|sha256:$(printf 'A%.0s' {1..64})
the digest is another algorithm|F_REG_DIGEST|sha512:${rdig#sha256:}
the digest has shell characters|F_REG_DIGEST|sha256:\$(id)
the index has no annotation|F_REG_BODY|{"schemaVersion":2,"manifests":[]}
the answer is not JSON|F_REG_BODY|<html>sentinel</html>
the answer is empty|F_REG_BODY|
EOF2
	for v in '' latest current 0.9 0.9.0.1 1000.0.0 0.1000.0 0.9.1000 '0.9.0;id' '0.9.0 x' '0.9.0\n::add-mask::sentinel' v0.9.0; do
		t "job: the version annotation is '$v'"
		jreset
		F_REG_BODY=$(index "$v")
		unresolved
	done

	# --- find the Pi before any SSH (AC-030) ---------------------------------------------------------------
	no_device() {
		F_DEV=$1
		jrun "${2-apply}"
		red
		nossh
		[[ $jlog == *'CURL devices'* ]] || bad "the device list was not asked for"
	}
	for m in check apply; do
		t "job: $m with zero devices"
		jreset
		no_device '{"devices": []}' "$m"
		t "job: $m with no matching device"
		jreset
		no_device "$(devs "$(other_dev)")" "$m"
		t "job: $m with two matching devices"
		jreset
		no_device "$(devs "$(pi_dev)" "$(pi_dev "$jnode2" "$jip2")")" "$m"
		t "job: $m with an unauthorized device"
		jreset
		no_device "$(devs "$(pi_dev "$jnode" "$jip" false)")" "$m"
		t "job: $m with an expired device"
		jreset
		no_device "$(devs "$(pi_dev "$jnode" "$jip" true 2001-01-01T00:00:00Z)")" "$m"
	done
	t "job: a device of that name without the tag is refused"
	jreset
	no_device "$(devs "$(dev "$jnode" "$jhost" "" "$jip")")"
	t "job: a longer hostname does not match"
	jreset
	no_device "$(devs "$(dev "$jnode" "${jhost}2" "$jtag" "$jip")")"
	t "job: a device without a tailnet IPv4 address"
	jreset
	no_device "$(devs "$(pi_dev "$jnode" 192.0.2.7)")"
	for v in '' sentinel '{"message": "sentinel"}'; do
		t "job: device list body '$v'"
		jreset
		no_device "$v"
	done
	t "job: tags select the device when no hostname is set, and the port and host key are passed"
	jreset
	unset 'E[OPI_TS_HOSTNAME]'
	E[OPI_SSH_PORT]=2222 E[OPI_SSH_HOST_KEY]=$jkey
	jrun check
	green
	[[ $jlog == *"host=$jip port=2222 user=$juser id= key=$jkey"* ]] || bad "host, port and host key: $jlog"

	# --- what travels, and to whom (AC-007, AC-031, invariant 4) -------------------------------------------
	no_values() { # N: connection N got no Honeygain value
		stdin_of "$1"
		# the scripts after OPI_BEGIN name the inputs, so only what precedes it counts
		REPLY=${REPLY%%$'\nOPI_BEGIN\n'*}
		[[ $REPLY != *mail-sentinel* && $REPLY != *hgpw-sentinel* && $REPLY != *device-sentinel* && $REPLY != *OPI_IN_HONEYGAIN_* ]] ||
			bad "connection $1 got a Honeygain value"
		[[ $REPLY != *"$jsecret"* ]] || bad "connection $1 got the OAuth secret"
	}
	t "job: check sends no Honeygain value and no secret"
	jreset
	jrun check
	green
	modes check
	nconn
	((REPLY == 2)) || bad "check makes two connections, made $REPLY"
	stdin_of 1
	[[ $REPLY == "$jpw" || $REPLY == "$jpw"$'\n' ]] || bad "the probe's stdin must be the password alone"
	no_values 2
	for v in 'preflight pass' 'change replace' 'note credentials-not-compared' 'version deployed 0.8.0' 'version target 0.9.0'; do jsays "$v"; done

	t "job: apply sends the Honeygain values to apply alone"
	jreset
	jrun apply
	green
	modes apply status confirm
	each_conn
	all=$REPLY
	while read -r m n; do
		[[ $m == apply ]] || no_values "$n"
	done <<<"$all"
	conn apply
	stdin_of "$REPLY"
	sent=$REPLY
	[[ $sent == "$jpw"$'\n'*$'\nOPI_BEGIN\n'* ]] || bad "stdin must be: password, inputs, OPI_BEGIN, scripts"
	IFS= read -r -d '' earn_text <"$earn"
	IFS= read -r -d '' app_text <"$root/scripts/opi/honeygain.sh"
	got_script=${sent#*$'\nOPI_BEGIN\n'}
	[[ $got_script == "$earn_text$app_text" ]] || bad "after OPI_BEGIN come earn-net.sh and honeygain.sh, byte for byte"
	head=${sent%%$'\nOPI_BEGIN\n'*}
	head=${head#*$'\n'}
	local -A got=()
	while IFS= read -r l; do
		[[ $l =~ ^OPI_IN_([A-Z_]+)=(.*)$ ]] || { bad "a line that is no input: ${l%%=*}"; continue; }
		[[ ! -v got[${BASH_REMATCH[1]}] ]] || bad "input ${BASH_REMATCH[1]} twice"
		got[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
	done <<<"$head"
	[[ ${got[HONEYGAIN_EMAIL]-} == "$jmail" && ${got[HONEYGAIN_PASSWORD]-} == "$jhgpw" && ${got[HONEYGAIN_DEVICE]-} == "$jdevice" &&
		${got[IMAGE]-} == "$pin_line" ]] || bad "the inputs are not the Bitwarden values and the resolved image"
	unset 'got[HONEYGAIN_EMAIL]' 'got[HONEYGAIN_PASSWORD]' 'got[HONEYGAIN_DEVICE]' 'got[IMAGE]'
	((${#got[@]} == 0)) || bad "unexpected inputs: ${!got[*]}"

	t "job: a wrong sudo password stops after one connection"
	jreset
	F_rc_probe=1 F_err_probe=$'Sorry, try again.\nsudo: stderr-sentinel no password was provided'
	jrun apply
	red
	nconn
	((REPLY == 1)) || bad "$REPLY connections"
	stdin_of 1
	[[ $REPLY != *OPI_* ]] || bad "values were sent with a password sudo had not accepted"

	for rc in 10 13 203; do
		t "job: check ending $rc is red"
		jreset
		F_rc_check=$rc F_out_check='opi-honeygain: preflight fail disk'
		jrun check
		red
		modes check
		jsays 'preflight fail disk'
	done

	# --- the log filter (AC-031, invariant 3) ---------------------------------------------------------------
	# passes LINE...: check prints each one unchanged
	passes() {
		local l out=
		for l; do out+="opi-honeygain: $l"$'\n'; done
		jreset
		F_out_check=${out%$'\n'}
		jrun check
		green
		for l; do jsays "$l"; done
	}
	t "job: note, usage and health lines pass the filter"
	passes 'note credentials-not-compared' 'usage none' 'usage memory-mib 21 cpu-percent 2.00 over-seconds 600' \
		'usage memory-mib 40 cpu-percent unknown' 'health running restarts 0 oom no lock present' \
		'health stopped restarts 3 oom yes lock missing' 'health unknown restarts unknown oom unknown lock unknown'
	t "job: every preflight code passes the filter"
	passes 'preflight fail arch' 'preflight fail tools' 'preflight fail systemd' 'preflight fail docker' 'preflight fail cgroup' \
		'preflight fail firewall-base' 'preflight fail firewall-fib' 'preflight fail firewall-sets' 'preflight fail firewall-ipopt' \
		'preflight fail firewall-bridge' 'preflight fail disk' 'preflight fail image' 'preflight fail version' \
		'preflight fail network' 'preflight fail rollback-failed' 'preflight fail input HONEYGAIN_EMAIL' \
		'preflight fail input HONEYGAIN_PASSWORD' 'preflight fail input HONEYGAIN_DEVICE' 'preflight fail input IMAGE'
	t "job: every change, version, state and warn line passes the filter"
	passes 'change none' 'change install' 'change takeover' 'change replace' 'change repair' 'version deployed unknown' \
		'version target 0.9.0' 'state idle' 'state rolled-back' 'warn settle-failed' 'warn lock-repaired' \
		'warn cleanup-incomplete' 'warn tailscale-pending' 'warn config-mismatch' \
		'settle exit 0 oom no' 'settle exit 137 oom yes' 'start exit 128 oom no' 'start exit unknown oom unknown'
	t "job: lines outside the grammar are dropped"
	local junk big
	junk=$'::add-mask::sentinel-hostile\n::error::sentinel-hostile\n##[error]sentinel-hostile\n\033[2Jsentinel-hostile\n'
	junk+="$jip"$'\nsentinel-mail\nopi-honeygain: sentinel-hostile\nopi-honeygain: preflight pass sentinel-hostile\n'
	junk+="opi-honeygain: usage memory-mib sentinel"$'\nopi-honeygain: health running restarts 0 oom no lock present sentinel-hostile\n'
	junk+="opi-honeygain: node nSENTINELNODE1"$'\nopi-tailscale: preflight pass\n x opi-honeygain: state confirmed change '"$jida"
	for v in 'start exit 1234 oom no' 'start exit -1 oom no' 'start exit 1 oom maybe' 'stop exit 1 oom no' \
		'start exit abc oom no' 'start exit 1 oom no sentinel-hostile' "start exit 1 oom no $jip" 'settle exit nSENTINEL oom no'; do
		junk+=$'\n'"opi-honeygain: $v"
	done
	printf -v big 'x%.0s' {1..100000}
	jreset
	F_out_check=$junk$'\n'$big$'\nopi-honeygain: preflight pass'
	F_err_check=$'stderr-sentinel\n::add-mask::sentinel\ndilu-ssh: error[tunnel]: sentinel.lan\ndilu-ssh: error[tunnel]: '"$jip"
	jrun check
	green
	jsays 'preflight pass'
	[[ $jout != *'error[tunnel]'* && $jout != *'opi-tailscale'* && $jout != *'node '* && $jout != *' exit '* ]] ||
		bad "a line outside the pattern got through"
	t "job: a known dilu-ssh error line passes"
	jreset
	F_rc_probe=201 F_err_probe='dilu-ssh: error[auth]: password rejected'
	jrun apply
	red
	[[ $jout == *'dilu-ssh: error[auth]: password rejected'* ]] || bad "the known error line is passed through"
	t "job: the change ID is stripped from a state line"
	jreset
	F_out_check="opi-honeygain: state awaiting-confirm change $jidb"
	jrun check
	green
	jsays 'state awaiting-confirm'
	t "job: a flood of grammar lines is capped in the log"
	jreset
	printf -v v 'opi-honeygain: preflight pass\n%.0s' {1..200}
	F_out_check=${v%$'\n'}
	jrun check
	green
	n=0
	while IFS= read -r l; do [[ $l == "opi-honeygain: image "* ]] || ((++n)); done <<<"$jout"
	((n == 40)) || bad "$n lines printed"

	# --- apply and confirm (AC-017) --------------------------------------------------------------------------
	st() { printf 'opi-honeygain: state %s change %s' "$1" "${2-$jida}"; }
	waits() { # REPLY: number of 10 s waits, w: all seconds waited
		local l
		REPLY=0 w=0
		while IFS= read -r l; do
			[[ $l != WAIT* ]] || ((w += ${l#WAIT }))
			[[ $l != 'WAIT 10' ]] || ((++REPLY))
		done <<<"$jlog"
	}
	t "job: apply is confirmed over a new connection, naming the change"
	jreset
	jrun apply
	green
	modes apply status confirm
	[[ $jlog == *"SSH confirm "*" id=$jida "* ]] || bad "confirm must name the change"
	jsays "state confirmed"
	t "job: a converged Pi makes no second connection"
	jreset
	F_out_apply=$'opi-honeygain: preflight pass\nopi-honeygain: change none\nopi-honeygain: version target 0.9.0'
	jrun apply
	green
	modes apply
	t "job: an apply that reports neither a change nor none is red"
	jreset
	F_out_apply='opi-honeygain: preflight pass'
	jrun apply
	red
	modes apply
	t "job: status is polled every 10 s until awaiting-confirm"
	jreset
	F_out_status_1=$(st changing) F_out_status_2=$(st changing)
	jrun apply
	green
	modes apply status status status confirm
	waits
	((REPLY >= 3)) || bad "$REPLY waits of 10 s"
	t "job: a status connection that fails is tried again"
	jreset
	F_rc_status_1=203 F_out_status_1= F_rc_status_2=206 F_out_status_2=
	jrun apply
	green
	modes apply status status status confirm
	t "job: a confirm whose answer is lost is checked by the next status"
	jreset
	F_rc_confirm=206 F_out_confirm= F_out_status_2=$(st confirmed)
	jrun apply
	green
	modes apply status confirm status
	t "job: a change that never settles ends red within 8 minutes"
	jreset
	F_out_status=$(st changing)
	jrun apply
	red
	n=0
	for v in $seq; do [[ $v != status ]] || ((++n)); done
	waits
	((n >= 31 && n <= 49)) || bad "$n status connections (the Pi's timer is 300 s, the limit 8 minutes)"
	((w <= 490)) || bad "waited $w s"
	[[ $seq != *confirm* ]] || bad "went on: $seq"
	for rc in 13 10 1; do
		t "job: status ending $rc is red at once"
		jreset
		F_rc_status=$rc F_out_status=$(st awaiting-confirm)
		jrun apply
		red
		modes apply status
	done
	for v in '11 rolled-back' '12 rollback-failed'; do
		t "job: status reports ${v#* }"
		jreset
		F_rc_status=${v%% *} F_out_status=$(st "${v#* }")
		jrun apply
		red
		modes apply status
		jsays "state ${v#* }"
	done
	for v in "awaiting-confirm change $jidb" 'awaiting-confirm change $(true)' 'awaiting-confirm change aaaa' 'awaiting-confirm'; do
		t "job: status '$v' is not confirmed"
		jreset
		F_out_status="opi-honeygain: state $v"
		jrun apply
		red
		[[ $seq != *confirm* ]] || bad "confirmed: $seq"
	done
	for rc in 13 11 12; do
		t "job: confirm ending $rc is red"
		jreset
		F_rc_confirm=$rc F_out_confirm=$(st rolled-back)
		jrun apply
		red
		modes apply status confirm
	done
	t "job: confirm that does not read confirmed is red"
	jreset
	F_out_confirm=$(st awaiting-confirm)
	jrun apply
	red
	for rc in 1 10 11 12 13 203 206; do
		t "job: apply ending $rc is red and confirms nothing"
		jreset
		F_rc_apply=$rc
		F_out_apply=$'opi-honeygain: warn tailscale-pending\n'"$(st awaiting-confirm "$jidb")"
		jrun apply
		red
		modes apply
		jsays 'warn tailscale-pending'
	done

	# --- the node ID -----------------------------------------------------------------------------------------
	for m in probe apply status; do
		t "job: a node that changes after $m is never contacted"
		jreset
		printf -v "F_DEV_after_$m" '%s' "$(devs "$(pi_dev "$jnode2" "$jip2")")"
		jrun apply
		red
		[[ $jlog != *"host=$jip2 "* ]] || bad "contacted the new node"
		[[ $seq != *confirm* ]] || bad "confirmed: $seq"
	done
	t "job: the same node with a new address is followed"
	jreset
	F_DEV_after_apply=$(devs "$(pi_dev "$jnode" "$jip2")")
	jrun apply
	green
	hosts_of confirm
	[[ $REPLY == "$jip2" ]] || bad "confirm went to '$REPLY'"

	# --- the command on the Pi -------------------------------------------------------------------------------
	local jsudo jprobe rout rrc
	IFS= read -r -d '' jsudo <<'EOF'
sudo() {
	while [[ $1 == -* ]]; do
		[[ $1 != -p ]] || shift
		shift
	done
	# sudo -S takes the password line, unless its timestamp or NOPASSWD makes it read nothing
	[[ -z ${SUDO_EATS-} ]] || IFS= builtin read -r _
	command "$@"
}
EOF
	IFS= read -r -d '' jprobe <<'EOF'
printf 'ARGS %s\n' "$*"
for v in "${!OPI_@}" "${!LD_@}"; do
	[[ ${!v@a} != *x* ]] || printf 'IN %s\n' "$v"
done
[[ $(export -p) != *password-''sentinel* ]] || echo LEAK
printf 'PATHIS %s\n' "$PATH"
exit 7
EOF
	printf '%s' "$jsudo" >"$dir/$id.jsudo"
	# reader N EATS STDIN: runs the remote command of connection N the way the Pi's login shell would
	reader() {
		local cmd=
		IFS= read -r -d '' cmd <"$jio.cmd.$1" || true
		rout=$(printf '%s' "$3" | SUDO_EATS=$2 SSH_CONNECTION="$jnet.90.80.70 1234 $jip 22" BASH_ENV=$dir/$id.jsudo \
			PATH=${BASH%/*} "$BASH" -c "$cmd" 2>&1)
		rrc=$?
	}
	jreset
	jrun apply
	for m in apply status confirm; do
		conn "$m"
		n=$REPLY
		rest=
		if ((n > 0)); then
			stdin_of "$n"
			rest=${REPLY%%$'\nOPI_BEGIN\n'*}
			rest=${rest#"$jpw"}
		fi
		args=$m
		[[ $m != confirm ]] || args="confirm $jida"
		for eats in 1 ""; do
			t "job: the reader for $m, password line ${eats:+read}${eats:-left unread} by sudo"
			((n > 0)) || { bad "no $m connection"; continue; }
			reader "$n" "$eats" "$jpw$rest"$'\nOPI_IN_EVIL=1\nLD_PRELOAD=\nPATH=/sentinel\nOPI_BEGIN\n'"$jprobe"
			[[ $rrc == 7 ]] || bad "exit $rrc, the script's status is lost: ${rout//$'\n'/ | }"
			[[ $rout == *"ARGS $args"$'\n'* ]] || bad "args, with no client address: ${rout%%$'\n'*}"
			[[ $m != apply || ($rout == *"IN OPI_IN_HONEYGAIN_PASSWORD"* && $rout == *"IN OPI_IN_IMAGE"*) ]] ||
				bad "inputs not exported: $rout"
			[[ $rout != *LEAK* && $rout != *OPI_IN_EVIL* && $rout != *LD_PRELOAD* && $rout != *'PATHIS /sentinel'* ]] ||
				bad "a line that is no input was exported: $rout"
		done
	done
	t "job: a stream cut before OPI_BEGIN runs nothing"
	conn apply
	if ((REPLY > 0)); then
		reader "$REPLY" 1 "$jpw"$'\nOPI_IN_IMAGE='"$pin_line"$'\nprintf ran\n'
		[[ $rrc == 90 && $rout != *ran* ]] || bad "exit $rrc: $rout"
	else
		bad "no apply connection"
	fi
	# end to end: the command and stream of check, run with the two real scripts. The test machine is no aarch64,
	# so preflight refuses first and writes nothing.
	t "job: the real scripts take the stream of check and refuse a machine that is not aarch64"
	jreset
	jrun check
	conn check
	if ((REPLY > 0)); then
		n=$REPLY
		stdin_of "$n"
		reader "$n" 1 "$REPLY"
		[[ $rrc == 10 && $rout == 'opi-honeygain: preflight fail arch' ]] || bad "exit $rrc: ${rout//$'\n'/ | }"
	else
		bad "no check connection"
	fi

	# --- the cleanup step ------------------------------------------------------------------------------------
	# a fake /proc; kill is a function that only records
	local proc=$dir/$id.proc. cleanf=$dir/$id.clean src
	src=${SRUN[mstep + 1]-}
	src=${src//'/proc/[0-9]*/cmdline'/"$proc[0-9]*"}
	printf '%s' "${src//\/proc\//$proc}" >"$cleanf"
	printf '%s\n' "$jbody" 'kill() { jl "KILL $*"; }' >"$dir/$id.cstubs"
	cleanup() {
		printf '%s\0' $1 >"${proc}101"
		printf '%s\0' bash sentinel >"${proc}102"
		: >"$jlogf"
		(
			export JLOG=$jlogf BASH_ENV=$dir/$id.cstubs
			PATH='' "$BASH" --noprofile --norc "$cleanf"
		) >"$outf" 2>&1
		jrc=$?
		jlog=$(<"$jlogf")
	}
	t "job: the cleanup ends a join that is left over, and nothing else"
	cleanup 'bash /usr/local/bin/dilu-env --dilu-run bash'
	[[ $jrc == 0 && $jlog == $'KILL -TERM 101\nWAIT 15' ]] || bad "exit $jrc: ${jlog//$'\n'/ | }"
	t "job: the cleanup does nothing without a join"
	cleanup 'bash /usr/local/bin/dilu-env bash'
	[[ $jrc == 0 && -z $jlog ]] || bad "exit $jrc: ${jlog//$'\n'/ | }"
}
# --- the job against the real scripts on the fake Pi (AC-007, 017, 031, 034) ----------------------------------
# The cases above answer each connection with canned lines. Here the bytes the job sends run on the fake Pi, so
# the job and the script have to agree on input names, output lines and exit codes.
#   F_PI_LOST=MODE   MODE runs on the Pi and its answer is lost (exit 206)
#   F_PI_DEAD=MODE   the connection for MODE never reaches the Pi (exit 203)
pi_cases() {
	local pimg got l
	local -x PI_WORLD=$world PI_LOG=$log PI_STUBS=$stubs
	IFS= read -r -d '' got <<'EOF'
eval "canned_$(declare -f dilu-ssh)"
dilu-ssh() {
	local cmd= a prev= in= l n=0 head mode cid= rc=0 out
	for a; do
		[[ $prev != --command ]] || cmd=$a
		prev=$a
	done
	IFS= builtin read -r -d '' in || true
	printf '%s' "$in" | canned_dilu-ssh "$@" >/dev/null
	[[ $cmd =~ bash\ -s\ --\ ([a-z]+)(\ ([0-9a-f]{16}))? ]] || return 0
	mode=${BASH_REMATCH[1]} cid=${BASH_REMATCH[3]}
	[[ ${F_PI_DEAD-} != "$mode" ]] || return 203
	head=${in%%$'\nOPI_BEGIN\n'*}
	printf '%s' "${in#*$'\nOPI_BEGIN\n'}" >"$JIO.sent"
	# systemd runs the change unit between the apply connection and the first status one
	[[ $mode != status ]] || pi change >/dev/null || true
	out=$(
		while IFS= builtin read -r l; do
			[[ $l != OPI_IN_*=* ]] || export "$l"
		done <<<"$head"
		pi "$mode" ${cid:+"$cid"}
	) || rc=$?
	[[ ${F_PI_LOST-} != "$mode" ]] || return 206
	printf '%s\n' "$out"
	return "$rc"
}
pi() {
	BASH_ENV= PASSWORD_SENTINEL=hgpw-''sentinel EMAIL_SENTINEL=mail-''sentinel WORLD=$PI_WORLD LOG=$PI_LOG SCRIPT=$JIO.sent STUBS=$PI_STUBS MODE=$1 PATH='' \
		"$BASH" -c 'source "$1"; source "$2"; shift 2; main "$@" </dev/null' _ "$JIO.sent" "$PI_STUBS" "$@" 2>/dev/null
}
EOF
	printf '%s\n%s' "$jbody" "$got" >"$jstubs"
	pimg=docker.io/sudtanj/honeygain:0.9.0@$rdig
	# pi_job SETUP MODE [VAR=VALUE]
	pi_job() {
		jreset
		"$1"
		[[ -z ${3-} ]] || printf -v "${3%%=*}" '%s' "${3#*=}"
		: >"$log"
		jrun "$2"
		load
		calls=$(<"$log")
		check_invariants job ""
		[[ -z $(cid) || $jout != *"$(cid)"* ]] || bad "the Pi's change ID reached the log"
	}
	# on_pi STATE IMAGE: the change record and the image of the container named honeygain
	on_pi() {
		[[ $(state) == "$1" ]] || bad "the Pi's state is '$(state)', expected '$1'"
		[[ $(get c.honeygain.image) == "$2" ]] || bad "honeygain runs '$(get c.honeygain.image)', expected '$2'"
	}

	t "job on the fake Pi: check of an old deployment changes nothing"
	pi_job old_pi check
	green
	jsays 'preflight pass'
	jsays 'change takeover'
	jsays 'version deployed 0.8.0'
	jsays 'version target 0.9.0'
	on_pi '' "$img_legacy"
	while IFS= read -r l; do [[ ! $l =~ $mutating ]] || bad "check wrote: $l"; done <<<"$calls"

	t "job on the fake Pi: apply takes over and confirms"
	pi_job old_pi apply
	green
	modes apply status confirm
	jsays 'change takeover'
	jsays 'state confirmed'
	on_pi confirmed "$pimg"

	t "job on the fake Pi: a second apply changes nothing"
	jreset
	jrun apply
	green
	modes apply
	jsays 'change none'

	t "job on the fake Pi: a first install is confirmed"
	pi_job empty_pi apply
	green
	jsays 'change install'
	on_pi confirmed "$pimg"

	t "job on the fake Pi: a confirm that arrived but whose answer was lost ends green"
	pi_job old_pi apply F_PI_LOST=confirm
	green
	modes apply status confirm status
	on_pi confirmed "$pimg"

	t "job on the fake Pi: a confirm that never arrives ends red and the Pi rolls back"
	pi_job old_pi apply F_PI_DEAD=confirm
	red
	on_pi awaiting-confirm "$pimg"
	tick 301
	on_pi rolled-back "$img_legacy"

	t "job on the fake Pi: an apply whose answer is lost ends red and the Pi rolls back"
	pi_job old_pi apply F_PI_LOST=apply
	red
	modes apply
	tick 301
	on_pi rolled-back "$img_legacy"

	t "job on the fake Pi: a status that never connects ends red and the Pi rolls back"
	pi_job old_pi apply F_PI_DEAD=status
	red
	[[ $seq != *confirm* ]] || bad "confirmed: $seq"
	tick 301
	on_pi rolled-back "$img_legacy"

	failed_pi() {
		old_pi
		apply
		change
		put nftfail 1
		tick 301
		is_state rollback-failed
		drop nftfail
	}
	t "job on the fake Pi: rollback over SSH recovers rollback-failed and starts the supervisor"
	pi_job failed_pi rollback
	green
	modes rollback status
	jsays 'state rolled-back'
	on_pi rolled-back "$img_legacy"
	[[ $calls == *'io_systemctl|'*start*opi-honeygain.service* ]] || bad "the supervisor was not started"
	[[ $(count_running) == 1 ]] || bad "$(count_running) containers run"

	failed_own() {
		empty_pi
		deploy "$img"
		IN[IMAGE]=$img_new
		apply
		change
		put nftfail 1
		tick 301
		is_state rollback-failed
		drop nftfail
	}
	local setup a b c
	for setup in failed_pi failed_own; do
		t "job on the fake Pi: $setup, rollback after the table is gone loads the lock before anything starts"
		"$setup"
		drop table
		keep_pi() { :; }
		pi_job keep_pi rollback
		green
		is_state rolled-back
		a=$(idx io_nft_load)
		b=$(idx 'io_systemctl|*start*opi-honeygain.service*')
		c=$(idx 'io_ctr_start|honeygain*')
		((a > 0 && a < b && b < c)) || bad "lock $a, supervisor $b, container $c"
		[[ $(count_running) == 1 && $(get c.honeygain.state) == running ]] || bad "$(count_running) containers run"
	done

	local knob
	for knob in nftfail nostay nostart; do
		t "job on the fake Pi: rollback that fails again ($knob) is red and no container runs"
		failed_pi
		put "$knob" 1
		pi_job keep_pi rollback
		red
		modes rollback
		jsays 'state rollback-failed'
		is_state rollback-failed
		[[ $(count_running) == 0 ]] || bad "$(count_running) containers run"
	done

	t "job on the fake Pi: rollback while the lock is held is red and changes nothing"
	failed_pi
	put lock_busy 1
	pi_job keep_pi rollback
	red
	modes rollback
	is_state rollback-failed
	[[ $(count_running) == 0 ]] || bad "$(count_running) containers run"

	unconfirmed_changing() { old_pi; apply; }
	unconfirmed_awaiting() { old_pi; apply; change; is_state awaiting-confirm; }
	for setup in unconfirmed_changing unconfirmed_awaiting; do
		t "job on the fake Pi: rollback undoes a change that is not confirmed ($setup)"
		pi_job "$setup" rollback
		green
		jsays 'state rolled-back'
		on_pi rolled-back "$img_legacy"
		[[ $(count_running) == 1 ]] || bad "$(count_running) containers run"
	done

	confirmed_pi() { empty_pi; deploy "$img"; }
	pi_snapshot() { printf '%s|' "$(state)" "$(get c.honeygain.id)" "$(get c.honeygain.image)" "$(get c.honeygain.state)" "$(get c.honeygain.restart)" "$(get table)"; }
	local before
	for setup in confirmed_pi old_pi; do
		t "job on the fake Pi: rollback with nothing to undo changes nothing ($setup)"
		"$setup"
		before=$(pi_snapshot)
		pi_job keep_pi rollback
		green
		modes rollback status
		[[ $(pi_snapshot) == "$before" ]] || bad "the deployment changed"
		while IFS= read -r l; do
			# disarm stops the rollback timer and disables the boot unit of a change that is over
			[[ $l == 'io_systemctl|stop|opi-honeygain-rollback.timer'* || $l == 'io_systemctl|disable|opi-honeygain-boot.service'* ]] ||
				[[ ! $l =~ $mutating ]] || bad "rollback wrote: ${l:0:120}"
		done <<<"$calls"
	done

	printf '%s\n' "$jbody" >"$jstubs"
}

if [[ -f $golden ]]; then
	job_cases
	pi_cases
else
	t "job"
	bad "tests/golden/opi-honeygain.yml does not exist yet (023 S4): no job case ran"
fi

((fail)) || echo "ok opi-honeygain: fake Pi scenarios passed"
exit "$fail"
