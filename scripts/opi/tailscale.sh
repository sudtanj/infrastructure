#!/usr/bin/bash
# Deploys the minimal Tailscale image on the Orange Pi and reverts itself unless confirmed
# (specs/022-opi-tailscale, step S5). The CI job sends this file over SSH on stdin of bash -s.
#   bash -s -- check|apply|status|settings|ip CLIENT_ADDR
#   bash -s -- confirm CHANGE_ID CLIENT_ADDR
# Values arrive as OPI_IN_* variables. The CI log is public: only say() prints. Every device command is an io_*
# function, which the tests replace. The units run a generated run.sh with "change" or "rollback".

STATE_DIR=/var/lib/tailscale-docker
UNIT_DIR=/etc/systemd/system
HOST_STATE=/var/lib/tailscale/tailscaled.state
SYSCTL_CONF=/etc/sysctl.d/99-tailscale.conf
# /run is writable by root only; /run/lock is not
LOCK_FILE=/run/opi-tailscale.lock
CTR=tailscale
CTR_PREV=tailscale-previous
API=https://api.tailscale.com/api/v2
control_url=
# Honeygain and PacketStream changes share the lock: one change on the device at a time
HG_STATE=/var/lib/honeygain-deploy/change/state
PS_STATE=/var/lib/packetstream-deploy/change/state
image_re='^docker\.io/sudtanj/tailscale:[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}@sha256:[0-9a-f]{64}$'
confirm_secs=300

# --- device commands ----------------------------------------------------------------------------------------
io_arch() { uname -m; }
io_hostname() { hostname -s; }
io_have() { command -v "$1" >/dev/null 2>&1 || [[ -x /usr/sbin/$1 || -x /sbin/$1 ]]; }
io_systemd() { [[ -d /run/systemd/system ]] && io_have systemctl; }
io_tun() {
	[[ -c /dev/net/tun ]] && return 0
	[[ $mode == check ]] && return 1
	timeout 20 modprobe tun >/dev/null 2>&1
	[[ -c /dev/net/tun ]]
}
io_free_mb() {
	local p=$1 avail
	while [[ ! -d $p && $p == /*/* ]]; do p=${p%/*}; done
	{ read -r _ && read -r _ _ _ avail _; } < <(timeout 20 df -P -B1000000 "$p" 2>/dev/null) || return 1
	printf '%s\n' "$avail"
}
io_docker_ok() { timeout 30 docker info >/dev/null 2>&1; }
io_docker_memlimit() { [[ $(timeout 30 docker info --format '{{.MemoryLimit}}' 2>/dev/null) == true ]]; }
io_docker_root() { timeout 30 docker info --format '{{.DockerRootDir}}' 2>/dev/null; }
io_manifest() { timeout 60 docker manifest inspect "$1" >/dev/null 2>&1; }
io_pull() {
	local i
	for i in 1 2 3; do
		timeout 300 docker pull -q "$1" >/dev/null 2>&1 && return 0
		((i == 3)) || sleep $((i * 5))
	done
	return 1
}
io_docker_run() { timeout 120 docker run "$@" 2>/dev/null; }
io_ctr_state() { timeout 30 docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null; }
io_ctr_image() { timeout 30 docker inspect -f '{{.Config.Image}}' "$1" 2>/dev/null; }
io_ctr_label() { timeout 30 docker inspect -f '{{index .Config.Labels "tailscale-docker.spec"}}' "$1" 2>/dev/null; }
io_ctr_stop() { timeout 60 docker stop -t 10 "$1" >/dev/null 2>&1; }
io_ctr_start() { timeout 60 docker start "$1" >/dev/null 2>&1; }
io_ctr_rm() { timeout 60 docker rm -f "$1" >/dev/null 2>&1; }
io_ctr_rename() { timeout 30 docker rename "$1" "$2" >/dev/null 2>&1; }
io_images() {
	local repo tag digest
	while read -r repo tag digest; do
		[[ $repo == *sudtanj/tailscale ]] || continue
		if [[ $digest == sha256:* ]]; then
			printf 'docker.io/sudtanj/tailscale@%s\n' "$digest"
		else
			printf 'docker.io/sudtanj/tailscale:%s\n' "$tag"
		fi
	done < <(timeout 30 docker images --digests --format '{{.Repository}} {{.Tag}} {{.Digest}}' 2>/dev/null)
}
io_rmi() { timeout 60 docker rmi "$1" >/dev/null 2>&1; }
io_quad100_dns() {
	local f id dns
	for f in /etc/docker/daemon.json; do
		[[ -r $f && $(<"$f") == *100.100.100.100* ]] && return 0
	done
	while read -r id; do
		dns=$(timeout 30 docker inspect -f '{{json .HostConfig.Dns}}' "$id" 2>/dev/null)
		[[ $dns == *100.100.100.100* ]] && return 0
	done < <(timeout 30 docker ps -q 2>/dev/null)
	return 1
}
io_ts() {
	if [[ $(io_ctr_state "$CTR") == running ]]; then
		timeout 20 docker exec "$CTR" tailscale "$@" </dev/null 2>/dev/null
	else
		timeout 20 tailscale "$@" </dev/null 2>/dev/null
	fi
}
io_sshd_config() { timeout 20 "$(command -v sshd || echo /usr/sbin/sshd)" -T -C "user=$1,host=$2,addr=$2" 2>/dev/null; }
io_systemctl() { timeout 90 systemctl "$@" >/dev/null 2>&1; }
io_link_exists() { [[ -e /sys/class/net/$1 ]]; }
io_nft_ruleset() { timeout 20 "$(command -v nft || echo /usr/sbin/nft)" list ruleset 2>/dev/null; }
io_sysctl_get() {
	local f=/proc/sys/${1//.//} v
	{ read -r v <"$f" && printf '%s\n' "$v"; } 2>/dev/null
}
io_sysctl_apply() { timeout 20 "$(command -v sysctl || echo /usr/sbin/sysctl)" -q -p "$1" >/dev/null 2>&1; }
io_default_iface() {
	local iface dest _
	while read -r iface dest _; do
		[[ $dest == 00000000 ]] && { printf '%s\n' "$iface"; return 0; }
	done </proc/net/route
	return 1
}
# legacy iptables binaries whose FORWARD policy is DROP; /proc names the legacy tables in use
io_legacy_drop() {
	local pair names name bin d
	for pair in iptables:ip_tables_names iptables:ip6_tables_names; do
		names=/proc/net/${pair#*:}
		name=iptables
		[[ $names == */ip6_* ]] && name=ip6tables
		[[ -r $names && $'\n'$(<"$names")$'\n' == *$'\nfilter\n'* ]] || continue
		bin=
		for d in /usr/sbin /sbin /usr/bin /bin; do
			[[ -x $d/$name-legacy ]] && { bin=$d/$name-legacy; break; }
		done
		[[ -n $bin ]] || bin=$(command -v "$name")
		[[ -n $bin && $(timeout 20 "$bin" -V 2>/dev/null) == *legacy* ]] || continue
		[[ $'\n'$(timeout 20 "$bin" -w 10 -S FORWARD 2>/dev/null)$'\n' == *$'\n-P FORWARD DROP\n'* ]] && printf '%s\n' "$bin"
	done
}
io_iptables() { timeout 20 "$@" >/dev/null 2>&1; }
io_lock() {
	local old rc=0
	old=$(umask)
	umask 077
	exec 9>"$LOCK_FILE" || rc=1
	umask "$old"
	((rc == 0)) || return 1
	# the rollback waits for a run that is finishing; an SSH session reports busy at once
	if [[ $mode == rollback || $mode == change || $mode == confirm ]]; then
		timeout 130 flock -w 120 9
	else
		flock -n 9
	fi
}
io_random_hex() {
	local b
	b=$(timeout 10 od -An -N8 -tx1 /dev/urandom) || return 1
	printf '%s\n' "${b// /}"
}
io_sleep() { sleep "$1"; }
io_exists() { [[ -e $1 ]]; }
io_read() { [[ -r $1 ]] && printf '%s' "$(<"$1")"; }
io_write() {
	(
		umask 077
		cat >"$1"
	) 2>/dev/null && chmod "$2" "$1"
}
io_mkdir() { mkdir -p "$1" 2>/dev/null && chmod "$2" "$1"; }
io_rm() { rm -rf -- "$@" 2>/dev/null; }
io_mv() { mv -f -- "$1" "$2" 2>/dev/null; }
io_cp() { cp -p -- "$1" "$2" 2>/dev/null; }
io_sync() { sync; }

# --- the Tailscale API. The secret stays in shell variables; curl reads the token from a mode 600 file ----------
api_login() {
	local id out
	[[ -n ${api_hdr-} ]] && return 0
	id=${secret#tskey-client-}
	id=${id%%-*}
	out=$(printf 'client_id=%s&client_secret=%s' "$id" "$secret" |
		timeout 40 curl -fsS -m 30 -d @- "$API/oauth/token") || return 1
	[[ $out =~ \"access_token\"[[:space:]]*:[[:space:]]*\"([A-Za-z0-9._~+/=-]+)\" ]] || return 1
	api_hdr=$(mktemp) || return 1
	printf 'Authorization: Bearer %s\n' "${BASH_REMATCH[1]}" >"$api_hdr"
}
# api METHOD PATH [JSON]: the response body
api() {
	local data=()
	api_login || return 1
	[[ -z ${3-} ]] || data=(-H 'Content-Type: application/json' --data-binary "$3")
	timeout 40 curl -fsS -m 30 -X "$1" -H @"$api_hdr" "${data[@]}" "$API$2"
	local rc=$?
	# one token per call: callers run in subshells, which could not clean up a shared one
	rm -f "$api_hdr"
	api_hdr=
	return "$rc"
}
json_list() {
	local x out=
	for x in ${1//,/ }; do out+=${out:+, }\"$x\"; done
	printf '[%s]' "$out"
}
io_api_authkey() {
	local out
	out=$(api POST /tailnet/-/keys "{\"capabilities\": {\"devices\": {\"create\": {\"reusable\": false, \"ephemeral\": false, \"preauthorized\": true, \"tags\": $(json_list "$1")}}}, \"expirySeconds\": 3600, \"description\": \"opi-tailscale\"}") || return 1
	[[ $out =~ \"key\"[[:space:]]*:[[:space:]]*\"(tskey-auth-[A-Za-z0-9-]+)\" ]] || return 1
	printf '%s\n' "${BASH_REMATCH[1]}"
}
io_api_tags_set() { api POST "/device/$1/tags" "{\"tags\": $(json_list "$2")}" >/dev/null; }
io_api_routes_get() {
	local out
	out=$(api GET "/device/$1/routes") || return 1
	out=${out//[[:space:]]/}
	[[ $out =~ \"enabledRoutes\":(null|\[([^]]*)\]) ]] || return 1
	out=${BASH_REMATCH[2]//\"/}
	printf '%s\n' "$out"
}
io_api_routes_set() { api POST "/device/$1/routes" "{\"routes\": $(json_list "$2")}" >/dev/null; }
io_api_ip_set() { api POST "/device/$1/ip" "{\"ipv4\": \"$2\"}" >/dev/null; }
io_api_ip_holder() {
	local out dev id name online tags
	out=$(api GET /tailnet/-/devices) || return 1
	out=${out//[[:space:]]/}
	[[ $out == *'"devices":['* ]] || return 1
	while IFS= read -r dev; do
		[[ $dev =~ \"addresses\":\[[^]]*\"${1//./\\.}\" ]] || continue
		[[ $dev =~ \"nodeId\":\"([A-Za-z0-9]+)\" ]] || return 1
		id=${BASH_REMATCH[1]}
		[[ $dev =~ \"hostname\":\"([^\"]*)\" ]] || return 1
		name=${BASH_REMATCH[1]}
		# a device that may be online is never treated as a leftover
		online=true
		[[ $dev == *'"connectedToControl":false'* ]] && online=false
		tags=
		[[ $dev =~ \"tags\":\[([^]]*)\] ]] && tags=${BASH_REMATCH[1]//\"/}
		printf '%s %s %s%s\n' "$id" "$name" "$online" "${tags:+ $tags}"
		return 0
	done <<<"${out//\},\{/$'}\n{'}"
}
io_api_delete() { api DELETE "/device/$1" >/dev/null; }

# --- output and small helpers ---------------------------------------------------------------------------------
say() { printf 'opi-tailscale: %s\n' "$1" >&3; }
# warn CODE: also kept with the change, because nothing reads the journal of the unit that runs it
warn() {
	say "warn $1"
	warns+=("$1")
	[[ $mode != change && $mode != rollback ]] || record_put warn "$(record warn)"$'\n'"$1"
}
refuse() {
	say "preflight fail $1"
	return 10
}
record() { io_read "$STATE_DIR/change/$1"; }
record_put() { io_write "$STATE_DIR/change/$1" 600 <<<"$2"; }
# The rename and both syncs make the new state durable before anything that relies on it.
write_state() {
	record_put state.tmp "$1" && io_sync && io_mv "$STATE_DIR/change/state.tmp" "$STATE_DIR/change/state" && io_sync
}
current_state() {
	local s
	s=$(record state)
	case $s in
	changing | awaiting-confirm | confirmed | rolled-back | rollback-failed) echo "$s" ;;
	esac
}
current_id() {
	local v
	v=$(record id)
	[[ $v =~ ^[0-9a-f]{16}$ ]] && echo "$v"
}
# say_state: the state line and the exit code that goes with it
say_state() {
	local s id
	s=$(current_state)
	id=$(current_id)
	say "state ${s:-idle}${s:+${id:+ change $id}}"
	case $s in
	rolled-back) return 11 ;;
	rollback-failed) return 12 ;;
	esac
}
same_set() {
	local x
	for x in ${1//,/ }; do [[ ,$2, == *,"$x",* ]] || return 1; done
	for x in ${2//,/ }; do [[ ,$1, == *,"$x",* ]] || return 1; done
}
# older A B: version A is older than version B
older() {
	local a b i
	IFS=. read -r -a a <<<"$1"
	IFS=. read -r -a b <<<"$2"
	for i in 0 1 2; do
		((10#${a[i]} == 10#${b[i]})) && continue
		((10#${a[i]} < 10#${b[i]}))
		return
	done
	return 1
}
first_line() {
	local v=$1
	printf '%s' "${v%%$'\n'*}"
}
spec_of() {
	local s="$image|$port|$extra|$hostname|$routes|$exit_node|$control_url" i c h=5381
	for ((i = 0; i < ${#s}; i++)); do
		printf -v c %d "'${s:i:1}"
		h=$(((h * 33 + c) & 0xffffffffffff))
	done
	printf '%012x' "$h"
}
status_json() {
	local v
	v=$(io_ts status --json --peers=false) || return 1
	printf '%s' "${v//[[:space:]]/}"
}
backend() {
	[[ $(status_json) =~ \"BackendState\":\"([A-Za-z]+)\" ]] && printf '%s' "${BASH_REMATCH[1]}"
}
node_id() {
	local v
	# ID is the first field of Self; Peer and ExitNodeStatus carry IDs of other nodes
	[[ $(status_json) =~ \"Self\":\{\"ID\":\"([^\"]*)\" ]] || return 1
	v=${BASH_REMATCH[1]}
	[[ $v =~ ^[A-Za-z0-9]{1,32}$ ]] && printf '%s' "$v"
}
node_tags() {
	local v
	[[ $(status_json) =~ \"Tags\":\[([^]]*)\] ]] || return 0
	v=${BASH_REMATCH[1]//\"/}
	[[ $v =~ ^tag:[A-Za-z0-9_-]+(,tag:[A-Za-z0-9_-]+)*$ ]] && printf '%s' "$v"
}
node_ip() {
	local v
	v=$(first_line "$(io_ts ip -4)")
	[[ $v =~ ^100\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] && printf '%s' "$v"
}
host_runs() { io_systemctl is-active --quiet tailscaled; }
ctr_state() { first_line "$(io_ctr_state "$1")"; }
want_routes() {
	local r=$routes
	[[ $exit_node != 1 ]] || r+=${r:+,}0.0.0.0/0,::/0
	printf '%s' "$r"
}

# --- inputs and preflight -------------------------------------------------------------------------------------
# read_inputs: sets the settings from OPI_IN_*; returns 10 and names the first bad one
read_inputs() {
	local v octet='(25[0-5]|2[0-4][0-9]|1?[0-9]?[0-9])' r
	tags=${OPI_IN_OPI_TS_TAGS-} want_ip=${OPI_IN_OPI_TS_IP-} routes=${OPI_IN_OPI_TS_ROUTES-}
	hostname=${OPI_IN_OPI_TS_HOSTNAME-} extra=${OPI_IN_OPI_TS_TAILSCALED_EXTRA_ARGS-}
	exit_node=${OPI_IN_OPI_TS_EXIT_NODE:-1} port=${OPI_IN_OPI_TS_PORT:-41641}
	image=${OPI_IN_IMAGE-} version=${OPI_IN_VERSION-}
	bad() { refuse "input $1"; }
	if [[ $mode != check ]]; then
		[[ $secret =~ ^tskey-client-[A-Za-z0-9-]+$ ]] || { bad TAILSCALE_OAUTH_CLIENT_SECRET; return; }
	fi
	[[ $tags =~ ^tag:[A-Za-z0-9_-]+(,tag:[A-Za-z0-9_-]+)*$ ]] || { bad OPI_TS_TAGS; return; }
	[[ -z $want_ip || $want_ip =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.$octet\.$octet$ ]] || { bad OPI_TS_IP; return; }
	if [[ -n $routes ]]; then
		r="($octet\.$octet\.$octet\.$octet/(3[0-2]|[12]?[0-9])|[0-9A-Fa-f]*:[0-9A-Fa-f:]*/(12[0-8]|1[01][0-9]|[1-9]?[0-9]))"
		[[ $routes =~ ^$r(,$r)*$ ]] || { bad OPI_TS_ROUTES; return; }
		# tailscale reports IPv6 routes in canonical form, so any other spelling would never compare equal
		for r in ${routes//,/ }; do
			[[ $r != *:* ]] || v6_canonical "${r%/*}" || { bad OPI_TS_ROUTES; return; }
		done
	fi
	[[ -n $hostname ]] || hostname=$(first_line "$(io_hostname)")
	# an empty name means io_hostname is unavailable too; the device checks report that
	[[ -z $hostname || $hostname =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]] || { bad OPI_TS_HOSTNAME; return; }
	[[ $exit_node == [01] ]] || { bad OPI_TS_EXIT_NODE; return; }
	[[ $port =~ ^[1-9][0-9]{0,4}$ ]] && ((port <= 65535)) || { bad OPI_TS_PORT; return; }
	[[ $image =~ $image_re ]] || { bad IMAGE; return; }
	v=${image%@*}
	[[ $version =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ && ${v##*:} == "$version" ]] || { bad VERSION; return; }
}

# v6_canonical ADDR: RFC 5952 form (lower case, no leading zeros, the first longest zero run written as ::)
v6_canonical() {
	local a=$1 head tail g h=() t=() gap=0 run=0
	[[ $a != *[A-F]* && $a != *:::* && $a != *::*::* ]] || return 1
	if [[ $a == *::* ]]; then
		head=${a%%::*} tail=${a#*::}
		[[ $head != :* && $tail != *: ]] || return 1
		IFS=: read -r -a h <<<"$head"
		IFS=: read -r -a t <<<"$tail"
		gap=$((8 - ${#h[@]} - ${#t[@]}))
		((gap >= 2)) || return 1
		((${#h[@]} == 0)) || [[ ${h[-1]} != 0 ]] || return 1
		[[ ${t[0]-} != 0 ]] || return 1
	else
		[[ $a != :* && $a != *: ]] || return 1
		IFS=: read -r -a h <<<"$a"
		((${#h[@]} == 8)) || return 1
	fi
	for g in "${h[@]}" "${t[@]}"; do
		[[ $g =~ ^(0|[1-9a-f][0-9a-f]{0,3})$ ]] || return 1
	done
	# a zero run left of :: must be shorter than the gap, one right of it no longer
	for g in "${h[@]}"; do
		if [[ $g == 0 ]]; then ((++run)); else run=0; fi
		((run < 2 || (gap > 0 && run < gap))) || return 1
	done
	run=0
	for g in "${t[@]}"; do
		if [[ $g == 0 ]]; then ((++run)); else run=0; fi
		((run < 2 || run <= gap)) || return 1
	done
}

extra_args_ok() {
	local a i
	[[ $extra != *$'\n'* ]] || return 1
	read -r -a a <<<"$extra"
	for ((i = 0; i < ${#a[@]}; i++)); do
		case ${a[i]} in
		--port) [[ ${a[++i]-} =~ ^[0-9]{1,5}$ ]] || return 1 ;;
		*) [[ ${a[i]} =~ ^--(port|verbose)=[0-9]{1,5}$ ]] || return 1 ;;
		esac
	done
}

# deployed_version: from the container's image tag, else from the daemon that runs
deployed_version() {
	local v
	if [[ -n $(ctr_state "$CTR") && $(io_ctr_image "$CTR") =~ :([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})@ ]]; then
		v=${BASH_REMATCH[1]}
	else
		v=$(first_line "$(io_ts version)")
	fi
	[[ $v =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] && printf '%s' "$v"
}

preflight() {
	local v p daemon= previous= confirmed=()
	[[ $(first_line "$(io_arch)") == aarch64 ]] || { refuse arch; return; }
	for p in curl flock nft sshd; do
		io_have "$p" || { refuse tools; return; }
	done
	io_systemd || { refuse systemd; return; }
	io_tun || { refuse tun; return; }
	io_docker_ok || { refuse docker; return; }
	io_docker_memlimit || { refuse cgroup; return; }
	for p in "$(first_line "$(io_docker_root)")" /var/lib; do
		v=$(first_line "$(io_free_mb "$p")")
		[[ -n $p && $v =~ ^[0-9]{1,12}$ ]] && ((10#$v >= 200)) || { refuse disk; return; }
	done
	[[ $(current_state) != rollback-failed ]] || { refuse rollback-failed; return; }
	[[ -n $hostname ]] || { refuse 'input OPI_TS_HOSTNAME'; return; }
	extra_args_ok || { refuse extra-args; return; }
	v=$(io_sshd_config "${SUDO_USER-}" "$client") || { refuse sshd; return; }
	[[ $'\n'$v$'\n' == *$'\npasswordauthentication yes\n'* ]] || { refuse sshd; return; }
	if host_runs || [[ $(ctr_state "$CTR") == running ]]; then daemon=1; fi
	if [[ -n $daemon ]]; then
		v=$(io_ts lock status) || { refuse tailnet-lock; return; }
		if [[ $v != *'NOT enabled'* ]]; then
			io_exists "$STATE_DIR/state/tailscaled.state" || io_exists "$HOST_STATE" || { refuse tailnet-lock; return; }
		fi
	fi
	v=$(deployed_version)
	if [[ -n $v ]] && older "$version" "$v"; then
		mapfile -t confirmed <<<"$(io_read "$STATE_DIR/confirmed")"
		previous=${confirmed[1]-}
		[[ -n $previous && ${previous##*@} == "${image##*@}" ]] || { refuse downgrade; return; }
	fi
	# apply pulls instead
	[[ $mode != check ]] || io_manifest "$image" || refuse image
}

# image_change: what apply would do to the daemon that runs. A logged out node is replaced, which logs it in again.
image_change() {
	if host_runs; then
		echo takeover
	elif [[ $(ctr_state "$CTR") == running && $(io_ctr_image "$CTR") == "$image"* &&
		$(first_line "$(io_ctr_label "$CTR")") == "$(spec_of)" && $(backend) != NeedsLogin ]]; then
		echo none
	else
		echo replace
	fi
}

warnings() {
	local v
	v=$(io_ts serve status --json)
	v=${v//[[:space:]]/}
	[[ -z $v || $v == '{}' ]] || warn serve-configured
	[[ $(first_line "$(io_ts get ssh)") != true ]] || warn ssh-enabled
	! io_quad100_dns || warn quad100-dns
}

# --- the change: record, units, run.sh -------------------------------------------------------------------------
run_script() {
	printf '#!/bin/bash\n'
	declare -p STATE_DIR UNIT_DIR HOST_STATE SYSCTL_CONF LOCK_FILE CTR CTR_PREV API control_url image_re confirm_secs
	declare -f
	printf 'main "$@" </dev/null\n'
}
write_units() {
	local run="/bin/bash $STATE_DIR/run.sh" u=$UNIT_DIR/opi-tailscale
	io_write "$u-change.service" 644 <<<"[Unit]
Description=Apply the pending Tailscale change
After=docker.service

[Service]
Type=exec
RuntimeMaxSec=280
ExecStart=$run change" &&
		io_write "$u-rollback.service" 644 <<<"[Unit]
Description=Roll back an unconfirmed Tailscale change

[Service]
Type=oneshot
TimeoutStartSec=600
ExecStart=$run rollback" &&
		io_write "$u-rollback.timer" 644 <<<"[Unit]
Description=Deadline for confirming a Tailscale change

[Timer]
OnActiveSec=$confirm_secs
AccuracySec=1s" &&
		io_write "$u-boot.service" 644 <<<"[Unit]
Description=Roll back a Tailscale change that was pending at shutdown
After=docker.service
Wants=docker.service

[Service]
Type=oneshot
TimeoutStartSec=600
ExecStart=$run rollback

[Install]
WantedBy=multi-user.target"
}
disarm() {
	io_systemctl stop opi-tailscale-rollback.timer
	io_systemctl disable opi-tailscale-boot.service
}
vars() {
	local v
	for v; do printf '%s=%q\n' "$v" "${!v}"; done
}
# load NAME: the variables the change record holds in that file
load_record() { eval "$(record "$1")"; }

# prev_setup: what runs now, so that rollback can bring back exactly that
prev_setup() {
	was_host=0 host_enabled=0 was_ctr=0 ctr_running=0 had_state=0 had_json=0
	if host_runs; then
		was_host=1
		! io_systemctl is-enabled --quiet tailscaled || host_enabled=1
	fi
	case $(ctr_state "$CTR") in
	'') ;;
	exited | created | dead) was_ctr=1 ;;
	*) was_ctr=1 ctr_running=1 ;;
	esac
	! io_exists "$STATE_DIR/state/tailscaled.state" || had_state=1
	! io_exists "$STATE_DIR/tailscaled.json" || had_json=1
}
backup() {
	local c=$STATE_DIR/change
	if ((had_state)); then
		io_cp "$STATE_DIR/state/tailscaled.state" "$c/tailscaled.state.prev" || return 1
	elif io_exists "$HOST_STATE"; then
		io_cp "$HOST_STATE" "$c/tailscaled.state.prev" || return 1
	fi
	((had_json == 0)) || io_cp "$STATE_DIR/tailscaled.json" "$c/tailscaled.json.prev"
}

prepare() { # PHASE ID
	local w
	io_mkdir "$STATE_DIR" 700 && io_rm "$STATE_DIR/change" && io_mkdir "$STATE_DIR/change" 700 || return 1
	record_put id "$2" && record_put phase "$1" || return 1
	if [[ $1 == image ]]; then
		# a leftover of an earlier run must not pass for the container this change replaces
		[[ -z $(ctr_state "$CTR_PREV") ]] || io_ctr_rm "$CTR_PREV" || return 1
		prev_setup
		record_put prev "$(vars was_host host_enabled was_ctr ctr_running had_state had_json)" && backup || return 1
	else
		record_put settings.prev "$(vars node old_tags old_routes old_ip leftover do_tags do_routes)" || return 1
	fi
	for w in "${warns[@]}"; do
		record_put warn "$(record warn)"$'\n'"$w" || return 1
	done
	io_write "$STATE_DIR/run.sh" 700 <<<"$(run_script)" && write_units && io_systemctl daemon-reload &&
		io_systemctl enable opi-tailscale-boot.service && io_systemctl restart opi-tailscale-rollback.timer
}
# start_change PHASE: record, arm the rollback, then hand over to the change unit
start_change() {
	local id
	id=$(first_line "$(io_random_hex)")
	[[ $id =~ ^[0-9a-f]{16}$ ]] || return 11
	# the secret reaches the disk only once a timer and a boot unit stand by to delete it
	if prepare "$1" "$id" && write_state changing &&
		record_put env "$(vars secret tags want_ip routes hostname extra exit_node port image version)" &&
		io_systemctl start opi-tailscale-change.service; then
		say "state changing change $id"
		return 0
	fi
	# the running setup has not changed yet
	if write_state rolled-back; then
		io_rm "$STATE_DIR/change/env"
		disarm
	fi
	say "state rolled-back change $id"
	return 11
}

# --- the change unit ------------------------------------------------------------------------------------------
config() { # [AUTHKEY]
	local x=false
	[[ $exit_node != 1 ]] || x=true
	printf '{\n  "Version": "alpha0",\n  "Locked": false,\n'
	[[ -z $control_url ]] || printf '  "ServerURL": "%s",\n' "$control_url"
	[[ -z ${1-} ]] || printf '  "AuthKey": "%s",\n' "$1"
	printf '  "Hostname": "%s",\n  "AdvertiseExitNode": %s,\n  "AdvertiseRoutes": %s,\n' "$hostname" "$x" "$(json_list "$routes")"
	printf '  "RunSSHServer": false,\n  "acceptRoutes": false,\n  "acceptDNS": false\n}'
}
write_config() { io_write "$STATE_DIR/tailscaled.json" 600 <<<"$(config "${1-}")"; }
mint_key() {
	authkey=$(first_line "$(io_api_authkey "$tags")")
	[[ $authkey =~ ^[A-Za-z0-9_-]+$ ]] || { warn api-failed; return 1; }
}
forwards() { [[ $exit_node == 1 || -n $routes ]]; }
sysctls() {
	local iface k old want=
	forwards || return 0
	iface=$(first_line "$(io_default_iface)")
	old=$'\n'$(io_read "$SYSCTL_CONF")$'\n'
	# IPv6 forwarding makes the kernel ignore router advertisements unless accept_ra is 2
	for k in default $iface; do
		if [[ $(io_sysctl_get "net.ipv6.conf.$k.accept_ra") == 1 || $old == *$'\n'"net.ipv6.conf.$k.accept_ra = 2"$'\n'* ]]; then
			want+="net.ipv6.conf.$k.accept_ra = 2"$'\n'
		fi
	done
	want+="net.ipv4.ip_forward = 1"
	[[ -z $(io_sysctl_get net.ipv6.conf.all.forwarding) ]] || want+=$'\nnet.ipv6.conf.all.forwarding = 1'
	# strict reverse path filtering drops forwarded exit node traffic
	if [[ $(io_sysctl_get net.ipv4.conf.all.rp_filter) == 1 || $old == *$'\nnet.ipv4.conf.all.rp_filter = 2\n'* ]]; then
		want+=$'\nnet.ipv4.conf.all.rp_filter = 2'
	fi
	io_write "$SYSCTL_CONF" 644 <<<"$want" && io_sysctl_apply "$SYSCTL_CONF"
}
# A legacy iptables FORWARD DROP policy (Docker, ufw) overrides the nftables accept of tailscaled.
forward_rules() {
	local bins b q script=$'#!/bin/bash\nrc=0'
	forwards || return 0
	bins=$(io_legacy_drop)
	[[ -n $bins ]] || return 0
	for b in $bins; do
		printf -v q %q "$b"
		script+=$'\n'"$q -w -N ts-docker-forward 2>/dev/null"
		script+=$'\n'"$q -w -F ts-docker-forward || rc=1"
		script+=$'\n'"$q -w -A ts-docker-forward -i tailscale0 -j ACCEPT || rc=1"
		script+=$'\n'"$q -w -A ts-docker-forward -o tailscale0 -j ACCEPT || rc=1"
		script+=$'\n'"$q -w -C FORWARD -j ts-docker-forward 2>/dev/null || $q -w -I FORWARD 1 -j ts-docker-forward || rc=1"
	done
	io_write "$STATE_DIR/forward-rules" 755 <<<"$script"$'\nexit $rc' || return 1
	io_write "$UNIT_DIR/tailscale-docker-forward.service" 644 <<<"[Unit]
Description=Let tailscale0 traffic past a legacy iptables FORWARD DROP policy
After=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash $STATE_DIR/forward-rules

[Install]
WantedBy=multi-user.target" || return 1
	io_systemctl daemon-reload && io_systemctl enable tailscale-docker-forward.service || return 1
	for b in $bins; do
		io_iptables "$b" -w 10 -N ts-docker-forward
		io_iptables "$b" -w 10 -F ts-docker-forward &&
			io_iptables "$b" -w 10 -A ts-docker-forward -i tailscale0 -j ACCEPT &&
			io_iptables "$b" -w 10 -A ts-docker-forward -o tailscale0 -j ACCEPT || return 1
		io_iptables "$b" -w 10 -C FORWARD -j ts-docker-forward ||
			io_iptables "$b" -w 10 -I FORWARD 1 -j ts-docker-forward || return 1
	done
}
run_container() {
	io_docker_run -d --name "$CTR" \
		--label "tailscale-docker.spec=$(spec_of)" \
		--restart unless-stopped \
		--network host \
		--device /dev/net/tun:/dev/net/tun \
		--cap-drop ALL --cap-add NET_ADMIN --cap-add NET_RAW \
		--security-opt no-new-privileges \
		--read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=16m \
		-v "$STATE_DIR/state:/var/lib/tailscale" \
		-v /run/tailscale:/var/run/tailscale \
		-v "$STATE_DIR/tailscaled.json:/etc/tailscale/tailscaled.json:ro" \
		--oom-score-adj -500 --cpu-shares 512 \
		--memory 128m --memory-swap 128m --pids-limit 64 \
		--log-driver json-file --log-opt max-size=1m --log-opt max-file=1 \
		-e GOMEMLIMIT=96MiB \
		-e TS_TAILSCALED_EXTRA_ARGS="$extra" \
		"$image" --config=/etc/tailscale/tailscaled.json --port="$port" >/dev/null
}
# wait_ready [Running]: without the argument a logged out daemon counts too. 90 s, under the unit's 280.
wait_ready() {
	local i b
	for ((i = 0; i < 45; i++)); do
		if [[ $(ctr_state "$CTR") == running ]]; then
			b=$(backend)
			[[ $b == Running || ($b == NeedsLogin && ${1-} != Running) ]] && return 0
		fi
		io_sleep 2
	done
	return 1
}
# recover_identity [IP]: go back to the original machine's saved identity, which keeps its address and tags
recover_identity() {
	local cand state=$STATE_DIR/state/tailscaled.state was
	was=$(node_id)
	for cand in "$HOST_STATE" "$HOST_STATE.moved-to-docker"; do
		io_exists "$cand" || continue
		[[ $(io_read "$cand") != "$(io_read "$state")" ]] || continue
		io_ctr_stop "$CTR" && io_cp "$state" "$state.before-recovery" && io_cp "$cand" "$state" || return 1
		io_ctr_start "$CTR" || return 1
		if wait_ready Running && [[ -z ${1-} || $(node_ip) == "$1" ]]; then
			# the machine this node was until now is removed at confirm
			[[ -z ${1-} || -z $was || $was == "$(node_id)" ]] || record_put leftover "$was"
			return 0
		fi
		io_ctr_stop "$CTR" && io_mv "$state.before-recovery" "$state" && io_ctr_start "$CTR" || return 1
	done
}
local_checks() {
	local v
	io_link_exists tailscale0 || return 1
	[[ $(io_nft_ruleset) == *ts-forward* ]] || return 1
	if forwards; then
		[[ $(io_sysctl_get net.ipv4.ip_forward) == 1 ]] || return 1
		v=$(io_sysctl_get net.ipv6.conf.all.forwarding)
		[[ -z $v || $v == 1 ]] || return 1
	fi
	v=$(io_ts get advertise-routes) || return 1
	v=$(first_line "$v")
	same_set "${v// /}" "$routes"
}
phase_image() {
	local state=$STATE_DIR/state/tailscaled.state adopted=0 authkey=
	load_record prev
	if ((was_host)); then
		io_systemctl disable --now tailscaled && io_systemctl mask tailscaled || return 1
	fi
	io_mkdir "$STATE_DIR/state" 700 || return 1
	if ! io_exists "$state" && io_exists "$HOST_STATE"; then
		io_cp "$HOST_STATE" "$state" || return 1
		adopted=1
	fi
	record_put adopted "$adopted" || return 1
	io_exists "$state" || mint_key || return 1
	write_config "$authkey" && sysctls && forward_rules || return 1
	if [[ -n $(ctr_state "$CTR") ]]; then
		io_ctr_stop "$CTR" && io_ctr_rename "$CTR" "$CTR_PREV" || return 1
	fi
	run_container || return 1
	wait_ready ${authkey:+Running} || return 1
	if [[ $(backend) == NeedsLogin ]]; then
		recover_identity || return 1
	elif [[ -n $want_ip && $(node_ip) != "$want_ip" ]]; then
		recover_identity "$want_ip" || return 1
	fi
	if [[ -z $authkey && $(backend) == NeedsLogin ]]; then
		mint_key && write_config "$authkey" && io_ctr_stop "$CTR" && io_ctr_start "$CTR" || return 1
	fi
	wait_ready Running || return 1
	[[ -z $authkey ]] || write_config || return 1
	local_checks || return 1
	io_have tailscale || io_write /usr/local/bin/tailscale 755 <<<'#!/bin/sh
if [ "$(id -u)" -eq 0 ]; then exec docker exec -i tailscale tailscale "$@"; fi
exec sudo docker exec -i tailscale tailscale "$@"'
	return 0
}
phase_settings() {
	load_record settings.prev
	if ((do_tags)); then
		record_put did-tags 1 || return 1
		# the marker stays on failure: a call that timed out may still have been applied
		io_api_tags_set "$node" "$tags" || { warn api-failed; return 1; }
		record_put did-tags applied || return 1
	fi
	if ((do_routes)); then
		record_put did-routes 1 || return 1
		io_api_routes_set "$node" "$(want_routes)" || { warn api-failed; return 1; }
		record_put did-routes applied || return 1
		same_set "$(first_line "$(io_api_routes_get "$node")")" "$(want_routes)" || warn routes-not-approved
	fi
	[[ $(backend) == Running ]]
}
phase_ip() {
	local i
	load_record settings.prev
	if [[ -n $leftover ]]; then
		io_api_delete "$leftover" || { warn api-failed; return 1; }
	fi
	record_put did-ip 1 || return 1
	if ! io_api_ip_set "$node" "$want_ip"; then
		warn ip-refused
		return 0
	fi
	record_put did-ip applied || return 1
	for ((i = 0; i < 30; i++)); do
		[[ $(node_ip) == "$want_ip" ]] && return 0
		io_sleep 2
	done
	return 1
}
change() {
	local phase
	io_lock || return 13
	[[ $(current_state) == changing ]] || { say_state; return; }
	phase=$(record phase)
	load_record env
	if [[ $phase == @(image|settings|ip) ]] && "phase_$phase" && write_state awaiting-confirm; then
		say_state
	else
		restore
	fi
}

# --- rollback and confirm -------------------------------------------------------------------------------------
# restore_image: back to what ran before. It never needs the new image, and running it twice is safe.
restore_image() {
	local state=$STATE_DIR/state/tailscaled.state json=$STATE_DIR/tailscaled.json c=$STATE_DIR/change rc=0
	load_record prev
	# a failed step never stops the later ones: the host daemon is the way back in
	io_docker_ok || rc=1
	if ((was_ctr)); then
		# without a renamed container, the one under CTR is still the previous one
		if [[ -n $(ctr_state "$CTR_PREV") ]]; then
			{ [[ -z $(ctr_state "$CTR") ]] || io_ctr_rm "$CTR"; } && io_ctr_rename "$CTR_PREV" "$CTR" || rc=1
		fi
		io_ctr_stop "$CTR" || rc=1
	elif [[ -n $(ctr_state "$CTR") ]]; then
		io_ctr_rm "$CTR" || { io_ctr_stop "$CTR"; rc=1; }
	fi
	if ((had_state)); then
		io_cp "$c/tailscaled.state.prev" "$state" || rc=1
	else
		io_rm "$state" || rc=1
	fi
	if ((had_json)); then
		io_cp "$c/tailscaled.json.prev" "$json" || rc=1
	else
		io_rm "$json" || rc=1
	fi
	# while the previous container still has its other name, CTR is the new one
	if ((ctr_running)); then
		if [[ -z $(ctr_state "$CTR_PREV") ]]; then
			io_ctr_start "$CTR" || rc=1
		else
			# the new one could not be removed; stopped, it leaves room for the previous one under its other name
			[[ $(ctr_state "$CTR") == running ]] || io_ctr_start "$CTR_PREV"
			rc=1
		fi
	fi
	if ((was_host)); then
		io_systemctl unmask tailscaled || rc=1
		if ((host_enabled)); then
			io_systemctl enable --now tailscaled || rc=1
		else
			io_systemctl start tailscaled || rc=1
		fi
	fi
	return "$rc"
}
# api_retry CMD...: three attempts, for undoing what the control server holds
api_retry() {
	local i
	for i in 1 2 3; do
		"$@" && return 0
		((i == 3)) || io_sleep 5
	done
	return 1
}
# Each marker stays until its undo succeeded. The old value is written first, because the daemon and the control
# server may still report it. A refused call may have changed nothing, so an unapplied change is then compared:
# a client without the right to write does not leave the rollback failed for good.
restore_api() {
	local c=$STATE_DIR/change ok=0
	load_record settings.prev
	if io_exists "$c/did-tags"; then
		if api_retry io_api_tags_set "$node" "$old_tags" ||
			{ [[ $(record did-tags) != applied ]] && same_set "$(node_tags)" "$old_tags"; }; then
			io_rm "$c/did-tags"
		else
			ok=1
		fi
	fi
	if io_exists "$c/did-routes"; then
		if api_retry io_api_routes_set "$node" "$old_routes" ||
			{ [[ $(record did-routes) != applied ]] && routes_are "$old_routes"; }; then
			io_rm "$c/did-routes"
		else
			ok=1
		fi
	fi
	if io_exists "$c/did-ip"; then
		if [[ $(record did-ip) != applied && $(node_ip) == "$old_ip" ]] || api_retry io_api_ip_set "$node" "$old_ip"; then
			io_rm "$c/did-ip"
		else
			ok=1
		fi
	fi
	((ok == 0)) || warn api-failed
	return "$ok"
}
# routes_are ROUTES: the control server answered and approves exactly these
routes_are() {
	local v
	v=$(io_api_routes_get "$node") && same_set "$(first_line "$v")" "$1"
}
restore() {
	local result=rolled-back phase
	phase=$(record phase)
	if [[ $phase == image ]]; then
		restore_image || result=rollback-failed
	else
		restore_api || result=rollback-failed
	fi
	# until the result is on disk, keep everything; a fired timer does not fire again on its own
	if ! write_state "$result"; then
		io_systemctl restart opi-tailscale-rollback.timer
		say_state
		return 12
	fi
	# after a failed rollback the saved node state is what a person restores from
	if [[ $result == rolled-back ]]; then
		io_rm "$STATE_DIR/change/tailscaled.state.prev" "$STATE_DIR/state/tailscaled.state.before-recovery"
	fi
	io_rm "$STATE_DIR/change/env"
	if [[ $result == rollback-failed && $phase == image ]]; then
		# the boot unit stays, to try the rollback again
		io_systemctl stop opi-tailscale-rollback.timer
	else
		disarm
	fi
	say_state
}
# A failed image rollback needs no secret, so it can be tried again.
retryable() { [[ $(current_state) == rollback-failed && $(record phase) == image ]]; }
rollback() {
	if ! pending && ! retryable; then
		# an apply may be arming a new change right now; look again under its lock
		io_lock || return 13
		# a change armed while this waited has its own timer
		! pending || return 0
		if ! retryable; then
			io_rm "$STATE_DIR/change/env"
			disarm
			[[ $(current_state) == confirmed ]] || say_state
			return
		fi
	fi
	# a stuck change unit holds the lock
	io_systemctl stop opi-tailscale-change.service
	io_lock || return 13
	pending || retryable || { say_state; return; }
	load_record env
	restore
}

# after a confirmed image change: retire what it replaced
retire() {
	local last=() keep i leftover
	load_record prev
	mapfile -t last <<<"$(io_read "$STATE_DIR/confirmed")"
	if [[ ${last[0]-} == "$image" ]]; then
		keep=$image$'\n'${last[1]-}
	else
		keep=$image$'\n'${last[0]-}
	fi
	io_write "$STATE_DIR/confirmed" 600 <<<"$keep"
	if [[ $(record adopted) == 1 || $was_host == 1 ]]; then
		# a second copy of the node key, which a host tailscaled started later would use
		! io_exists "$HOST_STATE" || io_mv "$HOST_STATE" "$HOST_STATE.moved-to-docker"
		if ((was_host == 0)) && io_systemctl cat tailscaled; then
			io_systemctl disable tailscaled
			io_systemctl mask tailscaled
		fi
	fi
	[[ -z $(ctr_state "$CTR_PREV") ]] || io_ctr_rm "$CTR_PREV"
	io_rm "$STATE_DIR/state/tailscaled.state.before-recovery"
	leftover=$(record leftover)
	[[ -z $leftover ]] || io_api_delete "$leftover" || warn api-failed
	for i in $(io_images); do
		[[ $'\n'$keep$'\n' == *"@${i##*@}"$'\n'* ]] || io_rmi "$i"
	done
}
confirm() { # CHANGE_ID
	io_lock || { say_state; return 13; }
	[[ -n $1 && $1 == "$(current_id)" ]] || { say_state; return 13; }
	case $(current_state) in
	awaiting-confirm) ;;
	changing) say_state; return 13 ;;
	*) say_state; return ;;
	esac
	load_record env
	write_state confirmed || return 13
	[[ $(record phase) != image ]] || retire
	io_rm "$STATE_DIR/change/env" "$STATE_DIR/change/tailscaled.state.prev"
	disarm
	say_state
}

# --- modes ----------------------------------------------------------------------------------------------------
status() {
	local w id
	while IFS= read -r w; do
		[[ $w != @(serve-configured|ssh-enabled|quad100-dns|untagged-node|routes-not-approved|ip-refused|ip-taken|api-failed|settings-not-applied) ]] ||
			say "warn $w"
	done <<<"$(record warn)"
	! id=$(node_id) || say "node $id"
	say_state
}
# pending: true while a change waits for its unit or its confirmation
pending() { [[ $(current_state) == @(changing|awaiting-confirm) ]]; }
earn_pending() {
	[[ $(io_read "$HG_STATE") == @(changing|awaiting-confirm) || $(io_read "$PS_STATE") == @(changing|awaiting-confirm) ]]
}
check() {
	local kind v
	read_inputs && preflight || return
	say 'preflight pass'
	kind=$(image_change)
	if [[ $kind == none ]]; then
		v=$(node_tags)
		if [[ -n $v ]] && ! same_set "$v" "$tags"; then
			kind=settings
		elif [[ -n $want_ip && $(node_ip) != "$want_ip" ]]; then
			kind=ip
		fi
	fi
	say "change $kind"
	v=$(deployed_version)
	say "version deployed ${v:-unknown}"
	say "version target $version"
	warnings
}
apply() {
	local kind v
	read_inputs || return
	io_lock || { say_state; return 13; }
	! pending && ! earn_pending || { say_state; return 13; }
	preflight || return
	kind=$(image_change)
	if [[ $kind != none ]]; then
		io_pull "$image" || { refuse image; return; }
		v=$(io_docker_run --rm --network none --cap-drop ALL --read-only "$image" --version)
		[[ $(first_line "$v") == "$version" ]] || { refuse version; return; }
	fi
	say 'preflight pass'
	warnings
	say "change $kind"
	if [[ $kind == none ]]; then
		# a converged node still gets its kernel settings and firewall rules back
		local rc=0
		sysctls || rc=1
		forward_rules || rc=1
		((rc == 0)) || warn settings-not-applied
		return "$rc"
	fi
	start_change image
}
# scrub: an interrupted run can leave the secret behind; without a pending change nothing needs it
scrub() {
	io_exists "$STATE_DIR/change/env" && ! pending && io_lock && ! pending || return 0
	io_rm "$STATE_DIR/change/env"
}
# settings and ip change what the control server holds for a converged node, each with its own confirm
api_phase() { # settings|ip
	local kind node old_tags= old_routes= old_ip= leftover= do_tags=0 do_routes=0 holder id name online held
	read_inputs || return
	io_lock || { say_state; return 13; }
	! pending && ! earn_pending || { say_state; return 13; }
	preflight || return
	say 'preflight pass'
	kind=$(image_change)
	[[ $kind == none ]] || { say "change $kind"; return 0; }
	if [[ $1 == ip && (-z $want_ip || $(node_ip) == "$want_ip") ]]; then
		say 'change none'
		return 0
	fi
	node=$(node_id) || { warn api-failed; say 'change none'; return 0; }
	if [[ $1 == settings ]]; then
		old_tags=$(node_tags)
		if [[ -z $old_tags ]]; then
			warn untagged-node
		elif ! same_set "$old_tags" "$tags"; then
			do_tags=1
		fi
		old_routes=$(io_api_routes_get "$node") || { warn api-failed; say 'change none'; return 0; }
		old_routes=$(first_line "$old_routes")
		[[ $old_routes =~ ^[0-9A-Fa-f:./,]*$ ]] || { warn api-failed; say 'change none'; return 0; }
		same_set "$old_routes" "$(want_routes)" || do_routes=1
		((do_tags || do_routes)) || { say 'change none'; return 0; }
	else
		old_ip=$(node_ip) && holder=$(io_api_ip_holder "$want_ip") || { warn api-failed; say 'change none'; return 0; }
		read -r id name online held <<<"$(first_line "$holder")"
		if [[ -n ${id-} && $id != "$node" ]]; then
			# only this Pi's own offline leftover may make room: same name and same tags
			if [[ $id =~ ^[A-Za-z0-9]{1,32}$ && $name == "$hostname" && $online == false && -n $held ]] &&
				same_set "$held" "$tags"; then
				leftover=$id
			else
				warn ip-taken
				say 'change none'
				return 0
			fi
		fi
	fi
	say "change $1"
	start_change "$1"
}

main() {
	mode=${1-}
	local client=${2-} id=
	set -uo pipefail
	LC_ALL=C
	# nothing but say() may print: command output can hold names, addresses and keys
	exec 3>&1 >/dev/null 2>&1
	secret=${OPI_IN_TAILSCALE_OAUTH_CLIENT_SECRET-}
	export -n secret OPI_IN_TAILSCALE_OAUTH_CLIENT_SECRET
	warns=() api_hdr=
	scrub
	case $mode in
	change) change ;;
	rollback) rollback ;;
	check | apply | settings | ip | status | confirm)
		if [[ $mode == confirm ]]; then
			id=${2-} client=${3-}
		fi
		[[ $client =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3}|[0-9A-Fa-f]*:[0-9A-Fa-f:]+)$ ]] || { refuse 'input CLIENT_ADDR'; return; }
		case $mode in
		check) check ;;
		apply) apply ;;
		settings | ip) api_phase "$mode" ;;
		status) status ;;
		confirm) confirm "$id" ;;
		esac
		;;
	*) return 10 ;;
	esac
}
if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]} == "$0" ]]; then
	main "$@" </dev/null
fi
