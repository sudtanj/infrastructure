#!/usr/bin/bash
# The network shared by the bandwidth-sharing apps on the Orange Pi, and its nftables lock
# (specs/023-opi-honeygain, "Shared network" and "Network lock"). It only defines things: the CI job sends it on
# stdin of bash -s ahead of an app's script. An app adds its name to EARN_APPS and the old network it replaces.
# $EARN_DIR/lock.sh is generated from this file: lock.sh load|members.

EARN_DIR=/var/lib/opi-earn
EARN_LIST=/run/opi-earn.list
# held while the table is loaded and its copy saved
EARN_LOAD_LOCK=/run/opi-earn.load.lock
UNIT_DIR=/etc/systemd/system
EARN_NET=earn-net
EARN_BRIDGE=br-earn
EARN_SUBNET=10.213.54.0/27
# the networks of infrastructure-tools, which a takeover rollback returns to; an app script takes its own as OLD_*
HG_OLD_NET=honeygain-net
HG_OLD_BRIDGE=br-honeygain
HG_OLD_SUBNET=10.213.53.0/29
PS_OLD_NET=packetstream-net
PS_OLD_BRIDGE=br-pstream
PS_OLD_SUBNET=10.213.53.40/29
EARN_DNS='94.140.14.15 94.140.15.16'
EARN_APPS=(honeygain packetstream)
EARN_PRIVATE='0.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16,
192.0.0.0/24, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4'
EARN_DOH='1.1.1.1, 1.0.0.1, 1.1.1.2, 1.0.0.2, 1.1.1.3, 1.0.0.3, 8.8.8.8, 8.8.4.4, 9.9.9.9, 149.112.112.112,
9.9.9.10, 149.112.112.10, 9.9.9.11, 149.112.112.11, 208.67.222.222, 208.67.220.220, 208.67.222.123,
208.67.220.123, 94.140.14.14, 94.140.15.15, 94.140.14.140, 94.140.14.141, 185.228.168.9, 185.228.169.9,
185.228.168.168, 185.228.169.168, 45.90.28.0/24, 45.90.30.0/24, 194.242.2.0/24, 76.76.2.0/24, 76.76.10.0/24,
185.222.222.222, 45.11.45.11, 223.5.5.5, 223.6.6.6, 1.12.12.12, 120.53.53.53, 77.88.8.8, 77.88.8.1'
# every variable above, for the run.sh of an app's units
EARN_VARS=(EARN_DIR EARN_LIST EARN_LOAD_LOCK UNIT_DIR EARN_NET EARN_BRIDGE EARN_SUBNET HG_OLD_NET HG_OLD_BRIDGE HG_OLD_SUBNET
	PS_OLD_NET PS_OLD_BRIDGE PS_OLD_SUBNET EARN_DNS EARN_APPS EARN_PRIVATE EARN_DOH)

# --- device commands ----------------------------------------------------------------------------------------
io_br_netfilter() {
	local f v modprobe
	if [[ $1 == live ]]; then
		for f in iptables ip6tables; do
			v=
			{ read -r v <"/proc/sys/net/bridge/bridge-nf-call-$f"; } 2>/dev/null
			[[ $v == 1 ]] || return 1
		done
		return 0
	fi
	modprobe=$(command -v modprobe || echo /usr/sbin/modprobe)
	if [[ $1 == check ]]; then
		{ read -r v </proc/sys/net/bridge/bridge-nf-call-iptables; } 2>/dev/null
		[[ ${v-} == 1 ]] || timeout 20 "$modprobe" -n br_netfilter >/dev/null 2>&1
		return
	fi
	[[ -e /proc/sys/net/bridge/bridge-nf-call-iptables ]] || timeout 20 "$modprobe" br_netfilter >/dev/null 2>&1 ||
		return 1
	for f in iptables ip6tables; do
		v=
		{ echo 1 >"/proc/sys/net/bridge/bridge-nf-call-$f" && read -r v <"/proc/sys/net/bridge/bridge-nf-call-$f"; } \
			2>/dev/null
		[[ $v == 1 ]] || return 1
	done
}
io_nft_check() { timeout 20 "$(command -v nft || echo /usr/sbin/nft)" -c -f - >/dev/null 2>&1; }
io_nft_load() { timeout 30 "$(command -v nft || echo /usr/sbin/nft)" -f - >/dev/null 2>&1; }
# 1 when the table is absent, 2 when nft itself fails
io_nft_list() {
	local v nft
	nft=$(command -v nft || echo /usr/sbin/nft)
	if v=$(timeout 20 "$nft" list table inet opi_earn 2>/dev/null); then
		printf '%s\n' "$v"
		return 0
	fi
	timeout 20 "$nft" list tables >/dev/null 2>&1 || return 2
	return 1
}
io_nft_delete() { timeout 20 "$(command -v nft || echo /usr/sbin/nft)" delete table inet opi_earn >/dev/null 2>&1; }
# on fd 8, as 9 holds the change lock
io_earn_flock() { exec 8>"$EARN_LOAD_LOCK" && timeout 70 flock -w 60 8; }
# interfaces that hold an IPv4 default route in the main table
io_uplinks() {
	local iface dest mask _
	while read -r iface dest _ _ _ _ _ mask _; do
		[[ $dest == 00000000 && $mask == 00000000 ]] && printf '%s\n' "$iface"
	done </proc/net/route
	return 0
}
io_net_inspect() {
	local f
	f='{{range .IPAM.Config}}subnet {{println .Subnet}}{{end}}bridge {{println (index .Options "com.docker.network.bridge.name")}}'
	f+='ipv6 {{println .EnableIPv6}}icc {{index .Options "com.docker.network.bridge.enable_icc"}}'
	timeout 30 docker network inspect -f "$f" "$1" 2>/dev/null
}
# every attached container, stopped ones too
io_net_members() { timeout 30 docker ps -a --filter "network=$1" --format '{{.Names}}' 2>/dev/null; }
io_net_create() { timeout 60 docker network create "$@" >/dev/null 2>&1; }
io_net_rm() { timeout 60 docker network rm "$1" >/dev/null 2>&1; }
# nothing when absent, 2 when Docker does not answer: only the first may lead to removing the lock
io_ctr_state() { timeout 30 docker ps -a --filter "name=^/$1\$" --format '{{.State}}' 2>/dev/null || return 2; }
io_net_list() { timeout 30 docker network ls --filter "name=^$1\$" --format '{{.Name}}' 2>/dev/null || return 2; }
io_ctr_networks() {
	timeout 30 docker inspect -f '{{range $n, $_ := .NetworkSettings.Networks}}{{println $n}}{{end}}' "$1" 2>/dev/null
}
# not join: newer Docker types these addresses, and join takes strings only
io_ctr_dns() { timeout 30 docker inspect -f '{{range $i, $d := .HostConfig.Dns}}{{if $i}} {{end}}{{$d}}{{end}}' "$1" 2>/dev/null; }
io_ctr_ports() {
	local f='{{range $p, $_ := .HostConfig.PortBindings}}{{$p}} {{end}}{{if .HostConfig.PublishAllPorts}}all{{end}}'
	timeout 30 docker inspect -f "$f" "$1" 2>/dev/null
}
io_ctr_caps() { timeout 30 docker inspect -f '{{range .HostConfig.CapAdd}}{{.}} {{end}}' "$1" 2>/dev/null; }
io_ctr_privileged() { timeout 30 docker inspect -f '{{.HostConfig.Privileged}}' "$1" 2>/dev/null; }
io_systemctl() { timeout 90 systemctl "$@" 2>/dev/null; }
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

# put_file PATH MODE TEXT: a reader sees the old file or the new one, never a part
put_file() { io_write "$1.tmp" "$2" <<<"$3" && io_mv "$1.tmp" "$1"; }

# --- the lock -------------------------------------------------------------------------------------------------
# The ruleset without the uplinks. Declaring, deleting and defining the table replaces it in one transaction.
earn_ruleset() {
	printf '%s\n' "table inet opi_earn
delete table inet opi_earn
table inet opi_earn {
	set bridges {
		type ifname
		elements = { \"$EARN_BRIDGE\", \"$HG_OLD_BRIDGE\", \"$PS_OLD_BRIDGE\" }
	}
	set uplinks {
		type ifname
	}
	set doh4 {
		type ipv4_addr
		flags interval
		elements = { $EARN_DOH }
	}
	chain destinations {
		fib daddr type { local, broadcast, multicast } drop
		ip daddr { $EARN_PRIVATE } drop
		meta nfproto ipv6 drop
		ip daddr { ${EARN_DNS// /, } } meta l4proto { tcp, udp } th dport { 53, 853 } return
		ip daddr @doh4 drop
		meta l4proto { tcp, udp } th dport { 53, 853 } drop
		tcp dport 25 drop
	}
	chain prerouting {
		type filter hook prerouting priority raw; policy accept;
		iifname != @bridges return
		ip option lsrr exists drop
		ip option ssrr exists drop
		jump destinations
	}
	chain input {
		type filter hook input priority filter; policy accept;
		iifname @bridges drop
	}
	chain forward {
		type filter hook forward priority filter; policy accept;
		iifname != @bridges return
		iifname \"$EARN_BRIDGE\" oifname \"$EARN_BRIDGE\" drop
		iifname \"$HG_OLD_BRIDGE\" oifname \"$HG_OLD_BRIDGE\" drop
		iifname \"$PS_OLD_BRIDGE\" oifname \"$PS_OLD_BRIDGE\" drop
		oifname \"tailscale0\" drop
		oifname != @uplinks drop
		jump destinations
	}
}"
}
earn_load() {
	local rules i list rc=0
	# without br_netfilter the forward chain never sees traffic between two containers
	io_br_netfilter load || return 1
	rules=$(io_read "$EARN_DIR/lock.nft") || return 1
	for i in $(io_uplinks); do
		[[ ! $i =~ ^[A-Za-z0-9._-]{1,15}$ ]] || rules+=$'\n'"add element inet opi_earn uplinks { \"$i\" }"
	done
	# two supervisors may reload at once: the table and its saved copy must come from one load
	io_earn_flock && io_nft_load <<<"$rules" && list=$(io_nft_list) && put_file "$EARN_LIST" 600 "$list" || rc=1
	exec 8>&-
	return "$rc"
}
# earn_member_ok NAME: the container is shaped as every app on the network must be
earn_member_ok() {
	[[ $(io_ctr_networks "$1") == "$EARN_NET" && $(io_ctr_dns "$1") == "$EARN_DNS" && -z $(io_ctr_ports "$1") &&
		-z $(io_ctr_caps "$1") && $(io_ctr_privileged "$1") == false ]]
}
earn_members() {
	local names n base
	names=$(io_net_members "$EARN_NET") || return 1
	for n in $names; do
		base=${n%-next}
		base=${base%-previous}
		[[ " ${EARN_APPS[*]} " == *" $base "* ]] && earn_member_ok "$n" || return 1
	done
}
earn_lock() {
	set -uo pipefail
	case ${1-} in
	load) earn_load ;;
	members) earn_members ;;
	*) return 1 ;;
	esac
}

# --- install, check and remove ----------------------------------------------------------------------------------
earn_lock_script() {
	printf '#!/bin/bash\n'
	declare -p EARN_DIR EARN_LIST EARN_LOAD_LOCK EARN_NET EARN_DNS EARN_APPS
	declare -f io_br_netfilter io_earn_flock io_nft_load io_nft_list io_uplinks io_net_members io_ctr_networks io_ctr_dns \
		io_ctr_ports io_ctr_caps io_ctr_privileged io_read io_write io_mv put_file earn_load earn_member_ok \
		earn_members earn_lock
	printf '[[ ${BASH_SOURCE[0]} != "$0" ]] || earn_lock "$@"\n'
}
earn_unit_text() {
	printf '%s\n' "[Unit]
Description=Network lock of the bandwidth-sharing apps
Wants=network-online.target
After=network-online.target nftables.service
Before=docker.service
PartOf=nftables.service
ReloadPropagatedFrom=nftables.service

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=120
ExecStart=/bin/bash $EARN_DIR/lock.sh load
ExecReload=/bin/bash $EARN_DIR/lock.sh load

[Install]
WantedBy=multi-user.target"
}
earn_install() {
	io_mkdir "$EARN_DIR" 700 && put_file "$EARN_DIR/lock.nft" 600 "$(earn_ruleset)" &&
		put_file "$EARN_DIR/lock.sh" 700 "$(earn_lock_script)" &&
		put_file "$UNIT_DIR/opi-earn-lock.service" 644 "$(earn_unit_text)"
}
earn_installed() {
	[[ $(io_read "$EARN_DIR/lock.nft") == "$(earn_ruleset)" && $(io_read "$EARN_DIR/lock.sh") == "$(earn_lock_script)" &&
		$(io_read "$UNIT_DIR/opi-earn-lock.service") == "$(earn_unit_text)" ]] &&
		io_systemctl is-enabled --quiet opi-earn-lock.service
}
# earn_net_ok NAME: an existing earn-net or the app's old network is as it was created
earn_net_ok() {
	local want
	if [[ $1 == "$EARN_NET" ]]; then
		want="subnet $EARN_SUBNET"$'\n'"bridge $EARN_BRIDGE"$'\n'"ipv6 false"$'\n'"icc false"
		[[ $(io_net_inspect "$1") == "$want" ]]
	else
		want="subnet $OLD_SUBNET"$'\n'"bridge $OLD_BRIDGE"$'\n'"ipv6 false"$'\n'
		[[ $(io_net_inspect "$1") == "$want"* ]]
	fi
}
earn_net_create() {
	io_net_inspect "$EARN_NET" >/dev/null ||
		io_net_create --driver bridge --subnet "$EARN_SUBNET" -o "com.docker.network.bridge.name=$EARN_BRIDGE" \
			-o com.docker.network.bridge.enable_icc=false "$EARN_NET"
}
# Removes the network when nothing is attached to it.
earn_net_drop() {
	local v
	v=$(io_net_list "$1") || return 1
	[[ -n $v ]] || return 0
	v=$(io_net_members "$1") || return 1
	[[ -z $v ]] || return 2
	io_net_rm "$1"
}
# Removes the network and the lock, unless a container of any app exists or one is still attached.
earn_remove() {
	local app n v rc=0
	earn_net_drop "$EARN_NET"
	case $? in
	0) ;;
	2) return 0 ;;
	*) return 1 ;;
	esac
	for app in "${EARN_APPS[@]}"; do
		for n in "$app" "$app-next" "$app-previous"; do
			v=$(io_ctr_state "$n") || return 1
			[[ -z $v ]] || return 0
		done
	done
	if io_exists "$UNIT_DIR/opi-earn-lock.service"; then
		io_systemctl disable --now opi-earn-lock.service || rc=1
	fi
	! io_nft_list >/dev/null || io_nft_delete || rc=1
	io_rm "$EARN_DIR" "$EARN_LIST" "$UNIT_DIR/opi-earn-lock.service" && io_systemctl daemon-reload || rc=1
	return "$rc"
}
# earn_preflight: the kernel features the lock needs; prints the code of the first one missing
earn_preflight() {
	# nft wants a line break after every inner block
	local head=$'table inet opi_probe {\nchain c {\ntype filter hook prerouting priority raw;\n' tail=$'\n}\n}'
	io_nft_check <<<"$head$tail" || { echo firewall-base; return 1; }
	io_nft_check <<<"${head}fib daddr type local drop$tail" || { echo firewall-fib; return 1; }
	io_nft_check <<<$'table inet opi_probe {\nset s {\ntype ipv4_addr\nflags interval\nelements = { 192.0.2.0/24 }\n}\n}' ||
		{ echo firewall-sets; return 1; }
	io_nft_check <<<"${head}ip option lsrr exists drop$tail" || { echo firewall-ipopt; return 1; }
	io_br_netfilter check || { echo firewall-bridge; return 1; }
}
