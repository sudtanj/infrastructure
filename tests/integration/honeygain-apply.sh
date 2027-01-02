#!/usr/bin/bash
# Runs the real scripts/opi/earn-net.sh and honeygain.sh, joined as the workflow sends them, with systemd, Docker
# and nftables against a stand-in image and network
# namespaces (specs/023-opi-honeygain, AC-019, AC-022 to 027, AC-036, AC-039, AC-042). Disposable runners only:
#   sudo --preserve-env=GITHUB_ACTIONS bash tests/integration/honeygain-apply.sh
# It rewrites the runner's firewall, and its last case flushes it. No real account, device or resolver takes part:
# every address the probes reach lives in a namespace on the runner.
# Overrides, and nothing else: io_arch, io_manifest, image_re, confirm_secs and io_uplinks.
set -euo pipefail
cd "${0%/*}/../.."
repo_root=$PWD
[[ ${GITHUB_ACTIONS-} == true ]] || { echo "honeygain-apply: runs on a GitHub-hosted runner only" >&2; exit 1; }
((EUID == 0)) || { echo "honeygain-apply: needs root" >&2; exit 1; }

parts=("$repo_root/scripts/opi/earn-net.sh" "$repo_root/scripts/opi/honeygain.sh")
for f in "${parts[@]}"; do
	[[ -f $f ]] || { echo "honeygain-apply: ${f#"$repo_root"/} does not exist yet (023 S3)" >&2; exit 1; }
done
sd=/var/lib/honeygain-deploy
earn=/var/lib/opi-earn
work=/run/honeygain-apply
reg_image=docker.io/library/registry:2.8.3@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373
busybox=docker.io/library/busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
repo=localhost:5000/honeygain
ver=0.9.0
email=ci-account
email+=@example.invalid
password=ci-sentinel-password

# private addresses are built from fragments, as tests/public.sh does
# the network apply creates or joins; renaming it is a change to this line
net_name=earn-net net_bridge=br-earn net_cidr="10"".213.54.0/27" gw="10"".213.54.1"
# what infrastructure-tools left behind
old_name=honeygain-net old_bridge=br-honeygain old_subnet="10"".213.53.0/29"
dns1=94.140.14.15 dns2=94.140.15.16 dns_old=94.140.14.16
doh=1.1.1.1
public=198.51.100.10
resolver=198.51.100.53
dnat_private=198.51.100.66
dnat_host=198.51.100.67
private=("10"".231.99.10" "172"".31.99.10" "192"".168.99.10" 100.64.99.10 169.254.99.10)
wan_host=192.0.2.1
answer=192.0.2.99
other_if=203.0.113.10
ts_if=203.0.113.70
mkdir -p "$work"
cat "${parts[@]}" >"$work/script.sh"
script=$work/script.sh

fail() {
	echo "honeygain-apply: $*" >&2
	{
		journalctl --no-pager -n 80 -u 'opi-honeygain*' -u 'opi-earn*'
		docker ps -a
		nft list ruleset
	} >&2 2>&1 || true
	exit 1
}
retry() { # SECONDS CMD...
	local i
	for ((i = 0; i < $1; i++)); do
		"${@:2}" && return 0
		sleep 1
	done
	return 1
}

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
apt-get install -y -qq nftables socat dnsmasq-base bind9-dnsutils >/dev/null

# --- the stand-in image: takes the client's flags, then sleeps or exits --------------------------------------
docker run -d --name registry -p 127.0.0.1:5000:5000 "$reg_image" >/dev/null
standin() { # TAG COMMAND -> the digest reference
	docker build -q -t "$repo:$1" - >/dev/null <<EOF || fail "building the $1 stand-in failed"
FROM $busybox
LABEL org.opencontainers.image.version=$ver
USER 65532:65532
ENTRYPOINT ["/bin/sh", "-c", "$2", "honeygain"]
CMD []
EOF
	retry 30 docker push -q "$repo:$1" >/dev/null || fail "push of $1 failed"
	local d
	d=$(docker image inspect -f '{{index .RepoDigests 0}}' "$repo:$1")
	printf '%s:%s@%s' "$repo" "$ver" "${d##*@}"
}
img=$(standin good 'exec sleep 2147483647')
broken=$(standin broken 'exit 1')

cat >"$work/overrides.sh" <<'EOF'
image_re='^localhost:5000/honeygain:[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}@sha256:[0-9a-f]{64}$'
confirm_secs=90
io_arch() { echo aarch64; }
# docker manifest does not try plain HTTP by itself, even on localhost
io_manifest() {
	local r=${1%@*}
	timeout 60 docker manifest inspect --insecure "${r%:*}@${1##*@}" >/dev/null 2>&1
}
# the harness veths stand for the default route; tailscale0 is listed so only its own rule can drop it
io_uplinks() { printf '%s\n' hg-wan tailscale0; }
EOF

export OPI_IN_HONEYGAIN_EMAIL=$email OPI_IN_HONEYGAIN_PASSWORD=$password OPI_IN_HONEYGAIN_DEVICE=ci-base
export OPI_IN_IMAGE=$img

grammar='^opi-honeygain: (preflight|change|note|version|usage|health|state|warn) [a-zA-Z0-9 ._()-]+$'
# opi MODE [ID]: one SSH session's worth of the script. Every printed line must be in the grammar.
opi() {
	local rc=0 l
	out=$(bash -c 'source "$1"; source "$2"; shift 2; main "$@" </dev/null' _ "$script" "$work/overrides.sh" "$@" 2>&1) || rc=$?
	printf '%s\n' "$out"
	while IFS= read -r l; do
		[[ -z $l || $l =~ $grammar ]] || fail "a line outside the output grammar from $1"
	done <<<"$out"
	[[ $out != *"$password"* && $out != *"$email"* && ! $out =~ ci-base ]] || fail "$1 printed an account value"
	return "$rc"
}
change_id() { cat "$sd/change/id"; }
state() { cat "$sd/change/state"; }
# wait_state WANT SECONDS
wait_state() {
	local i s=""
	for ((i = 0; i < $2; i += 2)); do
		s=$(state)
		# the unit writes the state before it is done: an apply right now would be told it is busy
		[[ $s == "$1" ]] && { flock -w 120 /run/opi-tailscale.lock true; return; }
		[[ $s != rollback-failed ]] || break
		sleep 2
	done
	fail "state is $s, wanted $1"
}
# not join: newer Docker types these addresses, and join takes strings only
dns_of='{{range $i, $d := .HostConfig.Dns}}{{if $i}} {{end}}{{$d}}{{end}}'
inspect() { docker inspect -f "$2" "$1" 2>/dev/null; }
running() { [[ $(inspect honeygain '{{.State.Running}}') == true ]]; }
stopped() { ! running; }
table() { nft list table inet opi_earn >/dev/null 2>&1; }
absent() { ! docker inspect "$1" >/dev/null 2>&1; }
no_password_on_disk() {
	! grep -rqF -- "$password" "$sd" "$earn" /etc/systemd/system /run/opi-* 2>/dev/null ||
		fail "the password is in a file after $1"
	absent honeygain-next || fail "honeygain-next is left after $1"
}
supervised() {
	retry 20 running || fail "the container does not run ($1)"
	[[ $(inspect honeygain '{{.HostConfig.RestartPolicy.Name}}') == no ]] || fail "restart policy is not no ($1)"
	systemctl is-active --quiet opi-honeygain || fail "the supervisor is not active ($1)"
	systemctl is-enabled --quiet opi-honeygain || fail "the supervisor is not enabled ($1)"
	systemctl is-enabled --quiet opi-earn-lock || fail "the lock unit is not enabled ($1)"
	table || fail "no lock table ($1)"
}
disarmed() {
	! systemctl is-active --quiet opi-honeygain-rollback.timer || fail "the rollback timer is still armed ($1)"
	! systemctl is-enabled --quiet opi-honeygain-boot 2>/dev/null || fail "the boot unit is still enabled ($1)"
}
apply_and_wait() { # WHAT
	opi apply || fail "apply failed ($1)"
	[[ $out == *"change $1"* ]] || fail "apply did not report change $1"
	wait_state awaiting-confirm 200
	systemctl is-active --quiet opi-honeygain-rollback.timer || fail "the rollback timer is not armed"
}
confirm_change() {
	opi confirm "$(change_id)" || fail "confirm failed"
	[[ $(state) == confirmed ]] || fail "not confirmed"
	disarmed confirm
}
nothing_left() {
	absent honeygain && absent honeygain-next && absent honeygain-previous || fail "a container is left ($1)"
	! table || fail "the table is left ($1)"
	! docker network inspect "$net_name" >/dev/null 2>&1 || fail "the network is left ($1)"
	! systemctl is-enabled --quiet opi-honeygain 2>/dev/null || fail "the supervisor stays enabled ($1)"
	! systemctl is-enabled --quiet opi-earn-lock 2>/dev/null || fail "the lock unit stays enabled ($1)"
	[[ ! -e $earn && ! -e /etc/systemd/system/opi-earn-lock.service ]] || fail "lock files are left ($1)"
}
nets() { inspect honeygain '{{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}'; }

echo "== first install, failing container"
OPI_IN_IMAGE=$broken opi apply || fail "apply failed"
wait_state rolled-back 200
nothing_left "failed install"
no_password_on_disk "a failed install"

echo "== first install and confirm"
apply_and_wait install
systemd-analyze verify /etc/systemd/system/opi-honeygain.service /etc/systemd/system/opi-earn-lock.service \
	/etc/systemd/system/opi-honeygain-change.service /etc/systemd/system/opi-honeygain-rollback.service \
	/etc/systemd/system/opi-honeygain-rollback.timer /etc/systemd/system/opi-honeygain-boot.service ||
	fail "systemd-analyze verify failed"
systemctl show -p Before --value opi-earn-lock | grep -qw docker.service || fail "the lock unit is not before Docker"
confirm_change
supervised install
no_password_on_disk "a confirmed install"
[[ $(nets) == "$net_name " ]] || fail "the container is on '$(nets)'"
shape='{{(index .IPAM.Config 0).Subnet}} {{index .Options "com.docker.network.bridge.name"}}'
shape+=' {{index .Options "com.docker.network.bridge.enable_icc"}} {{.EnableIPv6}}'
[[ $(docker network inspect -f "$shape" "$net_name") == "$net_cidr $net_bridge false false" ]] ||
	fail "$net_name was not created as planned"
# the stand-in declares 65532 alone, so the group shows that the flag of create_container reached the process
[[ $(inspect honeygain '{{.Config.User}}') == 65532:65532 ]] || fail "the container runs as '$(inspect honeygain '{{.Config.User}}')'"
grep -Eq '^Gid:[[:space:]]+65532[[:space:]]' "/proc/$(inspect honeygain '{{.State.Pid}}')/status" || fail "the client does not run in group 65532"

# the removal steps of the plan, so that the next cases start as a Pi with the old deployment
systemctl disable --now opi-honeygain opi-earn-lock >/dev/null 2>&1
docker rm -f honeygain >/dev/null
nft delete table inet opi_earn
docker network rm "$net_name" >/dev/null
rm -rf "$sd" "$earn" /run/opi-earn.list /etc/systemd/system/opi-honeygain* /etc/systemd/system/opi-earn-lock.service
systemctl daemon-reload

sysctl -qw net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0
# netns NAME HOSTIF HOSTADDR NSADDR PREFIX
netns() {
	ip netns add "$1"
	ip link add "$2" type veth peer name eth0 netns "$1"
	ip addr add "$3/$5" dev "$2"
	ip link set "$2" up
	ip netns exec "$1" ip link set lo up
	ip netns exec "$1" ip addr add "$4/$5" dev eth0
	ip netns exec "$1" ip link set eth0 up
	ip netns exec "$1" ip route add default via "$3"
}
netns wan hg-wan "$wan_host" 192.0.2.2 24
netns oth hg-oth 203.0.113.1 203.0.113.2 26
netns ts tailscale0 203.0.113.65 203.0.113.66 26
netns lan hg-lan 198.51.100.129 198.51.100.130 25
# target NS VIA ADDR: an address inside the namespace, routed there from the runner
target() {
	ip netns exec "$1" ip addr add "$3/32" dev lo
	ip route add "$3/32" via "$2"
}
for a in "$dns1" "$dns2" "$doh" "$public" "$resolver" "${private[@]}"; do target wan 192.0.2.2 "$a"; done
target oth 203.0.113.2 "$other_if"
target ts 203.0.113.66 "$ts_if"
for i in hg-+ tailscale0; do
	iptables -I DOCKER-USER -i "$i" -j ACCEPT
	iptables -I DOCKER-USER -o "$i" -j ACCEPT
done

# listen NS ADDR PORT...: TCP and UDP, each answering "ok"
listen() {
	local ns=$1 a=$2 p
	for p in "${@:3}"; do
		ip netns exec "$ns" socat "TCP4-LISTEN:$p,bind=$a,fork,reuseaddr" 'SYSTEM:echo ok' >/dev/null 2>&1 &
		ip netns exec "$ns" socat "UDP4-RECVFROM:$p,bind=$a,fork" 'SYSTEM:echo ok' >/dev/null 2>&1 &
	done
}
# port 53 of the DoH address belongs to its DNS stand-in below
for a in "$public" "${private[@]}"; do listen wan "$a" 53 853 443 8443 25; done
listen wan "$doh" 853 443 8443 25
for a in "$dns1" "$dns2" "$resolver"; do listen wan "$a" 853 443; done
listen oth "$other_if" 8443
listen ts "$ts_if" 8443
for p in 8443 53; do
	socat "TCP4-LISTEN:$p,bind=$wan_host,fork,reuseaddr" 'SYSTEM:echo ok' >/dev/null 2>&1 &
	socat "UDP4-RECVFROM:$p,bind=$wan_host,fork" 'SYSTEM:echo ok' >/dev/null 2>&1 &
done
socat "TCP4-LISTEN:8444,bind=0.0.0.0,fork,reuseaddr" 'SYSTEM:echo ok' >/dev/null 2>&1 &
dns_server() { # PIDFILE ADDR...
	local f=$1 a args=()
	for a in "${@:2}"; do args+=(--listen-address="$a"); done
	ip netns exec wan dnsmasq --conf-file=/dev/null --no-resolv --no-hosts --bind-interfaces --pid-file="$f" \
		--address="/apply.test/$answer" "${args[@]}"
}
dns_server "$work/adguard.pid" "$dns1" "$dns2"
dns_server "$work/resolver.pid" "$resolver" "$doh"

host() { "$@"; }
lan() { ip netns exec lan "$@"; }

tcp() { [[ $("$1" timeout 6 socat -t2 - "TCP4:$2:$3,connect-timeout=2" </dev/null 2>/dev/null) == ok ]]; }
udp() { [[ $(echo q | "$1" timeout 6 socat -t2 - "UDP4:$2:$3" 2>/dev/null) == ok ]]; }
dns() { [[ $("$1" dig +short +time=2 +tries=1 "${@:3}" "@$2" x.apply.test 2>/dev/null) == "$answer" ]]; }
reaches() { # SOURCE tcp|udp|dns|dnst ADDR PORT
	case $2 in
	tcp) tcp "$1" "$3" "$4" ;;
	udp) udp "$1" "$3" "$4" ;;
	dns) dns "$1" "$3" ;;
	dnst) dns "$1" "$3" +tcp ;;
	esac
}
passes() { reaches "$@" || fail "$1 cannot reach $3 ($2 ${4-})"; }
blocked() { ! reaches "$@" || fail "$1 reaches $3 ($2 ${4-})"; }

echo "== the deployment of infrastructure-tools"
# the commands of bash-scripts/init-honeygain.sh, with the stand-in as sudtanj/honeygain:latest
docker tag "$repo:good" sudtanj/honeygain:latest
docker network create --driver bridge --subnet "$old_subnet" -o com.docker.network.bridge.name="$old_bridge" "$old_name" >/dev/null
{
	echo '#!/bin/sh'
	echo 'set -e'
	echo 'C=HONEYGAIN-DNS'
	echo 'iptables -N "$C" 2>/dev/null || iptables -F "$C"'
	for d in "$dns1" "$dns_old"; do
		for p in udp tcp; do
			echo "iptables -A \"\$C\" -d $d -p $p --dport 53 -j RETURN"
			echo "iptables -A \"\$C\" -d $d -p $p --dport 853 -j RETURN"
		done
	done
	for p in udp tcp; do
		echo "iptables -A \"\$C\" -p $p --dport 53 -j DROP"
		echo "iptables -A \"\$C\" -p $p --dport 853 -j DROP"
	done
	echo 'iptables -N DOCKER-USER 2>/dev/null || true'
	echo "iptables -C DOCKER-USER -s $old_subnet -j \"\$C\" 2>/dev/null || iptables -I DOCKER-USER 1 -s $old_subnet -j \"\$C\""
} >/usr/local/sbin/honeygain-dns-lock
chmod 755 /usr/local/sbin/honeygain-dns-lock
printf '%s\n' '[Unit]' 'After=docker.service' 'Requires=docker.service' 'PartOf=docker.service' '' '[Service]' \
	'Type=oneshot' 'RemainAfterExit=yes' 'ExecStart=/usr/local/sbin/honeygain-dns-lock' '' '[Install]' \
	'WantedBy=docker.service' >/etc/systemd/system/honeygain-dns-lock.service
systemctl daemon-reload
systemctl enable --now honeygain-dns-lock >/dev/null 2>&1
docker run -d --name honeygain --restart unless-stopped --hostname ci-base-abc123 --network "$old_name" \
	--dns "$dns1" --dns "$dns_old" --label honeygain.config=ci-old-sum -v honeygain-data:/home/nonroot \
	--read-only --tmpfs /tmp:rw,noexec,nosuid,nodev,size=8m --cpus 0.25 --cpu-shares 256 --memory 64m \
	--memory-swap 64m --oom-score-adj 500 --pids-limit 64 --cap-drop ALL --security-opt no-new-privileges \
	sudtanj/honeygain:latest -tou-accept -email "$email" -pass "$password" -device ci-base-abc123 >/dev/null
old_id=$(inspect honeygain '{{.Id}}')

old_is_back() {
	[[ $(inspect honeygain '{{.Id}}') == "$old_id" ]] || fail "the old container is not back"
	supervised takeover-rollback
	[[ $(inspect honeygain "$dns_of") == "$dns1 $dns_old" ]] || fail "its DNS pair changed"
	[[ $(nets) == "$old_name " ]] || fail "the old container is on '$(nets)'"
	! docker network inspect "$net_name" >/dev/null 2>&1 || fail "an empty $net_name is left"
	iptables -C DOCKER-USER -s "$old_subnet" -j HONEYGAIN-DNS 2>/dev/null || fail "the old lock is gone"
	absent honeygain-previous || fail "honeygain-previous is left"
}

echo "== takeover without a confirmation"
apply_and_wait takeover
wait_state rolled-back 200
old_is_back

echo "== the old deployment, back on $old_name, is still behind the lock"
docker run -d --name ctl "$busybox" sleep 300 >/dev/null
ctl_pid=$(inspect ctl '{{.State.Pid}}')
old_pid=$(inspect honeygain '{{.State.Pid}}')
ctl() { nsenter -t "$ctl_pid" -n "$@"; }
restored() { nsenter -t "$old_pid" -n "$@"; }
for row in "tcp ${private[0]} 443" "udp $doh 443" "tcp $public 25" "tcp $ts_if 8443"; do
	read -r proto a port <<<"$row"
	passes ctl "$proto" "$a" "$port"
	blocked restored "$proto" "$a" "$port"
done
passes restored tcp "$public" 443
docker rm -f ctl >/dev/null
disarmed takeover-rollback
no_password_on_disk "a rolled back takeover"
rc=0
opi status || rc=$?
((rc == 11)) || fail "status after a rollback exits $rc, expected 11"

echo "== takeover and confirm"
apply_and_wait takeover
confirm_change
supervised takeover
[[ $(nets) == "$net_name " ]] || fail "a confirmed takeover left the container on '$(nets)'"
! docker network inspect "$old_name" >/dev/null 2>&1 || fail "the old network is left"
! ip link show "$old_bridge" >/dev/null 2>&1 || fail "the old bridge is left"
[[ $(inspect honeygain "$dns_of") == "$dns1 $dns2" ]] || fail "the new DNS pair is not in use"
! iptables -S HONEYGAIN-DNS >/dev/null 2>&1 || fail "the old chain is left"
[[ ! -e /usr/local/sbin/honeygain-dns-lock && ! -e /etc/systemd/system/honeygain-dns-lock.service ]] ||
	fail "the old lock script or unit is left"
absent honeygain-previous || fail "honeygain-previous is left"
no_password_on_disk "a confirmed takeover"
opi check || fail "check failed"
[[ $out == *'change none'* && $out == *'health running restarts 0 oom no lock present'* ]] || fail "check after takeover"
[[ $out =~ usage\ memory-mib\ [0-9]+\ cpu-percent\ [0-9]+\.[0-9]{2}\ over-seconds\ [0-9]+ ]] || fail "no usage numbers"

echo "== converged"
before=$(inspect honeygain '{{.Id}} {{.State.StartedAt}}')
opi apply || fail "second apply failed"
[[ $out == *'change none'* ]] || fail "a converged host was not reported as such"
[[ $(inspect honeygain '{{.Id}} {{.State.StartedAt}}') == "$before" ]] || fail "a converged apply restarted the container"

same_as_before() {
	[[ $(inspect honeygain '{{.Id}}') == "$prev_id" ]] || fail "the previous container is not back"
	supervised replace-rollback
	absent honeygain-previous || fail "honeygain-previous is left"
}
prev_id=$(inspect honeygain '{{.Id}}')

echo "== replace without a confirmation"
OPI_IN_HONEYGAIN_PASSWORD=ci-other-password apply_and_wait replace
wait_state rolled-back 200
same_as_before
no_password_on_disk "a rolled back replace"

echo "== failing new container"
OPI_IN_IMAGE=$broken opi apply || fail "apply failed"
wait_state rolled-back 200
same_as_before

# --- the network lock, on the deployment's own network and table ---------------------------------------------
systemctl stop opi-honeygain
retry 20 stopped || fail "stopping the supervisor left the container running"
table || fail "stopping the supervisor removed the table"

sysctl -qw net.ipv6.conf.$net_bridge.disable_ipv6=0
socat "TCP6-LISTEN:8444,fork,reuseaddr,ipv6only=1" 'SYSTEM:echo ok' >/dev/null 2>&1 &
docker run -d --name probe --network "$net_name" --dns "$dns1" --dns "$dns2" \
	--sysctl net.ipv6.conf.all.disable_ipv6=0 "$busybox" sleep 1800 >/dev/null
docker run -d --name other "$busybox" sleep 1800 >/dev/null
probe_pid=$(inspect probe '{{.State.Pid}}')
other_pid=$(inspect other '{{.State.Pid}}')
# the runner's own tools, inside each source's network namespace
hg() { nsenter -t "$probe_pid" -n "$@"; }
# Docker switches IPv6 off on the interfaces of an IPv4-only network; switch it on, so that only the lock is in the way
hg sysctl -qw net.ipv6.conf.eth0.disable_ipv6=0
other() { nsenter -t "$other_pid" -n "$@"; }

ll=$(ip -6 -o addr show dev "$net_bridge" scope link | awk '{print $4; exit}')
ll=${ll%/*}
[[ -n $ll ]] || fail "$net_bridge has no link-local address to test IPv6 with"
v6() { [[ $(hg timeout 6 socat -t2 - "TCP6:[$ll%eth0]:8444,connect-timeout=2" </dev/null 2>/dev/null) == ok ]]; }

# what the lock must stop: "protocol address port"
denied=()
for a in "$resolver" "$doh"; do denied+=("dns $a 53" "dnst $a 53" "tcp $a 853" "udp $a 853"); done
denied+=("tcp $doh 443" "udp $doh 443" "tcp $doh 8443" "udp $doh 8443")
denied+=("tcp $public 25")
for a in "${private[@]}"; do denied+=("tcp $a 443" "udp $a 443"); done
denied+=("tcp $wan_host 8443" "udp $wan_host 8443" "tcp $wan_host 53" "udp $wan_host 53" "tcp $gw 8444")
denied+=("tcp $other_if 8443" "tcp $ts_if 8443")
allowed=("dns $dns1 53" "dnst $dns1 53" "dns $dns2 53" "tcp $dns1 853" "udp $dns2 853" "tcp $public 443" "udp $public 443")

# count CHAINSPEC...: packets from the bridge that match, seen by a table of the harness
counted() { nft list counter inet harness "$1" | awk '/packets/ {print $2}'; }
nft -f - <<EOF
table inet harness {
	counter dns {}
	counter multicast {}
	counter broadcast {}
	chain early {
		type filter hook prerouting priority -400; policy accept;
		iifname "$net_bridge" ip daddr $dns1 udp dport 53 counter name dns
	}
	chain late {
		type filter hook input priority 10; policy accept;
		iifname "$net_bridge" ip daddr 224.0.0.1 udp dport 9999 counter name multicast
		iifname "$net_bridge" ip daddr 255.255.255.255 udp dport 9999 counter name broadcast
	}
}
EOF
# the all-hosts group, which every interface of the runner has joined: others are dropped before the input hook
shout() {
	echo q | hg timeout 5 socat - "UDP4-DATAGRAM:224.0.0.1:9999" >/dev/null 2>&1 || true
	echo q | hg timeout 5 socat - "UDP4-DATAGRAM:255.255.255.255:9999,broadcast" >/dev/null 2>&1 || true
	sleep 1
}

echo "== without the lock every target answers (the control for what follows)"
nft delete table inet opi_earn
# the old deployment's chain is gone by now, so nothing else stands between the probe and the targets
for row in "${denied[@]}" "${allowed[@]}"; do
	read -r proto a port <<<"$row"
	passes hg "$proto" "$a" "$port"
done
retry 5 v6 || fail "IPv6 to the bridge does not work without the lock, so its block proves nothing"
shout
(($(counted multicast) > 0 && $(counted broadcast) > 0)) || fail "multicast or broadcast never arrives, even unlocked"

echo "== with the lock"
bash "$earn/lock.sh" load || fail "lock.sh load failed"
table || fail "lock.sh load loaded no table"
for row in "${denied[@]}"; do
	read -r proto a port <<<"$row"
	blocked hg "$proto" "$a" "$port"
done
for row in "${allowed[@]}"; do
	read -r proto a port <<<"$row"
	passes hg "$proto" "$a" "$port"
done
! v6 || fail "the container sends IPv6"
nft reset counters table inet harness >/dev/null
shout
(($(counted multicast) == 0 && $(counted broadcast) == 0)) || fail "multicast or broadcast leaves the container"

echo "== names resolve through Docker's resolver, over $net_bridge, by AdGuard alone"
nft reset counters table inet harness >/dev/null
dns hg 127.0.0.11 || fail "the container cannot resolve"
(($(counted dns) > 0)) || fail "the query did not cross $net_bridge, so the lock never saw it"
kill "$(<"$work/adguard.pid")"
sleep 1
! dns hg 127.0.0.11 || fail "another resolver answered while AdGuard was down"
dns_server "$work/adguard.pid" "$dns1" "$dns2"
dns hg 127.0.0.11 || fail "the AdGuard stand-in did not come back"

echo "== an address rewrite on the host does not open a way in"
iptables -t nat -I PREROUTING -d "$dnat_private" -j DNAT --to-destination "${private[0]}"
iptables -t nat -I PREROUTING -d "$dnat_host" -j DNAT --to-destination "$wan_host"
for a in "$dnat_private" "$dnat_host"; do
	passes other tcp "$a" 8443
	blocked hg tcp "$a" 8443
done

echo "== nobody else is affected"
for src in host other lan; do
	for row in "dns $resolver 53" "dns $dns1 53" "tcp $doh 443" "udp $doh 443" "tcp $public 25" "tcp ${private[0]} 443" \
		"tcp $other_if 8443" "tcp $ts_if 8443"; do
		read -r proto a port <<<"$row"
		passes "$src" "$proto" "$a" "$port"
	done
done

# --- containers on the shared network cannot reach each other (AC-039) --------------------------------------
# run_peer NAME NETWORK: a container that answers on 9000
run_peer() {
	docker run -d --name "$1" --network "$2" "$busybox" sleep 1800 >/dev/null
	local pid
	pid=$(inspect "$1" '{{.State.Pid}}')
	nsenter -t "$pid" -n socat TCP4-LISTEN:9000,fork,reuseaddr 'SYSTEM:echo ok' >/dev/null 2>&1 &
	nsenter -t "$pid" -n socat UDP4-RECVFROM:9000,fork 'SYSTEM:echo ok' >/dev/null 2>&1 &
}
addr() { inspect "$1" '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}'; }
meets() { # SOURCE ADDR WHAT
	retry 3 tcp "$1" "$2" 9000 && udp "$1" "$2" 9000 && "$1" ping -c1 -W2 "$2" >/dev/null 2>&1 ||
		fail "$1 cannot reach $2 $3"
}
apart() { # SOURCE ADDR WHAT
	! tcp "$1" "$2" 9000 || fail "$1 connects to $2 by TCP $3"
	! udp "$1" "$2" 9000 || fail "$1 reaches $2 by UDP $3"
	! "$1" ping -c1 -W2 "$2" >/dev/null 2>&1 || fail "$1 pings $2 $3"
}
echo "== two containers on $net_name"
docker network create hg-ctl >/dev/null
run_peer peer "$net_name"
run_peer ctl-b hg-ctl
docker run -d --name ctl-a --network hg-ctl "$busybox" sleep 1800 >/dev/null
ctl_pid=$(inspect ctl-a '{{.State.Pid}}')
peer_ip=$(addr peer)
meets ctl "$(addr ctl-b)" "on a control network, under the lock"
[[ $(</proc/sys/net/bridge/bridge-nf-call-iptables) == 1 ]] || fail "bridged packets skip the IP hooks"
apart hg "$peer_ip" "with both settings"
nft delete table inet opi_earn
apart hg "$peer_ip" "with Docker's icc setting alone"
# DOCKER-USER runs before Docker's own drop, so this takes Docker's setting out of the way
iptables -I DOCKER-USER -i "$net_bridge" -o "$net_bridge" -j ACCEPT
retry 5 tcp hg "$peer_ip" 9000 || fail "the probe fails with neither setting, so the blocks prove nothing"
meets hg "$peer_ip" "with neither setting"
bash "$earn/lock.sh" load || fail "lock.sh load failed"
apart hg "$peer_ip" "with the lock alone"
iptables -D DOCKER-USER -i "$net_bridge" -o "$net_bridge" -j ACCEPT
docker rm -f probe other peer ctl-a ctl-b >/dev/null
docker network rm hg-ctl >/dev/null

# --- boot, Docker restart and a lock that fails (AC-026) ------------------------------------------------------
start() {
	systemctl start opi-honeygain || true
	retry 20 running || fail "the supervisor did not start the container ($1)"
}
echo "== Docker restarts with no table, as after a boot"
systemctl stop opi-honeygain
nft delete table inet opi_earn
stdbuf -oL nft monitor new tables 2>/dev/null | while IFS= read -r l; do
	printf '%s %s\n' "$(date +%s%N)" "$l"
done >"$work/monitor" &
sleep 1
systemctl restart docker
retry 60 running || fail "the container did not come back after a Docker restart"
sleep 1
loaded=$(awk '/opi_earn/ {print $1; exit}' "$work/monitor")
[[ -n $loaded ]] || fail "the monitor saw no table being added"
started=$(date -d "$(inspect honeygain '{{.State.StartedAt}}')" +%s%N)
((loaded < started)) || fail "the container started before its lock was loaded"

echo "== a lock that cannot load"
cp -p "$earn/lock.nft" "$work/lock.nft"
systemctl stop opi-honeygain
nft delete table inet opi_earn
echo 'not a ruleset' >"$earn/lock.nft"
systemctl start opi-honeygain >/dev/null 2>&1 || true
sleep 10
stopped || fail "the container started although the lock cannot load"
systemctl is-active --quiet docker || fail "a lock error stopped Docker"
cp -p "$work/lock.nft" "$earn/lock.nft"
systemctl stop opi-honeygain
start "after repairing lock.nft"
echo 'not a ruleset' >"$earn/lock.nft"
nft delete table inet opi_earn
retry 10 stopped || fail "a running container stays up with no table and a broken lock"
sleep 65
stopped || fail "the restart started the container although the lock cannot load"
systemctl is-active --quiet docker || fail "a lock error stopped Docker"
cp -p "$work/lock.nft" "$earn/lock.nft"

echo "== a second network"
systemctl stop opi-honeygain
start "before the second network"
docker network connect bridge honeygain
retry 75 stopped || fail "the container keeps running on a second network"
docker network disconnect bridge honeygain

echo "== an unknown container on the shared network"
systemctl stop opi-honeygain
start "before the unknown container"
# created and never started: a stopped member counts too
docker create --name intruder --network "$net_name" "$busybox" sleep 1800 >/dev/null
retry 75 stopped || fail "the container keeps running beside an unknown member"
systemctl restart opi-honeygain >/dev/null 2>&1 || true
sleep 15
stopped || fail "the container starts while an unknown member is attached"
! absent intruder || fail "the unknown container was removed"
docker rm -f intruder >/dev/null
systemctl stop opi-honeygain
systemctl reset-failed opi-honeygain 2>/dev/null || true
start "once the unknown container is gone"

echo "== the ruleset is flushed"
systemctl stop opi-honeygain
start "before the flush"
nft flush ruleset
retry 10 stopped || fail "the container still runs 10 s after the ruleset was flushed"
echo "honeygain-apply: ok"
