#!/usr/bin/bash
# Deploys PacketStream on the Orange Pi (specs/024-opi-packetstream, steps P4 and P5). The change machinery is
# honeygain.sh's: the CI job sends earn-net.sh, honeygain.sh and then this file, which sets the variables and
# redefines the hooks, and names itself with OPI_IN_APP=packetstream.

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
OLD_NET=$PS_OLD_NET
OLD_BRIDGE=$PS_OLD_BRIDGE
OLD_SUBNET=$PS_OLD_SUBNET
PEER_STATE=/var/lib/honeygain-deploy/change/state
image_re='^docker\.io/sudtanj/packetstream:[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}@sha256:[0-9a-f]{64}$'
LIMITS=1
settle_secs=60

io_mem_available() {
	local k v _
	while read -r k v _; do
		[[ $k == MemAvailable: ]] && { printf '%s\n' "$v"; return 0; }
	done </proc/meminfo
	return 1
}
io_cgroup_peak() {
	local d v
	d=$(cgroup_dir "$1") && read -r v <"$d/memory.peak" && printf '%s\n' "$v"
}
io_ctr_names() { timeout 30 docker ps -a --format '{{.Names}}' 2>/dev/null; }
io_ctr_env() { timeout 30 docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null; }
io_ctr_hostname() { timeout 30 docker inspect -f '{{.Config.Hostname}}' "$1" 2>/dev/null; }
io_ctr_entrypoint() { timeout 30 docker inspect -f '{{range .Config.Entrypoint}}{{.}} {{end}}' "$1" 2>/dev/null; }

app_env() {
	# never exported: only docker create gets it
	export -n cid
	cid=${OPI_IN_PACKETSTREAM_CID-} device=${OPI_IN_PACKETSTREAM_DEVICE-}
}
# check gets no account values
read_inputs() {
	if [[ $mode == apply ]]; then
		[[ $cid =~ ^[1-9A-Za-z][0-9A-Za-z]{0,10}$ ]] || { refuse 'input PACKETSTREAM_CID'; return; }
		[[ -z $device ]] || device_ok "$device" || { refuse 'input PACKETSTREAM_DEVICE'; return; }
	fi
	[[ $image =~ $image_re ]] || { refuse 'input IMAGE'; return; }
	version=${image%@*}
	version=${version##*:}
	if [[ $mode == apply && -z $device ]]; then
		device=$(io_hostname)
		device=${device:0:56}
		device_ok "$device" || { refuse 'input PACKETSTREAM_DEVICE'; return; }
	fi
}
# is_old: the container of infrastructure-tools
is_old() { [[ $(io_ctr_netmode "$CTR") == "$OLD_NET" ]]; }
args_match() {
	[[ $'\n'$(io_ctr_env "$CTR")$'\n' == *$'\n'"CID=$cid"$'\n'* && $(io_ctr_hostname "$CTR") =~ ^"$device"-[0-9a-f]{6}$ ]]
}
app_preflight() {
	local own v names n ref entry watchtower=
	own=$(io_ctr_state "$CTR") || { refuse docker; return; }
	if [[ -z $own ]]; then
		v=$(io_mem_available)
		[[ $v =~ ^[0-9]{1,12}$ ]] && ((10#$v >= 196608)) || { refuse memory; return; }
	fi
	names=$(io_ctr_names) || { refuse docker; return; }
	for n in $names; do
		ref=$(io_ctr_image "$n") && entry=$(io_ctr_entrypoint "$n") || { refuse docker; return; }
		ref=${ref#docker.io/}
		ref=${ref%@*}
		[[ ${ref%:*} != packetstream/psclient ]] || { refuse legacy-psclient; return; }
		# PacketStream's own installer
		[[ $entry != *psbootstrap* || -n $(io_ctr_label "$n" "opi-$APP.spec") ]] || { refuse installer; return; }
		[[ $n != watchtower && ${ref%:*} != */watchtower ]] || watchtower=1
	done
	[[ -z $own || -n $(io_ctr_label "$CTR" "opi-$APP.spec") ]] || is_old || { refuse legacy-conflict; return; }
	# a Honeygain deployed by older scripts would see its lock change under it
	if [[ $(io_read "$EARN_DIR/lock.nft") != "$(earn_ruleset)" ]] && io_systemctl is-active --quiet opi-honeygain.service; then
		refuse lock-outdated
		return
	fi
	[[ -z $watchtower ]] || warn watchtower-present
}
# pid is say_usage's
app_usage() {
	local v
	v=$(io_cgroup_peak "$pid")
	if [[ $v =~ ^[0-9]{1,11}$ ]]; then
		v=$((v / 1048576))
	else
		v=unknown
	fi
	say "usage peak-mib $v"
}

# create_container NAME DEVICE: none of these flags is configurable; raise LIMITS when one changes
create_container() {
	CID=$cid io_docker_create --name "$1" \
		--label "opi-$APP.spec=$(spec_of)" \
		--label com.centurylinklabs.watchtower.enable=false \
		--restart no \
		--hostname "$2" \
		--network "$EARN_NET" \
		--dns "${EARN_DNS% *}" --dns "${EARN_DNS#* }" \
		--sysctl net.ipv6.conf.all.disable_ipv6=1 \
		--read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=8m \
		--tmpfs /var/lib/packetstream:rw,noexec,nosuid,nodev,size=16m,uid=65532,gid=65532,mode=0700 \
		--cpus 0.25 --cpu-shares 256 \
		--memory 128m --memory-swap 128m --oom-score-adj 500 \
		--pids-limit 64 \
		--cap-drop ALL --security-opt no-new-privileges \
		--log-driver json-file --log-opt max-size=1m --log-opt max-file=1 \
		-e CID "$image"
}

# honeygain.sh's last lines, for this app
if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]} == "$0" ]] && [[ ${OPI_IN_APP-} == packetstream ]]; then
	main "$@" </dev/null
fi
