#!/usr/bin/bash
# Runs the real scripts/opi/earn-net.sh, honeygain.sh and packetstream.sh, joined as the workflow sends them, with
# systemd, Docker and nftables against stand-in images and network namespaces (specs/024-opi-packetstream, AC-022,
# AC-025, AC-026, AC-031 to AC-035, AC-043), beside a running Honeygain. What does not differ from Honeygain is left
# to tests/integration/honeygain-apply.sh. Disposable runners only:
#   sudo --preserve-env=GITHUB_ACTIONS bash tests/integration/packetstream-apply.sh
# No real account, device or resolver takes part: every address the probes reach lives in a namespace on the runner.
# Overrides, and nothing else: io_arch, io_manifest, image_re, confirm_secs and io_uplinks.
set -euo pipefail
cd "${0%/*}/../.."
repo_root=$PWD
[[ ${GITHUB_ACTIONS-} == true ]] || { echo "packetstream-apply: runs on a GitHub-hosted runner only" >&2; exit 1; }
((EUID == 0)) || { echo "packetstream-apply: needs root" >&2; exit 1; }

parts=("$repo_root/scripts/opi/earn-net.sh" "$repo_root/scripts/opi/honeygain.sh" "$repo_root/scripts/opi/packetstream.sh")
for f in "${parts[@]}"; do
	[[ -f $f ]] || { echo "packetstream-apply: ${f#"$repo_root"/} does not exist yet (024 P4)" >&2; exit 1; }
done
sd=/var/lib/packetstream-deploy
earn=/var/lib/opi-earn
work=/run/packetstream-apply
reg_image=docker.io/library/registry:2.8.3@sha256:a3d8aaa63ed8681a604f1dea0aa03f100d5895b6a58ace528858a7b332415373
busybox=docker.io/library/busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
ver=2.5.2
cid=CiStandIn01

# private addresses are built from fragments, as tests/public.sh does
net_name=earn-net net_bridge=br-earn gw="10"".213.54.1"
old_name=packetstream-net old_bridge=br-pstream old_subnet="10"".213.53.40/29"
dns1=94.140.14.15 dns2=94.140.15.16 dns_old=94.140.14.16
doh=1.1.1.1
public=198.51.100.10
resolver=198.51.100.53
private=("10"".231.99.10" "172"".31.99.10" "192"".168.99.10" 100.64.99.10 169.254.99.10)
wan_host=192.0.2.1
answer=192.0.2.99
ts_if=203.0.113.70
mkdir -p "$work"
cat "${parts[0]}" "${parts[1]}" >"$work/honeygain.sh"
cat "${parts[@]}" >"$work/packetstream.sh"

fail() {
	echo "packetstream-apply: $*" >&2
	{
		journalctl --no-pager -n 80 -u 'opi-packetstream*' -u 'opi-honeygain*' -u 'opi-earn*'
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

# --- the stand-in images ---------------------------------------------------------------------------------------
docker run -d --name registry -p 127.0.0.1:5000:5000 "$reg_image" >/dev/null
standin() { # APP TAG COMMAND -> the digest reference
	docker build -q -t "localhost:5000/$1:$2" - >/dev/null <<EOF || fail "building the $1 $2 stand-in failed"
FROM $busybox
LABEL org.opencontainers.image.version=$ver
USER 65532:65532
ENTRYPOINT ["/bin/sh", "-c", "$3", "$1"]
CMD []
EOF
	retry 30 docker push -q "localhost:5000/$1:$2" >/dev/null || fail "push of $1 $2 failed"
	local d
	d=$(docker image inspect -f '{{index .RepoDigests 0}}' "localhost:5000/$1:$2")
	printf 'localhost:5000/%s:%s@%s' "$1" "$ver" "${d##*@}"
}
# the good one stays up only with a CID in its environment, as the client does
img=$(standin packetstream good 'test -n \"$CID\" && exec sleep 2147483647')
broken=$(standin packetstream broken 'exit 1')
hg_img=$(standin honeygain good 'exec sleep 2147483647')

cat >"$work/overrides.sh" <<'EOF'
image_re="^localhost:5000/$APP:[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}@sha256:[0-9a-f]{64}$"
# the settle window is the real 60 s, so the deadline leaves room to confirm after it
confirm_secs=100
io_arch() { echo aarch64; }
io_manifest() {
	local r=${1%@*}
	timeout 60 docker manifest inspect --insecure "${r%:*}@${1##*@}" >/dev/null 2>&1
}
io_uplinks() { printf '%s\n' ps-wan tailscale0; }
EOF

export OPI_IN_PACKETSTREAM_CID=$cid OPI_IN_PACKETSTREAM_DEVICE=ci-base
export OPI_IN_HONEYGAIN_EMAIL=ci OPI_IN_HONEYGAIN_PASSWORD=ci OPI_IN_HONEYGAIN_DEVICE=ci-hg

# opi APP MODE [ID]: one SSH session's worth of the script. Every printed line must be in the grammar.
opi() {
	local app=$1 rc=0 l image=$img
	shift
	[[ $app != honeygain ]] || image=$hg_img
	image=${OPI_IN_IMAGE:-$image}
	out=$(OPI_IN_APP=$app OPI_IN_IMAGE=$image bash -c 'source "$1"; source "$2"; shift 2; main "$@" </dev/null' \
		_ "$work/$app.sh" "$work/overrides.sh" "$@" 2>&1) || rc=$?
	printf '%s\n' "$out"
	while IFS= read -r l; do
		[[ -z $l || $l =~ ^opi-$app:\ (preflight|change|note|version|usage|health|state|warn)\ [a-zA-Z0-9\ ._()-]+$ ]] ||
			fail "a line outside the output grammar from $app $1"
	done <<<"$out"
	[[ $out != *"$cid"* && $out != *ci-base* ]] || fail "$app $1 printed an account value"
	return "$rc"
}
state() { cat "$sd/change/state"; }
wait_state() { # WANT SECONDS [STATE_DIR]
	local i s="" d=${3:-$sd}
	for ((i = 0; i < $2; i += 2)); do
		s=$(cat "$d/change/state")
		# the unit writes the state before it is done: an apply right now would be told it is busy
		[[ $s == "$1" ]] && { flock -w 120 /run/opi-tailscale.lock true; return; }
		[[ $s != rollback-failed ]] || break
		sleep 2
	done
	fail "state is $s, wanted $1"
}
inspect() { docker inspect -f "$2" "$1" 2>/dev/null; }
dns_of='{{range $i, $d := .HostConfig.Dns}}{{if $i}} {{end}}{{$d}}{{end}}'
nets() { inspect packetstream '{{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}'; }
running() { [[ $(inspect packetstream '{{.State.Running}}') == true ]]; }
stopped() { ! running; }
table() { nft list table inet opi_earn >/dev/null 2>&1; }
absent() { ! docker inspect "$1" >/dev/null 2>&1; }
supervised() {
	retry 20 running || fail "the container does not run ($1)"
	[[ $(inspect packetstream '{{.HostConfig.RestartPolicy.Name}}') == no ]] || fail "restart policy is not no ($1)"
	systemctl is-active --quiet opi-packetstream || fail "the supervisor is not active ($1)"
	table || fail "no lock table ($1)"
}
cid_nowhere() {
	! grep -rqF -- "$cid" "$sd" "$earn" /etc/systemd/system /run/opi-* 2>/dev/null || fail "the CID is in a file ($1)"
	# no grep -q: under pipefail its early exit would hide the match
	[[ -z $(journalctl --no-pager 2>/dev/null | grep -F -- "$cid" || true) ]] || fail "the CID is in the journal ($1)"
}
apply_and_wait() { # CHANGE
	opi packetstream apply || fail "apply failed ($1)"
	[[ $out == *"change $1"* ]] || fail "apply did not report change $1"
	wait_state awaiting-confirm 200
}
confirm_change() {
	opi packetstream confirm "$(cat "$sd/change/id")" || fail "confirm failed"
	[[ $(state) == confirmed ]] || fail "not confirmed"
}

echo "== Honeygain first, as the neighbour"
opi honeygain apply || fail "the Honeygain apply failed"
wait_state awaiting-confirm 200 /var/lib/honeygain-deploy
opi honeygain confirm "$(cat /var/lib/honeygain-deploy/change/id)" || fail "the Honeygain confirm failed"
hg_before=$(inspect honeygain '{{.Id}} {{.State.StartedAt}}')
honeygain_intact() {
	[[ $(inspect honeygain '{{.Id}} {{.State.StartedAt}}') == "$hg_before" ]] || fail "Honeygain was restarted or replaced ($1)"
	opi honeygain check || fail "the Honeygain check failed ($1)"
	[[ $out == *'health running restarts 0 oom no lock present'* ]] || fail "Honeygain is not intact ($1)"
}

echo "== a failing container on a first install"
OPI_IN_IMAGE=$broken opi packetstream apply || fail "apply failed"
wait_state rolled-back 200
absent packetstream && absent packetstream-next || fail "a container is left after a failed install"
table || fail "the failed install removed Honeygain's lock"
honeygain_intact "failed install"

echo "== install and confirm: the container gets what production gives it"
apply_and_wait install
systemd-analyze verify /etc/systemd/system/opi-packetstream{,-change,-rollback,-boot}.service \
	/etc/systemd/system/opi-packetstream-rollback.timer || fail "systemd-analyze verify failed"
confirm_change
supervised install
[[ $(nets) == "$net_name " ]] || fail "the container is on '$(nets)'"
shape='{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}} {{.HostConfig.NanoCpus}} {{.HostConfig.PidsLimit}}'
shape+=' {{.HostConfig.ReadonlyRootfs}} {{.HostConfig.CapDrop}} {{.HostConfig.SecurityOpt}} {{.HostConfig.OomScoreAdj}}'
shape+=' {{len .HostConfig.PortBindings}} {{len .Mounts}}'
[[ $(inspect packetstream "$shape") == "134217728 134217728 250000000 64 true [ALL] [no-new-privileges] 500 0 0" ]] ||
	fail "the limits are '$(inspect packetstream "$shape")'"
[[ $(inspect packetstream "$dns_of") == "$dns1 $dns2" ]] || fail "the DNS pair"
pid=$(inspect packetstream '{{.State.Pid}}')
tr '\0' '\n' <"/proc/$pid/environ" | grep -qxF "CID=$cid" || fail "the client process has no CID"
[[ $(inspect packetstream '{{.Config.Hostname}}') =~ ^ci-base-[0-9a-f]{6}$ ]] || fail "the host name"
for row in "/tmp size=8192k" "/var/lib/packetstream size=16384k"; do
	read -r dir size <<<"$row"
	line=$(grep " $dir tmpfs " "/proc/$pid/mounts") || fail "$dir is not a tmpfs"
	for o in noexec nosuid nodev "$size"; do
		[[ $line == *"$o"* ]] || fail "$dir lacks $o"
	done
	docker exec packetstream sh -c "cp /bin/busybox $dir/true" || fail "$dir is not writable by the client"
	! docker exec packetstream "$dir/true" 2>/dev/null || fail "a file in $dir can be executed"
	docker exec packetstream rm "$dir/true"
done
! docker exec packetstream touch /usr/local/x 2>/dev/null || fail "the root is writable"
cid_nowhere "after an install"
before=$(inspect packetstream '{{.Id}} {{.State.StartedAt}}')
opi packetstream apply || fail "second apply failed"
[[ $out == *'change none'* && $(inspect packetstream '{{.Id}} {{.State.StartedAt}}') == "$before" ]] ||
	fail "a converged apply changed the container"
opi packetstream check || fail "check failed"
[[ $out =~ usage\ peak-mib\ [0-9]+ ]] || fail "no peak memory"
honeygain_intact install

echo "== the two apps cannot reach each other"
# meet FROM TO: TCP 9000 from one container's network namespace to the other's address
meet() {
	local from to addr listener rc=0
	from=$(inspect "$1" '{{.State.Pid}}') to=$(inspect "$2" '{{.State.Pid}}')
	addr=$(inspect "$2" '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')
	nsenter -t "$to" -n socat TCP4-LISTEN:9000,reuseaddr 'SYSTEM:echo ok' >/dev/null 2>&1 &
	listener=$!
	sleep 1
	[[ $(nsenter -t "$from" -n timeout 6 socat -t2 - "TCP4:$addr:9000,connect-timeout=2" </dev/null 2>/dev/null) == ok ]] || rc=1
	kill "$listener" 2>/dev/null || true
	return "$rc"
}
! meet packetstream honeygain || fail "PacketStream reaches Honeygain"
! meet honeygain packetstream || fail "Honeygain reaches PacketStream"

echo "== a probe in PacketStream's place, against the shared lock"
sysctl -qw net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0
netns() { # NAME HOSTIF HOSTADDR NSADDR PREFIX
	ip netns add "$1"
	ip link add "$2" type veth peer name eth0 netns "$1"
	ip addr add "$3/$5" dev "$2"
	ip link set "$2" up
	ip netns exec "$1" ip link set lo up
	ip netns exec "$1" ip addr add "$4/$5" dev eth0
	ip netns exec "$1" ip link set eth0 up
	ip netns exec "$1" ip route add default via "$3"
}
netns wan ps-wan "$wan_host" 192.0.2.2 24
netns ts tailscale0 203.0.113.65 203.0.113.66 26
target() { # NS VIA ADDR
	ip netns exec "$1" ip addr add "$3/32" dev lo
	ip route add "$3/32" via "$2"
}
for a in "$dns1" "$dns2" "$doh" "$public" "$resolver" "${private[@]}"; do target wan 192.0.2.2 "$a"; done
target ts 203.0.113.66 "$ts_if"
for i in ps-wan tailscale0; do
	iptables -I DOCKER-USER -i "$i" -j ACCEPT
	iptables -I DOCKER-USER -o "$i" -j ACCEPT
done
listen() { # NS ADDR PORT...
	local ns=$1 a=$2 p
	for p in "${@:3}"; do
		ip netns exec "$ns" socat "TCP4-LISTEN:$p,bind=$a,fork,reuseaddr" 'SYSTEM:echo ok' >/dev/null 2>&1 &
		ip netns exec "$ns" socat "UDP4-RECVFROM:$p,bind=$a,fork" 'SYSTEM:echo ok' >/dev/null 2>&1 &
	done
}
for a in "$public" "${private[@]}"; do listen wan "$a" 443 25; done
listen wan "$doh" 853 443
listen wan "$resolver" 853
listen wan "$dns1" 853
listen ts "$ts_if" 8443
socat "TCP4-LISTEN:8443,bind=$wan_host,fork,reuseaddr" 'SYSTEM:echo ok' >/dev/null 2>&1 &
socat "TCP6-LISTEN:8444,fork,reuseaddr,ipv6only=1" 'SYSTEM:echo ok' >/dev/null 2>&1 &
socat "TCP4-LISTEN:8445,bind=0.0.0.0,fork,reuseaddr" 'SYSTEM:echo ok' >/dev/null 2>&1 &
dns_args=(--conf-file=/dev/null --no-resolv --no-hosts --bind-interfaces "--address=/apply.test/$answer")
for a in "$dns1" "$dns2" "$resolver" "$doh"; do dns_args+=("--listen-address=$a"); done
ip netns exec wan dnsmasq "${dns_args[@]}" --pid-file="$work/dns.pid"

sysctl -qw "net.ipv6.conf.$net_bridge.disable_ipv6=0"
systemctl stop opi-packetstream
# its supervisor stops Honeygain when it sees the table gone, as the probe below deletes it
systemctl stop opi-honeygain
docker rename packetstream ps-held
docker run -d --name packetstream --network "$net_name" --dns "$dns1" --dns "$dns2" \
	--sysctl net.ipv6.conf.all.disable_ipv6=0 "$busybox" sleep 600 >/dev/null
probe=$(inspect packetstream '{{.State.Pid}}')
in_probe() { nsenter -t "$probe" -n "$@"; }
in_probe sysctl -qw net.ipv6.conf.eth0.disable_ipv6=0
ll=$(ip -6 -o addr show dev "$net_bridge" scope link | awk '{print $4; exit}')
ll=${ll%/*}
[[ -n $ll ]] || fail "$net_bridge has no link-local address to test IPv6 with"
reaches() { # tcp|dns ADDR PORT
	case $1 in
	tcp) [[ $(in_probe timeout 6 socat -t2 - "TCP4:$2:$3,connect-timeout=2" </dev/null 2>/dev/null) == ok ]] ;;
	v6) [[ $(in_probe timeout 6 socat -t2 - "TCP6:[$2%eth0]:$3,connect-timeout=2" </dev/null 2>/dev/null) == ok ]] ;;
	dns) [[ $(in_probe dig +short +time=2 +tries=1 "@$2" x.apply.test 2>/dev/null) == "$answer" ]] ;;
	esac
}
denied=("dns $resolver 53" "dns $doh 53" "tcp $resolver 853" "tcp $doh 853" "tcp $doh 443" "tcp $public 25"
	"tcp $wan_host 8443" "tcp $gw 8445" "tcp $ts_if 8443" "v6 $ll 8444")
for a in "${private[@]}"; do denied+=("tcp $a 443"); done
allowed=("dns $dns1 53" "dns $dns2 53" "tcp $dns1 853" "tcp $public 443")
# without the lock every target answers, so the blocks below are the lock's
nft delete table inet opi_earn
for row in "${denied[@]}" "${allowed[@]}"; do
	read -r proto a port <<<"$row"
	retry 3 reaches "$proto" "$a" "$port" || fail "without the lock the probe cannot reach $a $proto $port"
done
bash "$earn/lock.sh" load || fail "lock.sh load failed"
for row in "${denied[@]}"; do
	read -r proto a port <<<"$row"
	! reaches "$proto" "$a" "$port" || fail "the probe reaches $a ($proto $port)"
done
for row in "${allowed[@]}"; do
	read -r proto a port <<<"$row"
	reaches "$proto" "$a" "$port" || fail "the probe cannot reach $a ($proto $port)"
done
docker rm -f packetstream >/dev/null
docker rename ps-held packetstream
systemctl start opi-honeygain
retry 20 eval '[[ $(inspect honeygain "{{.State.Running}}") == true ]]' || fail "Honeygain did not start again"
# from here on a new id or start time means that a PacketStream change touched it
hg_before=$(inspect honeygain '{{.Id}} {{.State.StartedAt}}')

echo "== two supervisors reload the lock at once"
flock /run/opi-earn.load.lock sleep 8 &
holder=$!
sleep 1
start=$SECONDS
bash "$earn/lock.sh" load || fail "lock.sh load failed while another load held the lock"
((SECONDS - start >= 5)) || fail "lock.sh load did not wait for the other load"
wait "$holder"
for i in {1..20}; do
	bash "$earn/lock.sh" load &
	a=$!
	bash "$earn/lock.sh" load &
	wait "$a" && wait "$!" || fail "one of two loads at once failed (round $i)"
done
table || fail "no table after the parallel loads"

echo "== a lock that cannot load"
systemctl start opi-packetstream
retry 20 running || fail "the supervisor did not start the container again"
cp -p "$earn/lock.nft" "$work/lock.nft"
systemctl stop opi-packetstream
echo 'not a ruleset' >"$earn/lock.nft"
systemctl start opi-packetstream >/dev/null 2>&1 || true
sleep 10
stopped || fail "the container started although the lock cannot load"
systemctl is-active --quiet docker || fail "a lock error stopped Docker"
cp -p "$work/lock.nft" "$earn/lock.nft"

# --- the deployment of infrastructure-tools --------------------------------------------------------------------
# the removal steps of the plan for PacketStream alone: Honeygain, the network and the lock stay
systemctl disable --now opi-packetstream >/dev/null 2>&1
docker rm -f packetstream >/dev/null
rm -rf "$sd" /etc/systemd/system/opi-packetstream*
systemctl daemon-reload

# the commands of bash-scripts/init-packetstream.sh, with the stand-in as sudtanj/packetstream:latest
docker tag localhost:5000/packetstream:good sudtanj/packetstream:latest
docker network create --driver bridge --subnet "$old_subnet" -o com.docker.network.bridge.name="$old_bridge" "$old_name" >/dev/null
{
	echo '#!/bin/sh'
	echo 'set -e'
	echo 'C=PACKETSTREAM-DNS'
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
} >/usr/local/sbin/packetstream-dns-lock
chmod 755 /usr/local/sbin/packetstream-dns-lock
/usr/local/sbin/packetstream-dns-lock
printf '%s\n' '[Unit]' 'After=docker.service' 'Requires=docker.service' 'PartOf=docker.service' '' '[Service]' \
	'Type=oneshot' 'RemainAfterExit=yes' 'ExecStart=/usr/local/sbin/packetstream-dns-lock' '' '[Install]' \
	'WantedBy=docker.service' >/etc/systemd/system/packetstream-dns-lock.service
systemctl daemon-reload
systemctl enable --now packetstream-dns-lock >/dev/null 2>&1
docker run -d --name packetstream --restart unless-stopped --hostname ci-base-abc123 --network "$old_name" \
	--dns "$dns1" --dns "$dns_old" --label packetstream.config=ci-old-sum --read-only \
	--tmpfs /tmp:rw,noexec,nosuid,nodev,size=4m --cpus 0.25 --cpu-shares 256 --memory 64m --memory-swap 64m \
	--oom-score-adj 500 --pids-limit 64 --cap-drop ALL --security-opt no-new-privileges -e "CID=$cid" \
	sudtanj/packetstream:latest >/dev/null
old_id=$(inspect packetstream '{{.Id}}')

echo "== takeover without a confirmation"
apply_and_wait takeover
wait_state rolled-back 200
[[ $(inspect packetstream '{{.Id}}') == "$old_id" ]] || fail "the old container is not back"
supervised takeover-rollback
[[ $(inspect packetstream "$dns_of") == "$dns1 $dns_old" ]] || fail "its DNS pair changed"
[[ $(nets) == "$old_name " ]] || fail "the old container is on '$(nets)'"
iptables -C DOCKER-USER -s "$old_subnet" -j PACKETSTREAM-DNS 2>/dev/null || fail "the old rules are gone"
absent packetstream-previous || fail "packetstream-previous is left"
honeygain_intact "takeover rollback"

echo "== takeover and confirm"
apply_and_wait takeover
confirm_change
supervised takeover
[[ $(nets) == "$net_name " && $(inspect packetstream "$dns_of") == "$dns1 $dns2" ]] || fail "the takeover kept the old network"
! docker network inspect "$old_name" >/dev/null 2>&1 || fail "the old network is left"
! ip link show "$old_bridge" >/dev/null 2>&1 || fail "the old bridge is left"
! iptables -S PACKETSTREAM-DNS >/dev/null 2>&1 || fail "the old chain is left"
[[ ! -e /usr/local/sbin/packetstream-dns-lock && ! -e /etc/systemd/system/packetstream-dns-lock.service ]] ||
	fail "the old lock script or unit is left"
absent packetstream-previous || fail "packetstream-previous is left"
cid_nowhere "after a takeover"
honeygain_intact takeover
echo "packetstream-apply: ok in $SECONDS s"
