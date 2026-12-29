#!/usr/bin/bash
# CI step for Tailscale on the GCP VM. Streamed over IAP SSH and run as root by the gcp-vm-run workflow, which
# sends TAILSCALE_OAUTH_CLIENT_SECRET and TAILSCALE_TAGS as GCPVM_IN_ variables. Plan:
# specs/009-gcp-vm-init. A port of init-tailscale.sh without its tuning knobs. Only comments, main() and the
# final call sit at the top level, so a copy cut by a dropped stream is a syntax error and runs nothing.
# Tool output goes to the VM log. fd 3, the session's stdout, carries only "gcp-vm-tailscale:" lines, never the
# key, an address, the tailnet or the node name. Each step checks the state first, so a second run on a
# converged VM prints "unchanged" and does not restart tailscaled.
main() {
	umask 077
	trap '' PIPE
	# Header values are copied out and unset before any child process starts, so no child sees a header name.
	ts_key=${GCPVM_IN_TAILSCALE_OAUTH_CLIENT_SECRET:-}
	ts_tags=${GCPVM_IN_TAILSCALE_TAGS:-}
	update_only=${GCPVM_IN_TAILSCALE_UPDATE_ONLY:-}
	unset "${!GCPVM_IN_@}"
	[[ $ts_key != - ]] || ts_key=
	[[ $ts_tags != - ]] || ts_tags=
	[[ $update_only == 1 ]] || update_only=
	exec 9>/run/gcp-vm-tailscale.lock || { echo "gcp-vm-tailscale: cannot open lock (run as root)"; exit 1; }
	flock -n 9 || { echo "gcp-vm-tailscale: busy"; exit 75; }
	# A SIGKILL skips the EXIT trap and leaves its key file behind.
	rm -f /run/gcp-vm-tailscale.key.*
	LC_ALL=C
	log=/var/log/gcp-vm-tailscale.log
	{ IFS= read -r -N 1048577 _ <"$log"; } 2>/dev/null && : >"$log"
	exec 3>&1 >>"$log" 2>&1
	say() { printf 'gcp-vm-tailscale: %s\n' "$*" >&3 || true; }
	step=start action=none updating=0 prechecked=0 checked=0 fail=0 bindir= keyfile= tgz= sj= state=
	set -euo pipefail
	set -o errtrace

	# Values the script is pinned to.
	hostname=gcp-free-tier-vm
	check_minutes=720
	sock=/run/tailscale/tailscaled.sock
	unit=/etc/systemd/system/tailscaled.service
	sysctl_conf=/etc/sysctl.d/99-tailscale.conf
	mds=http://169.254.169.254/computeMetadata/v1
	dns64_servers="2001:4860:4860::6464 2001:4860:4860::64"
	base=https://pkgs.tailscale.com/stable
	re_state='"BackendState"[[:space:]]*:[[:space:]]*"([^"]+)"'
	re_tags='^tag:[A-Za-z0-9][A-Za-z0-9_-]*(,tag:[A-Za-z0-9][A-Za-z0-9_-]*)*$'
	re_tarball='"amd64"[[:space:]]*:[[:space:]]*"(tailscale_([0-9]+\.[0-9]+\.[0-9]+)_amd64\.tgz)"'

	# Secrets and the tailnet never reach the log unmasked: literal values first, then token shapes.
	redact() {
		local l
		while IFS= read -r l || [[ -n $l ]]; do
			[[ -z $ts_key ]] || l=${l//"$ts_key"/***}
			while [[ $l =~ (tskey-[A-Za-z0-9-]+|login\.tailscale\.com/a/[A-Za-z0-9]+|gh[pousr]_[A-Za-z0-9]+|github_pat_[A-Za-z0-9_]+|sk-[A-Za-z0-9_-]+) ]]; do
				l=${l/"${BASH_REMATCH[0]}"/***}
			done
			printf '%s\n' "$l"
		done
	}
	fetch() { curl --proto '=http,https' --max-redirs 0 "$@"; }
	pass() { echo "ok: $*"; }
	warn() { echo "warning: $*"; }
	bad() {
		echo "bad: $*"
		fail=1
	}
	# fail_if_bad: ends the run when a check above called bad, with the status and journal in the log.
	fail_if_bad() {
		((!fail)) && return 0
		tailscale status 2>&1 | redact || true
		journalctl -u tailscaled.service -n 40 --no-pager 2>&1 | redact || true
		say "failed $step"
		exit 1
	}
	refresh_status() {
		sj=$(timeout 20 tailscale status --json 2>/dev/null) || sj=
		state=
		if [[ $sj =~ $re_state ]]; then state=${BASH_REMATCH[1]}; fi
	}
	# is_authed: Running, or not logged out and holding a tailnet address. NeedsLogin always counts as not.
	is_authed() {
		refresh_status
		[[ $state == Running ]] && return 0
		[[ $state != NeedsLogin ]] && timeout 20 tailscale ip -4 >/dev/null 2>&1
	}
	# restore_backup puts the binaries of the previous version back after a failed update.
	restore_backup() {
		local b
		for b in tailscaled tailscale; do
			if [[ -e $bindir/$b.bak ]]; then mv -f "$bindir/$b.bak" "$bindir/$b" || true; fi
		done
		systemctl start tailscaled.service || true
	}
	on_exit() {
		[[ -z $keyfile ]] || rm -f "$keyfile"
		[[ -z $tgz ]] || rm -f "$tgz"
		if ((updating)); then restore_backup; fi
	}
	on_signal() {
		say "interrupted during $step"
		exit 143
	}
	# read_installed sets installed (empty when there is no working binary) and fresh (a check ended well lately).
	read_installed() {
		installed=
		if [[ -x $bindir/tailscaled ]]; then
			installed=$(tailscale version 2>/dev/null) || installed=
			installed=${installed%%$'\n'*}
		fi
		fresh=0
		if [[ -n $installed && -r $stamp ]]; then
			read -r last <"$stamp" || last=0
			printf -v now '%(%s)T' -1
			if [[ $last =~ ^[0-9]+$ ]] && ((now - last < check_minutes * 60)); then fresh=1; fi
		fi
	}
	# check_latest reads the published version once and sets checked, action, latest and tgz_name.
	check_latest() {
		json=$(fetch -fsS -m 20 "$base/?mode=json") || json=
		tgz_name=
		latest=
		if [[ $json =~ $re_tarball ]]; then
			tgz_name=${BASH_REMATCH[1]}
			latest=${BASH_REMATCH[2]}
		fi
		if [[ -n $tgz_name ]]; then
			checked=1
			if [[ -z $installed ]]; then
				action=install
			elif [[ $installed != "$latest" ]]; then
				action=update
			fi
		elif [[ -n $installed ]]; then
			warn "cannot determine the latest version; keeping the installed one"
		else
			say "binary failed: cannot determine the latest version"
			exit 1
		fi
	}
	trap on_exit EXIT
	trap 'say "failed $step line $LINENO"' ERR
	trap on_signal TERM HUP INT

	step=input
	if [[ ! $ts_key =~ ^[[:graph:]]*$ ]]; then
		say "input failed: TAILSCALE_OAUTH_CLIENT_SECRET holds a space or a control character"
		exit 1
	fi
	say "$step unchanged"

	# Reuse an existing install dir (read from the unit, which must be a plain path) before the default.
	bindir=/var/lib/docker/tailscale-bin
	unit_out=$(systemctl show tailscaled.service -p ExecStart 2>/dev/null) || unit_out=
	unit_dir=
	if [[ $unit_out =~ path=(/[A-Za-z0-9._/-]+)/tailscaled[[:space:]\;] ]]; then unit_dir=${BASH_REMATCH[1]}; fi
	for d in "$unit_dir" "$bindir" /var/lib/cloud/tailscale-bin; do
		if [[ -n $d && -x $d/tailscaled ]]; then
			bindir=$d
			break
		fi
	done
	PATH=$bindir:$PATH
	stamp=$bindir/.last-check

	# Update-only runs read the version before any step that can change the host and stop when nothing is due.
	if [[ -n $update_only ]]; then
		step=version
		read_installed
		if [[ -n $installed ]]; then
			if ((fresh)); then
				say "update skipped: checked recently"
				exit 0
			fi
			check_latest
			prechecked=1
			if ((!checked)); then
				say "update skipped: cannot determine the latest version"
				exit 0
			fi
			if [[ $action == none ]]; then
				{ printf '%(%s)T\n' -1 >"$stamp"; } 2>/dev/null || true
				say "update skipped: already latest"
				exit 0
			fi
		fi
	fi

	# Nothing below changes the host until the node is logged in or a key is there to log it in.
	step=precheck
	if ! is_authed && [[ -z $ts_key ]]; then
		say "precheck failed: TAILSCALE_OAUTH_CLIENT_SECRET is empty and the node is not logged in"
		exit 1
	fi
	# A logged-in node is only touched with tailscale set, which takes no tags; they matter on the first login.
	if ! is_authed && [[ ! $ts_tags =~ $re_tags ]]; then
		say "precheck failed: TAILSCALE_TAGS must be a comma-separated list of tag:name for a login"
		exit 1
	fi
	say "$step unchanged"

	# COS mounts /var noexec: bind the dir onto itself with exec. The mount is repeated by the unit after a reboot.
	step=bindir
	mkdir -p "$bindir"
	chmod 755 "$bindir"
	# The remount runs every time: a mount left by an earlier run may still be noexec.
	if mountpoint -q "$bindir"; then bound=1; else bound=0; fi
	((bound)) || mount --bind "$bindir" "$bindir"
	mount -o remount,bind,exec "$bindir"
	if ((bound)); then say "$step unchanged"; else say "$step changed"; fi

	# An IPv6-only VM cannot reach the IPv4-only download and control hosts without DNS64.
	step=dns64
	metadata_reachable() { fetch -sf -m 3 -H 'Metadata-Flavor: Google' "$mds/instance/id" >/dev/null 2>&1; }
	has_external_ipv4() {
		local v
		v=$(fetch -sf -m 3 -H 'Metadata-Flavor: Google' "$mds/instance/network-interfaces/0/access-configs/0/external-ip" 2>/dev/null) || v=
		[[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
	}
	has_global_ipv6() {
		local v
		v=$(ip -6 addr show scope global 2>/dev/null) || v=
		[[ $v == *inet6* ]]
	}
	# ipv4only.arpa has only A records: a working DNS64 resolver answers with an address in 64:ff9b::/96.
	dns64_working() {
		local v
		v=$(getent ahostsv6 ipv4only.arpa 2>/dev/null) || v=
		[[ $v == *64:ff9b:* ]]
	}
	apply_dns64() {
		local s ns=
		if systemctl is-active --quiet systemd-resolved.service 2>/dev/null; then
			mkdir -p /etc/systemd/resolved.conf.d
			printf '[Resolve]\nDNS=%s\nDomains=~.\nDNSSEC=no\n' "$dns64_servers" >/etc/systemd/resolved.conf.d/99-dns64.conf
			systemctl restart systemd-resolved.service
		else
			for s in $dns64_servers; do ns+="nameserver $s"$'\n'; done
			if [[ -L /etc/resolv.conf ]]; then rm -f /etc/resolv.conf; fi
			printf '%soptions timeout:2 attempts:3\n' "$ns" >/etc/resolv.conf
			chmod 644 /etc/resolv.conf
		fi
		sleep 1 || true
	}
	if metadata_reachable && ! has_external_ipv4 && has_global_ipv6 && ! dns64_working; then
		apply_dns64
		dns64_working || echo "dns64 configured, but IPv4-only names still get no synthesized AAAA record"
		say "$step changed"
	else
		say "$step unchanged"
	fi

	step=binary
	read_installed
	if ((!fresh && !prechecked)); then check_latest; fi
	# The stamp only saves a request, so a failed write is not an error. It is written after a check
	# that ended well, never after a failed fetch or install.
	if [[ $action == none ]]; then
		if ((checked)); then { printf '%(%s)T\n' -1 >"$stamp"; } 2>/dev/null || true; fi
		say "$step unchanged"
	else
		if [[ $action == update ]]; then
			systemctl stop tailscaled.service 2>/dev/null || true
			updating=1
			# mv, not cp: no 45 MB copy. The EXIT trap puts these back when anything below fails.
			for b in tailscaled tailscale; do mv -f "$bindir/$b" "$bindir/$b.bak" 2>/dev/null || true; done
		fi
		dn=${tgz_name%.tgz}
		tgz=$bindir/$tgz_name
		fetch -fsS -m 300 -o "$tgz" "$base/$tgz_name"
		want_sha=$(fetch -fsS -m 20 "$base/$tgz_name.sha256")
		read -r want_sha _ <<<"$want_sha"
		read -r got_sha _ <<<"$(sha256sum "$tgz")"
		if [[ ! $want_sha =~ ^[0-9a-f]{64}$ || $got_sha != "$want_sha" ]]; then
			say "binary failed: sha256 of the download does not match the published one"
			exit 1
		fi
		tar -xzf "$tgz" -C "$bindir" --strip-components=1 "$dn/tailscale" "$dn/tailscaled"
		rm -f "$tgz"
		tgz=
		chmod 755 "$bindir/tailscale" "$bindir/tailscaled"
		if ! tailscale version >/dev/null 2>&1; then
			say "binary failed: the new binary does not run"
			exit 1
		fi
		rm -f "$bindir/tailscaled.bak" "$bindir/tailscale.bak"
		updating=0
		{ printf '%(%s)T\n' -1 >"$stamp"; } 2>/dev/null || true
		say "$step changed"
	fi

	# Exit-node forwarding. IPv6 forwarding makes the kernel ignore router advertisements on interfaces with
	# accept_ra=1, which drops the IPv6 default route, so those interfaces are switched to accept_ra=2 first.
	step=sysctl
	re_dev='[[:space:]]dev[[:space:]]+([^[:space:]]+)'
	iface=
	route_out=$(ip -o route get 8.8.8.8 2>/dev/null) || route_out=
	if [[ $route_out =~ $re_dev ]]; then iface=${BASH_REMATCH[1]}; fi
	if [[ -z $iface ]]; then
		route_out=$(ip -o -6 route get 2001:4860:4860::8888 2>/dev/null) || route_out=
		if [[ $route_out =~ $re_dev ]]; then iface=${BASH_REMATCH[1]}; fi
	fi
	have_conf=
	if [[ -f $sysctl_conf ]]; then have_conf=$(<"$sysctl_conf"); fi
	want_conf=
	for k in default ${iface:+"$iface"}; do
		# 0 is RAs off on purpose and 2 is already fine; only 1 breaks once forwarding is on.
		ra=$(sysctl -n "net.ipv6.conf.$k.accept_ra" 2>/dev/null) || ra=
		if [[ $ra == 1 || $'\n'$have_conf$'\n' == *$'\n'"net.ipv6.conf.$k.accept_ra = 2"$'\n'* ]]; then
			want_conf+="net.ipv6.conf.$k.accept_ra = 2"$'\n'
		fi
	done
	want_conf+="net.ipv4.ip_forward = 1"$'\n'
	if [[ -e /proc/sys/net/ipv6/conf/all/forwarding ]]; then want_conf+="net.ipv6.conf.all.forwarding = 1"$'\n'; fi
	sysctl_changed=0
	if [[ ! -f $sysctl_conf || $have_conf != "${want_conf%$'\n'}" ]]; then
		mkdir -p "${sysctl_conf%/*}"
		printf '%s' "$want_conf" >"$sysctl_conf"
		sysctl_changed=1
	fi
	# Applied in file order: accept_ra before forwarding.
	forwarding=0
	if sysctl -q -p "$sysctl_conf" >/dev/null 2>&1; then forwarding=1; fi
	if ((sysctl_changed)); then say "$step changed"; else say "$step unchanged"; fi

	step=unit
	IFS= read -r -d '' unit_text <<-UNIT || true
		[Unit]
		Description=Tailscale node agent
		Wants=network-pre.target
		After=network-pre.target
		Before=network.target

		[Service]
		Type=notify
		# Re-create the exec bind mount after a reboot (no-op if the dir is already a mount; "-" ignores failure)
		ExecStartPre=-/bin/sh -c 'mountpoint -q $bindir || mount --bind $bindir $bindir; mount -o remount,bind,exec $bindir'
		ExecStartPre=$bindir/tailscaled --cleanup
		ExecStart=$bindir/tailscaled --state=/var/lib/tailscale/tailscaled.state --socket=$sock --port=41641
		ExecStopPost=$bindir/tailscaled --cleanup
		Restart=on-failure
		RestartSec=5
		RuntimeDirectory=tailscale
		RuntimeDirectoryMode=0755
		StateDirectory=tailscale
		StateDirectoryMode=0750
		CacheDirectory=tailscale
		CacheDirectoryMode=0750
		# Keep tailscaled from starving the VM, and the kernel OOM killer from picking it. The budget is the README table.
		Nice=10
		CPUWeight=50
		CPUQuota=20%
		IOWeight=10
		CPUSchedulingPolicy=batch
		MemoryHigh=48M
		MemoryMax=80M
		OOMScoreAdjust=-900
		Environment=GOMAXPROCS=1
		Environment=GOMEMLIMIT=40MiB
		Environment=TS_NO_LOGS_NO_SUPPORT=true

		[Install]
		WantedBy=multi-user.target
	UNIT
	unit_text=${unit_text%$'\n'}
	unit_changed=0
	if [[ ! -f $unit || $(<"$unit") != "$unit_text" ]]; then
		printf '%s\n' "$unit_text" >"$unit"
		systemctl daemon-reload
		unit_changed=1
	fi
	systemctl enable tailscaled.service >/dev/null 2>&1
	restarted=0
	if ((unit_changed)) || [[ $action != none ]] || ! systemctl is-active --quiet tailscaled.service; then
		systemctl restart tailscaled.service
		restarted=1
		for ((i = 0; i < 30; i++)); do
			[[ -S $sock ]] && break
			sleep 0.5 || true
		done
	fi
	if ! systemctl is-active --quiet tailscaled.service; then
		journalctl -u tailscaled.service -n 30 --no-pager 2>&1 | redact || true
		say "unit failed: tailscaled is not running"
		exit 1
	fi
	if ((unit_changed || restarted)); then say "$step changed"; else say "$step unchanged"; fi

	# tailscale up prints a login URL when the key is refused, so its output is redacted into the log only.
	step=auth
	if is_authed; then
		# set changes only these prefs; up would need every non-default flag repeated.
		if tailscale set --advertise-exit-node=true; then
			pass "advertise exit node is on"
		else
			warn "could not set --advertise-exit-node"
		fi
		say "$step unchanged"
	else
		if [[ -z $ts_key ]]; then
			say "auth failed: TAILSCALE_OAUTH_CLIENT_SECRET is empty and the node is not logged in"
			exit 1
		fi
		help_text=$(tailscale up --help 2>&1) || true
		if [[ $help_text != *file:* ]]; then
			say "auth failed: TAILSCALE_OAUTH_CLIENT_SECRET needs file: support in tailscale up"
			exit 1
		fi
		# A persistent VM: an OAuth client secret defaults to an ephemeral, unapproved node.
		ts_attrs=
		[[ $ts_key != tskey-client-* || $ts_key == *\?* ]] || ts_attrs='?ephemeral=false&preauthorized=true'
		keyfile=/run/gcp-vm-tailscale.key.$$
		printf '%s' "$ts_key$ts_attrs" >"$keyfile"
		# --force-reauth: a node left with an expired key ignores --auth-key and waits for an interactive login.
		if up_out=$(tailscale up --auth-key=file:"$keyfile" --hostname="$hostname" --advertise-tags="$ts_tags" --accept-dns=true --accept-routes=true --advertise-exit-node=true --force-reauth --timeout=60s 2>&1); then up_rc=0; else up_rc=$?; fi
		rm -f "$keyfile"
		keyfile=
		if [[ -n $up_out ]]; then redact <<<"$up_out"; fi
		if ((up_rc != 0)); then
			# fd 3 gets a fixed reason class, never the raw output (it can name the tailnet).
			refresh_status
			up_lc=${up_out,,}
			if [[ $up_lc == *"not permitted"* || $up_lc == *"requested tags"* || $up_lc == *"invalid tag"* ]]; then
				say "auth failed: tags refused, the OAuth client must own TAILSCALE_TAGS"
			elif [[ $up_lc == *unauthorized* || $up_lc == *"invalid key"* || $up_lc == *"api key"* || $up_lc == *oauth* || $up_lc == *"key expired"* ]]; then
				say "auth failed: the control plane refused the key or OAuth client"
			elif [[ $up_lc == *tailscaled.sock* || $up_lc == *"local tailscaled"* || $up_lc == *"dial unix"* ]]; then
				say "auth failed: tailscaled stopped answering during tailscale up"
			elif [[ $up_lc == *"no such host"* || $up_lc == *"connection refused"* || $up_lc == *"network is unreachable"* || $up_lc == *"i/o timeout"* || $up_lc == *"dial tcp"* ]]; then
				say "auth failed: control plane unreachable from the VM"
			elif [[ $state == NeedsMachineAuth ]]; then
				say "auth failed: the node waits for device approval in the admin console"
			elif [[ $up_lc == *timeout* ]]; then
				say "auth failed: tailscale up timed out before Running"
			else
				say "auth failed: tailscale up exited non-zero, see /var/log/gcp-vm-tailscale.log on the VM"
			fi
			exit 1
		fi
		say "$step changed"
	fi

	step=protect
	pid=$(systemctl show tailscaled.service -p MainPID --value 2>/dev/null) || pid=
	if [[ $pid =~ ^[1-9][0-9]*$ ]]; then
		cur=
		if [[ -r /proc/$pid/oom_score_adj ]]; then read -r cur </proc/$pid/oom_score_adj || cur=; fi
		if [[ $cur == -900 ]]; then
			say "$step unchanged"
		else
			printf '%s\n' -900 >/proc/$pid/oom_score_adj
			say "$step changed"
		fi
	else
		say "$step skipped"
	fi

	step=health
	# 1. Wait up to 60 s for the backend to reach Running.
	for ((i = 0; i < 30; i++)); do
		refresh_status
		[[ $state == Running ]] && break
		# Logged out and no key to log in with: waiting does not help.
		[[ $state == NeedsLogin && -z $ts_key ]] && break
		sleep 2 || true
	done
	if systemctl is-active --quiet tailscaled.service; then pass "tailscaled.service is active"; else bad "tailscaled.service is not active"; fi
	nrestarts=$(systemctl show tailscaled.service -p NRestarts --value 2>/dev/null) || nrestarts=0
	if [[ $nrestarts =~ ^[0-9]+$ ]] && ((nrestarts > 0)); then
		warn "tailscaled restarted $nrestarts time(s); check journalctl -u tailscaled (possible MemoryMax OOM)"
	else
		pass "no unexpected restarts"
	fi
	if [[ $state == Running ]]; then
		pass "backend state is Running"
	elif [[ $state == NeedsLogin && -z $ts_key ]]; then
		bad "the node is logged out and TAILSCALE_OAUTH_CLIENT_SECRET is empty"
	else
		bad "backend state is ${state:-unknown}, want Running (NeedsLogin with a key means it was invalid, expired or used)"
	fi
	ts_ip=$(tailscale ip -4 2>/dev/null) || ts_ip=
	ts_ip=${ts_ip%%$'\n'*}
	if [[ -n $ts_ip ]]; then pass "tailnet IPv4 is assigned"; else bad "no tailnet IPv4 address assigned"; fi
	# tailscale0 can only exist when /dev/net/tun works.
	if ip link show tailscale0 >/dev/null 2>&1; then pass "tailscale0 interface exists"; else bad "tailscale0 interface is missing (is /dev/net/tun available?)"; fi
	re_health='"Health"[[:space:]]*:[[:space:]]*\[([^]]*)\]'
	if [[ $sj =~ $re_health && -n ${BASH_REMATCH[1]//[[:space:]]/} ]]; then warn "tailscale reports health warnings"; else pass "no health warnings reported"; fi
	memmax=$(systemctl show tailscaled.service -p MemoryMax --value 2>/dev/null) || memmax=
	if [[ -n $memmax && $memmax != infinity ]]; then pass "memory limit is active"; else warn "MemoryMax not applied (cgroup memory controller unavailable?)"; fi
	if ((forwarding)); then pass "IP forwarding is applied"; else bad "the sysctl file did not apply; the exit node cannot route traffic"; fi
	fail_if_bad
	say "$step unchanged"

	# An accepted subnet route that covers the VPC gateway or the metadata server would cut the VM off,
	# because tailscaled's routing table is looked up before the main one.
	step=routes
	sleep 1 || true
	gw=
	gw_out=$(ip -4 route show table main default 2>/dev/null) || gw_out=
	if [[ $gw_out =~ via[[:space:]]+([0-9.]+) ]]; then gw=${BASH_REMATCH[1]}; fi
	captured=
	for addr in 169.254.169.254 ${gw:+"$gw"}; do
		route_out=$(ip -o route get "$addr" 2>/dev/null) || route_out=
		if [[ $route_out == *' dev tailscale0'* ]]; then captured+="$addr "; fi
	done
	if [[ -n $captured ]]; then
		warn "an accepted subnet route captures ${captured% } (VPC gateway or metadata server); turning accept-routes off"
		tailscale set --accept-routes=false || bad "could not turn accept-routes off; the VM may lose its VPC network"
		echo "routes turned off"
		fail_if_bad
		say "$step changed"
	else
		pass "subnet routes accepted; the VPC gateway and metadata server stay on the main route"
		say "$step unchanged"
	fi

	# Up to 3 online peers are pinged and a failure only warns.
	step=peers
	peers=()
	peer_out=$(timeout 20 tailscale status 2>/dev/null) || peer_out=
	skipped_self=0
	while IFS= read -r l; do
		if [[ $l =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)[[:space:]] && $l != *offline* ]]; then
			if ((skipped_self && ${#peers[@]} < 3)); then peers+=("${BASH_REMATCH[1]}"); fi
			skipped_self=1
		fi
	done <<<"$peer_out"
	if ((${#peers[@]} == 0)); then warn "no online tailnet peers visible (none online, or the ACL hides them from the node)"; fi
	for p in "${peers[@]}"; do
		if timeout 20 tailscale ping -c 2 --timeout 5s "$p" >/dev/null 2>&1; then pass "tailscale ping to a peer answered"; else warn "tailscale ping to a peer failed"; fi
	done
	fail_if_bad
	say "$step unchanged"

	# What the control plane registered, for comparison with the admin console. Log only.
	step=identity
	jget() {
		REPLY=
		if [[ $sj =~ $1 ]]; then REPLY=${BASH_REMATCH[1]}; fi
	}
	jget '"CurrentTailnet"[[:space:]]*:[[:space:]]*\{[[:space:]]*"Name"[[:space:]]*:[[:space:]]*"([^"]*)"'
	echo "tailnet: ${REPLY:-unknown}"
	jget '"DNSName"[[:space:]]*:[[:space:]]*"([^"]*)"'
	echo "node name: ${REPLY:-unknown}"
	jget '"HostName"[[:space:]]*:[[:space:]]*"([^"]*)"'
	reg_host=$REPLY
	echo "hostname: ${reg_host:-unknown} (requested $hostname)"
	jget '"Tags"[[:space:]]*:[[:space:]]*(\[[^]]*\])'
	echo "tags: ${REPLY:-none}"
	jget '"Online"[[:space:]]*:[[:space:]]*(true|false)'
	reg_online=$REPLY
	echo "ip: ${ts_ip:-unknown} online: ${reg_online:-unknown}"
	if [[ -n $reg_host && $reg_host != "$hostname" ]]; then
		echo "registered as '$reg_host', not '$hostname': an older node probably holds the name (delete the stale one in the admin console)"
	fi
	if [[ $reg_online == false ]]; then
		say "identity failed: the control plane reports the node offline"
		exit 1
	fi
	say "$step unchanged"

	say "done ok $action"
}
main "$@"
