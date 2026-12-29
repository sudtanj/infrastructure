#!/bin/bash
# Sourced by the entrypoint and the job-started hook. Waits for general egress, then requires three
# targets to refuse a connection at once: the metadata server over IPv4 and over IPv6, and port 22 on
# the container's default gateway (the host's sshd), skipped when there is no default route.
# A lost firewall rule makes one of them connect or hang, and the runner or job fails closed.
# RFC 1918 rejection is not probed directly: the boot and run scripts fill both chains first and insert the
# jumps last, so a refused metadata connect implies the RFC 1918 rejects are live. Keep the jumps last in
# the build order of scripts/vm/boot.sh and scripts/vm/runner.sh, or that implication no longer holds.
# Exit status 1 of the connect also covers ENETUNREACH (no route); that is safe, nothing is reachable.

# refused CHECK HOST PORT: 0 when the connect fails with status 1 within 1 second (not a hang, not a connect).
# Otherwise it names CHECK and the status (124 hung, 0 connected), never the address.
refused() {
	local rc=0
	timeout 1 bash -c ": </dev/tcp/$2/$3" 2>/dev/null || rc=$?
	((rc == 1)) && return 0
	echo "vm-runner-image: probe failed: $1 $rc" >&2
	return 1
}

# gateway_ip: the default gateway from /proc/net/route as a dotted address; fails when there is none.
gateway_ip() {
	local d g
	while read -r _ d g _; do
		[[ $d == 00000000 ]] || continue
		printf '%d.%d.%d.%d\n' $((16#${g:6:2})) $((16#${g:4:2})) $((16#${g:2:2})) $((16#${g:0:2}))
		return 0
	done </proc/net/route
	return 1
}

# probe: returns 0 only when github.com resolves and every target above is refused.
probe() {
	local i gw
	for ((i = 0; i < 30; i++)); do
		getent hosts github.com >/dev/null && break
		sleep 1
	done
	if ((i == 30)); then
		echo "vm-runner-image: probe failed: dns" >&2
	elif refused metadata4 169.254.169.254 80 && refused metadata6 fd20:ce::254 80; then
		gw=$(gateway_ip) || return 0
		refused gateway-ssh "$gw" 22 && return 0
	fi
	echo "vm-runner-image: metadata or host reachable, or firewall not ready" >&2
	return 1
}
