#!/usr/bin/bash
# Deploys Honeygain on the Orange Pi and reverts itself unless confirmed (specs/023-opi-honeygain, step S3).
# packetstream.sh is sent after this file and runs the same machinery: it sets the variables below and redefines the
# hooks (specs/024-opi-packetstream, "Parameterised").
# The CI job sends earn-net.sh, which holds the shared network and its lock, and then this file over SSH on
# stdin of bash -s.
#   bash -s -- check|apply|status
#   bash -s -- confirm CHANGE_ID
# Values arrive as OPI_IN_* variables. The CI log is public: only say() prints. Every device command is an io_*
# function, which the tests replace. The units run a generated run.sh with "change", "rollback" or "supervise".

APP=honeygain
STATE_DIR=/var/lib/honeygain-deploy
# shared with tailscale.sh: one change on the device at a time
LOCK_FILE=/run/opi-tailscale.lock
TS_STATE=/var/lib/tailscale-docker/change/state
CHANGE_MARK=/run/opi-honeygain.change
CTR=honeygain
CTR_PREV=honeygain-previous
CTR_NEXT=honeygain-next
UNIT=opi-honeygain
OLD_SCRIPT=/usr/local/sbin/honeygain-dns-lock
OLD_UNIT=honeygain-dns-lock.service
OLD_CHAIN=HONEYGAIN-DNS
OLD_NET=$HG_OLD_NET
OLD_BRIDGE=$HG_OLD_BRIDGE
OLD_SUBNET=$HG_OLD_SUBNET
# the other app's change record: one change at a time
PEER_STATE=/var/lib/packetstream-deploy/change/state
image_re='^docker\.io/sudtanj/honeygain:[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}@sha256:[0-9a-f]{64}$'
# raise when the fixed flags of create_container change, so that apply replaces the container
LIMITS=1
confirm_secs=300
# how long a new container must stay up before it can be confirmed
settle_secs=20

# --- device commands ----------------------------------------------------------------------------------------
io_arch() { uname -m; }
io_hostname() { hostname -s; }
io_have() { command -v "$1" >/dev/null 2>&1 || [[ -x /usr/sbin/$1 || -x /sbin/$1 ]]; }
io_systemd() { [[ -d /run/systemd/system ]] && io_have systemctl; }
io_free_mb() {
	local p=$1 avail
	while [[ ! -d $p && $p == /*/* ]]; do p=${p%/*}; done
	{ read -r _ && read -r _ _ _ avail _; } < <(timeout 20 df -P -B1000000 "$p" 2>/dev/null) || return 1
	printf '%s\n' "$avail"
}
io_docker_ok() { timeout 30 docker info >/dev/null 2>&1; }
io_docker_memlimit() { [[ $(timeout 30 docker info --format '{{.MemoryLimit}}' 2>/dev/null) == true ]]; }
io_docker_root() { timeout 30 docker info --format '{{.DockerRootDir}}' 2>/dev/null; }
# by digest alone: a registry resolves name:tag@digest by the tag and then checks the digest, so a tag that
# moved or does not exist would fail an image that is there
io_manifest() {
	local repo=${1%@*}
	timeout 60 docker manifest inspect "${repo%:*}@${1##*@}" >/dev/null 2>&1
}
io_pull() {
	local i
	for i in 1 2 3; do
		timeout 300 docker pull -q "$1" >/dev/null 2>&1 && return 0
		((i == 3)) || sleep $((i * 5))
	done
	return 1
}
io_image_version() {
	timeout 30 docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}' "$1" 2>/dev/null
}
io_images() {
	local repo tag digest
	while read -r repo tag digest; do
		[[ $repo == *sudtanj/"$APP" ]] || continue
		if [[ $digest == sha256:* ]]; then
			printf 'docker.io/sudtanj/%s@%s\n' "$APP" "$digest"
		else
			printf 'docker.io/sudtanj/%s:%s\n' "$APP" "$tag"
		fi
	done < <(timeout 30 docker images --digests --format '{{.Repository}} {{.Tag}} {{.Digest}}' 2>/dev/null)
}
io_rmi() { timeout 60 docker rmi "$1" >/dev/null 2>&1; }
io_docker_create() { timeout 120 docker create "$@" >/dev/null 2>&1; }
io_ctr_id() { timeout 30 docker inspect -f '{{.Id}}' "$1" 2>/dev/null; }
io_ctr_image() { timeout 30 docker inspect -f '{{.Config.Image}}' "$1" 2>/dev/null; }
io_ctr_label() { timeout 30 docker inspect -f "{{index .Config.Labels \"$2\"}}" "$1" 2>/dev/null; }
io_ctr_args() { timeout 30 docker inspect -f '{{range .Args}}{{println .}}{{end}}' "$1" 2>/dev/null; }
io_ctr_netmode() { timeout 30 docker inspect -f '{{.HostConfig.NetworkMode}}' "$1" 2>/dev/null; }
io_ctr_restart() { timeout 30 docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$1" 2>/dev/null; }
io_ctr_restart_set() { timeout 30 docker update --restart "$2" "$1" >/dev/null 2>&1; }
io_ctr_started() { timeout 30 docker inspect -f '{{.State.StartedAt}}' "$1" 2>/dev/null; }
io_ctr_oom() { timeout 30 docker inspect -f '{{.State.OOMKilled}}' "$1" 2>/dev/null; }
io_ctr_exit() { timeout 30 docker inspect -f '{{.State.ExitCode}}' "$1" 2>/dev/null; }
io_ctr_pid() { timeout 30 docker inspect -f '{{.State.Pid}}' "$1" 2>/dev/null; }
io_ctr_start() { timeout 60 docker start "$1" >/dev/null 2>&1; }
# io_ctr_stop NAME [GRACE_SECONDS]
io_ctr_stop() { timeout 60 docker stop -t "${2:-10}" "$1" >/dev/null 2>&1; }
io_ctr_rm() { timeout 60 docker rm -f "$1" >/dev/null 2>&1; }
io_ctr_rename() { timeout 30 docker rename "$1" "$2" >/dev/null 2>&1; }
# 1 when NAME still runs after SECONDS
io_ctr_wait() {
	local rc=0
	timeout "$2" docker wait "$1" >/dev/null 2>&1 || rc=$?
	((rc != 124))
}
io_earn_lock() { timeout 120 bash "$EARN_DIR/lock.sh" "$1"; }
io_route_dev() {
	local out
	out=$(timeout 20 "$(command -v ip || echo /usr/sbin/ip)" route get "$1" 2>/dev/null) || return 1
	[[ $out =~ \ dev\ ([A-Za-z0-9._-]+) ]] && printf '%s\n' "${BASH_REMATCH[1]}"
}
cgroup_dir() {
	local l
	while read -r l; do
		[[ $l == 0::* ]] && { printf '/sys/fs/cgroup%s' "${l#0::}"; return 0; }
	done <"/proc/$1/cgroup"
	return 1
}
io_cpu_usage() {
	local d k v
	d=$(cgroup_dir "$1") || return 1
	while read -r k v; do
		[[ $k == usage_usec ]] && { printf '%s\n' "$v"; return 0; }
	done <"$d/cpu.stat"
	return 1
}
io_cgroup_mem() {
	local d v
	d=$(cgroup_dir "$1") && read -r v <"$d/memory.current" && printf '%s\n' "$v"
}
# seconds since the process started, from two monotonic clocks
io_proc_age() {
	local up stat f hz
	read -r up _ </proc/uptime || return 1
	stat=$(<"/proc/$1/stat") || return 1
	# the command name may hold spaces; the start time is the 20th field after it
	read -r -a f <<<"${stat##*) }"
	hz=$(getconf CLK_TCK 2>/dev/null) || hz=100
	printf '%s\n' $((${up%.*} - f[19] / hz))
}
io_iptables() { timeout 20 iptables "$@" >/dev/null 2>&1; }
io_old_lock() { timeout 30 "$OLD_SCRIPT" >/dev/null 2>&1; }
io_lock() {
	local old rc=0
	old=$(umask)
	umask 077
	exec 9>"$LOCK_FILE" || rc=1
	umask "$old"
	((rc == 0)) || return 1
	# the units wait for a run that is finishing; an SSH session reports busy at once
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
io_cp() { cp -p -- "$1" "$2" 2>/dev/null; }
io_sync() { sync; }

# --- output and the change record ------------------------------------------------------------------------------
say() { printf 'opi-%s: %s\n' "$APP" "$1" >&3; }
# warn CODE: also kept with the change, because nothing reads the journal of the unit that runs it
warn() {
	say "warn $1"
	[[ $mode != @(change|rollback|confirm|supervise) ]] || [[ $'\n'$(record warn)$'\n' == *$'\n'"$1"$'\n'* ]] ||
		record_put warn "$(record warn)"$'\n'"$1"
}
# say_exit settle|start: kept with the change, as warn does
say_exit() {
	local code oom=unknown
	code=$(io_ctr_exit "$CTR")
	[[ $code =~ ^[0-9]{1,3}$ ]] || code=unknown
	case $(io_ctr_oom "$CTR") in
	true) oom=yes ;;
	false) oom=no ;;
	esac
	record_put "$1-exit" "$1 exit $code oom $oom"
	say "$1 exit $code oom $oom"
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
pending() { [[ $(current_state) == @(changing|awaiting-confirm) ]]; }
vars() {
	local v
	for v; do printf '%s=%q\n' "$v" "${!v}"; done
}
load_record() { eval "$(record "$1")"; }

# --- inputs, preflight and what apply would do -----------------------------------------------------------------
device_ok() { [[ $1 =~ ^[A-Za-z0-9._-]{1,56}$ ]]; }
app_env() {
	email=${OPI_IN_HONEYGAIN_EMAIL-} password=${OPI_IN_HONEYGAIN_PASSWORD-} device=${OPI_IN_HONEYGAIN_DEVICE-}
}
# what another app adds at the end of preflight and of the usage lines
app_preflight() { :; }
app_usage() { :; }
# check gets no account values
read_inputs() {
	if [[ $mode == apply ]]; then
		[[ -n $email && $email != *$'\n'* ]] || { refuse 'input HONEYGAIN_EMAIL'; return; }
		[[ -n $password && $password != *$'\n'* ]] || { refuse 'input HONEYGAIN_PASSWORD'; return; }
		[[ -z $device ]] || device_ok "$device" || { refuse 'input HONEYGAIN_DEVICE'; return; }
	fi
	[[ $image =~ $image_re ]] || { refuse 'input IMAGE'; return; }
	version=${image%@*}
	version=${version##*:}
	if [[ $mode == apply && -z $device ]]; then
		device=$(io_hostname)
		device=${device:0:56}
		device_ok "$device" || { refuse 'input HONEYGAIN_DEVICE'; return; }
	fi
}
# the old network holds nothing but Honeygain; the shared one nothing but known apps
networks_ok() {
	local n v names
	[[ $(io_route_dev 94.140.14.15) != tailscale0 ]] || return 1
	v=$(io_net_list "$OLD_NET") || return 1
	if [[ -n $v ]]; then
		earn_net_ok "$OLD_NET" || return 1
		names=$(io_net_members "$OLD_NET") || return 1
		for n in $names; do
			[[ $n == "$CTR" ]] || return 1
		done
	fi
	v=$(io_net_list "$EARN_NET") || return 1
	if [[ -n $v ]]; then
		earn_net_ok "$EARN_NET" && earn_members || return 1
	fi
}
preflight() {
	local p v
	[[ $(io_arch) == aarch64 ]] || { refuse arch; return; }
	for p in docker nft ip systemctl flock od cp; do
		io_have "$p" || { refuse tools; return; }
	done
	io_systemd || { refuse systemd; return; }
	io_docker_ok || { refuse docker; return; }
	io_docker_memlimit || { refuse cgroup; return; }
	v=$(earn_preflight) || { refuse "$v"; return; }
	for p in "$(io_docker_root)" /var/lib; do
		v=$(io_free_mb "$p")
		[[ -n $p && $v =~ ^[0-9]{1,12}$ ]] && ((10#$v >= 200)) || { refuse disk; return; }
	done
	[[ $(current_state) != rollback-failed ]] || { refuse rollback-failed; return; }
	networks_ok || { refuse network; return; }
	# apply pulls instead
	[[ $mode != check ]] || io_manifest "$image" || { refuse image; return; }
	app_preflight
}

spec_of() { printf '%s|%s' "$image" "$LIMITS"; }
# The credentials and the name are compared as the container holds them; nothing derived from them is stored.
args_match() {
	local a
	mapfile -t a <<<"$(io_ctr_args "$CTR")"
	# the last seven are the ones create_container passed, after any the image entrypoint holds
	((${#a[@]} >= 7)) || return 1
	a=("${a[@]: -7}")
	[[ ${a[0]} == -tou-accept && ${a[2]} == "$email" && ${a[4]} == "$password" && ${a[6]} =~ ^"$device"-[0-9a-f]{6}$ ]]
}
# is_old: the container of infrastructure-tools
is_old() { [[ -n $(io_ctr_label "$CTR" honeygain.config) || $(io_ctr_netmode "$CTR") == "$OLD_NET" ]]; }
installed() {
	[[ $(io_read "$STATE_DIR/run.sh") == "$(run_script)" && $(io_read "$UNIT_DIR/$UNIT.service") == "$(unit_text)" &&
		$(io_read "$STATE_DIR/container.id") == "$(io_ctr_id "$CTR")" && $(io_read "$STATE_DIR/mode") == own ]] &&
		io_systemctl is-enabled --quiet "$UNIT.service" && io_systemctl is-active --quiet "$UNIT.service" &&
		earn_installed
}
classify() {
	if [[ -z $(io_ctr_state "$CTR") ]]; then
		echo install
	elif is_old; then
		echo takeover
	elif [[ $(io_ctr_label "$CTR" "opi-$APP.spec") != "$(spec_of)" || $(io_ctr_restart "$CTR") != no ]] ||
		! earn_member_ok "$CTR" || { [[ $mode == apply ]] && ! args_match; }; then
		echo replace
	elif installed; then
		echo none
	else
		echo repair
	fi
}

# --- usage and health ------------------------------------------------------------------------------------------
# cpu_percent USAGE_USEC SECONDS: percent of one core, two decimals
cpu_percent() {
	local h
	[[ $1 =~ ^[0-9]{1,15}$ && $2 =~ ^[1-9][0-9]{0,7}$ ]] || return 1
	h=$((10#$1 / (10#$2 * 100)))
	printf '%d.%02d\n' $((h / 100)) $((h % 100))
}
say_usage() {
	local pid mem age cpu
	if [[ $(io_ctr_state "$CTR") != running ]] || ! pid=$(io_ctr_pid "$CTR") || ! mem=$(io_cgroup_mem "$pid") ||
		[[ ! $mem =~ ^[0-9]{1,11}$ ]]; then
		say 'usage none'
		return
	fi
	age=$(io_proc_age "$pid")
	if cpu=$(cpu_percent "$(io_cpu_usage "$pid")" "$age"); then
		say "usage memory-mib $((mem / 1048576)) cpu-percent $cpu over-seconds $age"
	else
		say "usage memory-mib $((mem / 1048576)) cpu-percent unknown"
	fi
	app_usage
}
# health record: "RESTARTS yes|no", written by the supervisor and reset at each change
say_health() {
	local state=stopped restarts=0 oom=no n lock
	read -r restarts oom <<<"$(io_read "$STATE_DIR/health")"
	[[ $restarts =~ ^[0-9]{1,6}$ ]] || restarts=0
	[[ $oom == yes ]] || oom=no
	n=$(io_systemctl show -p NRestarts --value "$UNIT.service")
	[[ $n =~ ^[0-9]{1,6}$ ]] && ((10#$n > 10#$restarts)) && restarts=$n
	case $(io_ctr_state "$CTR") in
	running) state=running ;;
	'') io_docker_ok || state=unknown ;;
	esac
	if [[ $oom == no ]]; then
		case $(io_ctr_oom "$CTR") in
		true) oom=yes ;;
		false) ;;
		*) [[ $state != unknown ]] || oom=unknown ;;
		esac
	fi
	io_nft_list >/dev/null
	case $? in
	0) lock=present ;;
	1) lock=missing ;;
	*) lock=unknown ;;
	esac
	say "health $state restarts $restarts oom $oom lock $lock"
}

# --- the container, run.sh and the units -----------------------------------------------------------------------
# create_container NAME DEVICE: none of these flags is configurable; raise LIMITS when one changes
create_container() {
	io_docker_create --name "$1" \
		--label "opi-$APP.spec=$(spec_of)" \
		--restart no \
		--hostname "$2" \
		--network "$EARN_NET" \
		--dns "${EARN_DNS% *}" --dns "${EARN_DNS#* }" \
		--sysctl net.ipv6.conf.all.disable_ipv6=1 \
		-v honeygain-data:/home/nonroot \
		--read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=8m \
		--cpus 0.25 --cpu-shares 256 \
		--memory 64m --memory-swap 64m --oom-score-adj 500 \
		--pids-limit 64 --user 65532:65532 \
		--cap-drop ALL --security-opt no-new-privileges \
		--log-driver json-file --log-opt max-size=1m --log-opt max-file=1 \
		"$image" -tou-accept -email "$email" -pass "$password" -device "$2"
}
run_script() {
	printf '#!/bin/bash\n'
	declare -p STATE_DIR LOCK_FILE CHANGE_MARK CTR CTR_PREV CTR_NEXT UNIT OLD_SCRIPT OLD_UNIT confirm_secs \
		APP OLD_CHAIN OLD_NET OLD_BRIDGE OLD_SUBNET PEER_STATE settle_secs EARN_VARS "${EARN_VARS[@]}" saved
	declare -f
	printf 'main "$@" </dev/null\n'
}
unit_text() {
	printf '%s\n' "[Unit]
Description=Run and watch ${APP^}
After=docker.service opi-earn-lock.service $UNIT-boot.service nftables.service
Requires=docker.service
PartOf=docker.service
PartOf=nftables.service
ReloadPropagatedFrom=nftables.service
StartLimitIntervalSec=0

[Service]
ExecStartPre=/bin/bash $EARN_DIR/lock.sh load
ExecStart=/bin/bash $STATE_DIR/run.sh supervise
ExecReload=/bin/bash $EARN_DIR/lock.sh load
ExecStopPost=-/bin/bash -c \"docker stop -t 1 $CTR\"
Restart=always
RestartSec=60
TimeoutStopSec=90

[Install]
WantedBy=multi-user.target docker.service"
}
write_units() {
	local run="/bin/bash $STATE_DIR/change/run.sh" u=$UNIT_DIR/$UNIT
	put_file "$u.service" 644 "$(unit_text)" &&
		put_file "$u-change.service" 644 "[Unit]
Description=Apply the pending ${APP^} change
After=docker.service

[Service]
Type=exec
RuntimeMaxSec=360
ExecStart=$run change" &&
		put_file "$u-rollback.service" 644 "[Unit]
Description=Roll back an unconfirmed ${APP^} change

[Service]
Type=oneshot
TimeoutStartSec=600
ExecStart=$run rollback" &&
		put_file "$u-rollback.timer" 644 "[Unit]
Description=Deadline for confirming a ${APP^} change

[Timer]
OnActiveSec=$confirm_secs
AccuracySec=1s" &&
		put_file "$u-boot.service" 644 "[Unit]
Description=Roll back a ${APP^} change that was pending at shutdown
After=docker.service
Wants=docker.service

[Service]
Type=oneshot
TimeoutStartSec=600
ExecStart=$run rollback boot

[Install]
WantedBy=multi-user.target"
}
disarm() {
	io_systemctl stop "$UNIT-rollback.timer"
	io_systemctl disable "$UNIT-boot.service"
}

# --- arming a change, in the SSH session -----------------------------------------------------------------------
# the files a change replaces, kept in the change record as NAME.prev
saved=(run.sh lock.sh lock.nft mode unit)
path_of() {
	case $1 in
	lock.*) echo "$EARN_DIR/$1" ;;
	unit) echo "$UNIT_DIR/$UNIT.service" ;;
	*) echo "${STATE_DIR:?}/$1" ;;
	esac
}
save_files() {
	local n p
	for n in "${saved[@]}"; do
		p=$(path_of "$n")
		! io_exists "$p" || io_cp "$p" "$STATE_DIR/change/$n.prev" || return 1
	done
}
# The lock is shared with the other app: one that loads stays, and no lock file is ever deleted.
restore_files() {
	local n p rc=0
	for n in "${saved[@]}"; do
		p=$(path_of "$n") || return 1
		if [[ $n == lock.* ]] && { ! io_exists "$STATE_DIR/change/$n.prev" || io_earn_lock load; }; then
			continue
		fi
		if io_exists "$STATE_DIR/change/$n.prev"; then
			io_cp "$STATE_DIR/change/$n.prev" "$p.tmp" && io_mv "$p.tmp" "$p" || rc=1
		else
			io_rm "$p" || rc=1
		fi
	done
	return "$rc"
}
# prev_setup: what runs now, so that rollback can bring back exactly that
prev_setup() {
	local v
	had=none old_id= old_dns= enabled=0
	v=$(io_ctr_state "$CTR") || return 1
	[[ -n $v ]] || return 0
	case $(io_read "$STATE_DIR/mode") in
	own) had=own ;;
	restored\ *) had=restored ;;
	*) had=old ;;
	esac
	[[ $had != own ]] || ! is_old || had=old
	old_id=$(io_ctr_id "$CTR") || return 1
	old_dns=$(io_ctr_dns "$CTR") || return 1
	! io_systemctl is-enabled --quiet "$UNIT.service" || enabled=1
}
arm() { # KIND ID
	local n run v
	io_mkdir "$STATE_DIR" 700 && io_rm "${STATE_DIR:?}/change" && io_mkdir "$STATE_DIR/change" 700 || return 1
	# leftovers of an earlier change must not pass for the containers of this one
	for n in "$CTR_NEXT" "$CTR_PREV"; do
		v=$(io_ctr_state "$n") || return 1
		[[ -z $v ]] || io_ctr_rm "$n" || return 1
	done
	record_put id "$2" && record_put kind "$1" || return 1
	prev_setup || return 1
	record_put prev "$(vars had old_id old_dns enabled)" && save_files || return 1
	# from here on files are replaced, and every one that existed has its copy
	kept=1
	run=$(run_script)
	put_file "$STATE_DIR/run.sh" 700 "$run" && put_file "$STATE_DIR/change/run.sh" 700 "$run" && earn_install &&
		write_units && io_systemctl daemon-reload && io_systemctl enable opi-earn-lock.service &&
		io_systemctl enable "$UNIT-boot.service" && io_systemctl restart "$UNIT-rollback.timer" && write_state changing
}
# peer_containers: 0 while another app has a container, or when Docker cannot tell
peer_containers() {
	local app n v
	for app in "${EARN_APPS[@]}"; do
		[[ $app != "$APP" ]] || continue
		for n in "$app" "$app-next" "$app-previous"; do
			v=$(io_ctr_state "$n") && [[ -z $v ]] || return 0
		done
	done
	return 1
}
# The running setup has not changed yet: put the saved files back.
unarm() {
	((kept == 0)) || case $had in
	own | restored)
		restore_files
		io_systemctl daemon-reload
		;;
	none)
		io_rm "$UNIT_DIR/$UNIT.service" "${STATE_DIR:?}/run.sh"
		earn_remove
		;;
	old)
		restore_files
		io_systemctl daemon-reload
		# the lock unit stays for a supervisor that was already enabled and for the other app
		((enabled)) || peer_containers || io_systemctl disable opi-earn-lock.service
		;;
	esac
	! write_state rolled-back || disarm
}
prepare_next() {
	local hex
	earn_load && earn_net_create || return 1
	hex=$(io_random_hex)
	[[ $hex =~ ^[0-9a-f]{16}$ ]] && create_container "$CTR_NEXT" "$device-${hex:0:6}"
}
start_change() { # KIND
	local id
	id=$(io_random_hex)
	[[ $id =~ ^[0-9a-f]{16}$ ]] || return 11
	had= kept=0
	if ! arm "$1" "$id"; then
		unarm
		say "state rolled-back change $id"
		return 11
	fi
	if prepare_next && io_systemctl start "$UNIT-change.service"; then
		say "state changing change $id"
		return 0
	fi
	restore
}

# --- the change unit -------------------------------------------------------------------------------------------
wait_running() {
	local i
	for ((i = 0; i < 30; i++)); do
		[[ $(io_ctr_state "$CTR") != running ]] || return 0
		io_sleep 1
	done
	return 1
}
switch_over() {
	local id
	# fails on a first install, where there is no unit yet
	io_systemctl stop "$UNIT.service"
	if [[ -n $(io_ctr_state "$CTR") ]]; then
		io_ctr_stop "$CTR" && io_ctr_restart_set "$CTR" no && io_ctr_rename "$CTR" "$CTR_PREV" || return 1
	fi
	io_ctr_rename "$CTR_NEXT" "$CTR" || return 1
	id=$(io_ctr_id "$CTR")
	[[ -n $id ]] && put_file "$STATE_DIR/container.id" 600 "$id" && put_file "$STATE_DIR/mode" 600 own &&
		put_file "$STATE_DIR/health" 600 '0 no' && put_file "$CHANGE_MARK" 600 "$(current_id)" &&
		io_systemctl enable "$UNIT.service" && io_systemctl reset-failed "$UNIT.service" &&
		io_systemctl start "$UNIT.service"
}
# the new container stays up for settle_secs, with no restart of any kind
settle() {
	local started
	wait_running || return 1
	started=$(io_ctr_started "$CTR")
	io_sleep "$settle_secs"
	[[ $(io_ctr_state "$CTR") == running && $(io_ctr_started "$CTR") == "$started" && $(io_ctr_oom "$CTR") != true &&
		$(io_read "$STATE_DIR/health") == '0 no' && $(io_systemctl show -p NRestarts --value "$UNIT.service") == 0 ]]
}
change() {
	io_lock || return 13
	[[ $(current_state) == changing ]] || { say_state; return; }
	if switch_over; then
		if ! settle; then
			warn settle-failed
			say_exit settle
		elif write_state awaiting-confirm; then
			say_state
			return
		fi
	fi
	restore
}

# --- rollback --------------------------------------------------------------------------------------------------
# restore_containers: the previous container back under its name, everything newer removed
restore_containers() {
	local rc=0 next cur prev
	# a lookup that fails is not an absent container: give up and keep everything
	next=$(io_ctr_state "$CTR_NEXT") && cur=$(io_ctr_state "$CTR") && prev=$(io_ctr_state "$CTR_PREV") || return 1
	[[ -z $next ]] || io_ctr_rm "$CTR_NEXT" || rc=1
	if [[ $had == none ]]; then
		[[ -z $cur ]] || io_ctr_rm "$CTR" || rc=1
	elif [[ -n $prev ]]; then
		# without a renamed container, the one under CTR is still the previous one
		{ [[ -z $cur ]] || io_ctr_rm "$CTR"; } && io_ctr_rename "$CTR_PREV" "$CTR" || rc=1
	fi
	return "$rc"
}
# restore_setup: files, network and units of what ran before
restore_setup() {
	local rc=0
	case $had in
	none)
		if io_exists "$UNIT_DIR/$UNIT.service"; then
			io_systemctl disable --now "$UNIT.service" || rc=1
		fi
		io_rm "$UNIT_DIR/$UNIT.service" "${STATE_DIR:?}/run.sh" "${STATE_DIR:?}/mode" "${STATE_DIR:?}/container.id" \
			"${STATE_DIR:?}/health" || rc=1
		io_systemctl daemon-reload || rc=1
		earn_remove || rc=1
		;;
	own | restored)
		restore_files && io_systemctl daemon-reload || rc=1
		io_ctr_restart_set "$CTR" no && put_file "$STATE_DIR/container.id" 600 "$old_id" || rc=1
		if [[ $had == restored ]]; then
			earn_net_drop "$EARN_NET"
			(($? != 1)) || rc=1
			! io_exists "$OLD_SCRIPT" || io_old_lock || rc=1
		fi
		if ((enabled)); then
			io_systemctl enable "$UNIT.service" || rc=1
		else
			io_systemctl disable "$UNIT.service" || rc=1
		fi
		;;
	old)
		# restart stays off: only the supervisor, behind the lock, starts the old container
		io_ctr_restart_set "$CTR" no || rc=1
		earn_net_drop "$EARN_NET"
		(($? != 1)) || rc=1
		put_file "$STATE_DIR/container.id" 600 "$old_id" && put_file "$STATE_DIR/mode" 600 "restored $old_dns" || rc=1
		! io_exists "$OLD_SCRIPT" || io_old_lock || rc=1
		io_systemctl enable "$UNIT.service" || rc=1
		;;
	*) rc=1 ;;
	esac
	return "$rc"
}
start_supervisor() { # [boot]
	io_systemctl reset-failed "$UNIT.service"
	# the supervisor is ordered after the boot unit, so a blocking start from there would deadlock
	if [[ ${1-} == boot ]]; then
		io_systemctl start --no-block "$UNIT.service"
		return
	fi
	# a supervisor that refuses or fails is gone within a few seconds
	io_systemctl start "$UNIT.service" && wait_running && io_sleep 5 && io_systemctl is-active --quiet "$UNIT.service"
}
# restore [boot]: it never needs the new image, and running it twice is safe
restore() {
	local result=rolled-back n v had= old_id= old_dns= enabled=0
	# a dropped SSH session must not stop a restore halfway
	trap '' PIPE
	load_record prev
	if io_exists "$UNIT_DIR/$UNIT.service"; then
		io_systemctl stop "$UNIT.service" || result=rollback-failed
	fi
	restore_containers && restore_setup || result=rollback-failed
	if [[ $result == rolled-back && $had != none ]]; then
		put_file "$STATE_DIR/health" 600 '0 no' && earn_load || result=rollback-failed
	fi
	# until the result is on disk, keep everything; a fired timer does not fire again on its own
	if ! write_state "$result"; then
		io_systemctl restart "$UNIT-rollback.timer"
		say_state
		return 12
	fi
	if [[ $result == rolled-back && $had != none ]] && ! start_supervisor "${1-}"; then
		say_exit start
		# a later start has worked where this one failed; the boot unit must not wait
		if [[ ${1-} == boot ]] || ! { io_sleep 90 && start_supervisor; }; then
			[[ ${1-} == boot ]] || say_exit start
			result=rollback-failed
			write_state "$result"
		fi
	fi
	if [[ $result == rolled-back ]]; then
		disarm
	else
		io_systemctl stop "$UNIT.service"
		for n in "$CTR" "$CTR_PREV" "$CTR_NEXT"; do
			# skipped only when known to be absent: an unanswered lookup still gets the stop
			v=$(io_ctr_state "$n") && [[ -z $v ]] && continue
			io_ctr_stop "$n"
			io_ctr_restart_set "$n" no
		done
		# the boot unit stays, to try the rollback again
		io_systemctl stop "$UNIT-rollback.timer"
	fi
	say_state
}
rollback() { # [boot]
	if ! pending && [[ $(current_state) != rollback-failed ]]; then
		# an apply may be arming a new change right now; look again under its lock
		io_lock || return 13
		# a change armed while this waited has its own timer
		! pending || return 0
		if [[ $(current_state) != rollback-failed ]]; then
			disarm
			[[ $(current_state) == confirmed ]] || say_state
			return
		fi
	fi
	# a stuck change unit holds the lock
	io_systemctl stop "$UNIT-change.service"
	io_lock || return 13
	pending || [[ $(current_state) == rollback-failed ]] || { say_state; return; }
	restore "${1-}"
}

# --- confirm ---------------------------------------------------------------------------------------------------
# retire: after a confirmed change, drop what it replaced
retire() {
	local last=() now keep i v left=0
	now=$(io_ctr_image "$CTR")
	mapfile -t last <<<"$(io_read "$STATE_DIR/confirmed")"
	if [[ ${last[0]-} == "$now" ]]; then
		keep=$now$'\n'${last[1]-}
	else
		keep=$now$'\n'${last[0]-}
	fi
	put_file "$STATE_DIR/confirmed" 600 "$keep" || left=1
	v=$(io_ctr_state "$CTR_PREV") && [[ -z $v ]] || io_ctr_rm "$CTR_PREV" || left=1
	for i in $(io_images); do
		[[ $'\n'$keep$'\n' == *"@${i##*@}"$'\n'* ]] || io_rmi "$i" || left=1
	done
	if [[ $had == @(old|restored) ]]; then
		earn_net_drop "$OLD_NET" || left=1
		if io_exists "$UNIT_DIR/$OLD_UNIT"; then
			io_systemctl disable --now "$OLD_UNIT" || left=1
		fi
		io_rm "$UNIT_DIR/$OLD_UNIT" "$OLD_SCRIPT" && io_systemctl daemon-reload || left=1
		if io_iptables -w 10 -n -L "$OLD_CHAIN"; then
			io_iptables -w 10 -D DOCKER-USER -s "$OLD_SUBNET" -j "$OLD_CHAIN"
			io_iptables -w 10 -F "$OLD_CHAIN" && io_iptables -w 10 -X "$OLD_CHAIN" || left=1
		fi
	fi
	((left == 0)) || warn cleanup-incomplete
}
confirm() { # CHANGE_ID
	local had= old_id= old_dns= enabled=0
	io_lock || { say_state; return 13; }
	[[ -n $1 && $1 == "$(current_id)" ]] || { say_state; return 13; }
	case $(current_state) in
	awaiting-confirm) ;;
	changing) say_state; return 13 ;;
	*) say_state; return ;;
	esac
	load_record prev
	write_state confirmed || return 13
	disarm
	retire
	say_state
}

# --- the supervisor --------------------------------------------------------------------------------------------
# verify: the container is the one the change put there, shaped and placed as its mode says
verify() {
	local kind a b net dns
	read -r kind a b <<<"$(io_read "$STATE_DIR/mode")"
	case $kind in
	own) net=$EARN_NET dns=$EARN_DNS ;;
	restored) net=$OLD_NET dns="$a $b" ;;
	*) return 1 ;;
	esac
	[[ $(io_ctr_id "$CTR") == "$(io_read "$STATE_DIR/container.id")" && $(io_ctr_netmode "$CTR") == "$net" &&
		$(io_ctr_networks "$CTR") == "$net" && $(io_ctr_dns "$CTR") == "$dns" && -z $(io_ctr_ports "$CTR") &&
		-z $(io_ctr_caps "$CTR") && $(io_ctr_privileged "$CTR") == false ]] && earn_net_ok "$net" || return 1
	if [[ $kind == own ]]; then
		io_earn_lock members
	else
		[[ $(io_net_members "$OLD_NET") == "$CTR" ]]
	fi
}
# the table in the kernel is the one the last load saved, and bridged traffic still passes through it
table_ok() {
	local now
	io_br_netfilter live && now=$(io_nft_list) && [[ $now == "$(io_read "$EARN_LIST")" ]]
}
mismatch() {
	warn config-mismatch
	io_ctr_stop "$CTR"
}
# supervise: starts the container and watches it; returns when it must not or does not run
supervise() {
	local up now restarts oom n=0
	case $(current_state) in
	rollback-failed) return 1 ;;
	changing) [[ $(io_read "$CHANGE_MARK") == "$(current_id)" ]] || return 1 ;;
	esac
	verify || { mismatch; return 1; }
	table_ok || { io_ctr_stop "$CTR" 1; return 1; }
	# an uplink may have changed since the unit loaded the lock, so load it again after reading them
	up=$(io_uplinks)
	io_earn_lock load || { io_ctr_stop "$CTR" 1; return 1; }
	[[ $(io_ctr_state "$CTR") == running ]] || io_ctr_start "$CTR" || return 1
	while ! io_ctr_wait "$CTR" 5; do
		now=$(io_uplinks)
		if [[ $now != "$up" ]]; then
			io_earn_lock load || { io_ctr_stop "$CTR" 1; return 1; }
			up=$now
		fi
		# without its lock the container may reach anything, so it gets no time to wind down
		table_ok || { io_ctr_stop "$CTR" 1; return 1; }
		# docker inspect costs CPU on the Pi, so the shape is checked once a minute
		((++n % 12)) || verify || { mismatch; return 1; }
	done
	read -r restarts _ <<<"$(io_read "$STATE_DIR/health")"
	[[ $restarts =~ ^[0-9]{1,5}$ ]] || restarts=0
	oom=no
	[[ $(io_ctr_oom "$CTR") != true ]] || oom=yes
	put_file "$STATE_DIR/health" 600 "$((10#$restarts + 1)) $oom"
	# non-zero, so that systemd starts it again after RestartSec
	return 1
}

# --- modes -----------------------------------------------------------------------------------------------------
check() {
	local v=
	read_inputs && preflight || return
	say 'preflight pass'
	say "change $(classify)"
	say 'note credentials-not-compared'
	[[ -z $(io_ctr_state "$CTR") ]] || v=$(io_image_version "$(io_ctr_image "$CTR")")
	[[ $v =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || v=unknown
	say "version deployed $v"
	say "version target $version"
	say_usage
	say_health
}
apply() {
	local kind
	read_inputs || return
	io_lock || { say_state; return 13; }
	! pending || { say_state; return 13; }
	if [[ $(io_read "$TS_STATE") == @(changing|awaiting-confirm) ]]; then
		say 'warn tailscale-pending'
		return 13
	fi
	[[ $(io_read "$PEER_STATE") != @(changing|awaiting-confirm) ]] || { say_state; return 13; }
	preflight || return
	kind=$(classify)
	if [[ $kind != none ]]; then
		io_pull "$image" || { refuse image; return; }
		[[ $(io_image_version "$image") == "$version" ]] || { refuse version; return; }
	fi
	say 'preflight pass'
	say "change $kind"
	say "version target $version"
	[[ $kind == none ]] || start_change "$kind"
}
status() {
	local w
	while IFS= read -r w; do
		[[ $w != @(settle-failed|lock-repaired|cleanup-incomplete|tailscale-pending|config-mismatch) ]] || say "warn $w"
	done <<<"$(record warn)"
	for w in settle start; do
		w=$(record "$w-exit")
		[[ -z $w ]] || say "$w"
	done
	say_health
	say_state
}
main() {
	mode=${1-}
	set -uo pipefail
	LC_ALL=C
	[[ $APP == @(honeygain|packetstream) ]] || return 10
	# nothing but say() may print: command output can hold names, addresses and the account
	exec 3>&1 >/dev/null 2>&1
	app_env
	image=${OPI_IN_IMAGE-} version=
	export -n email password device image "${!OPI_IN_@}"
	case $mode in
	check) check ;;
	apply) apply ;;
	status) status ;;
	confirm) confirm "${2-}" ;;
	change) change ;;
	rollback) rollback "${2-}" ;;
	supervise) supervise ;;
	*) return 10 ;;
	esac
}
# a script sent after this one sets OPI_IN_APP and calls main itself
if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]} == "$0" ]] && [[ ${OPI_IN_APP:-honeygain} == honeygain ]]; then
	main "$@" </dev/null
fi
