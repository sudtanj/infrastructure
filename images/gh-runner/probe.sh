#!/bin/bash
# Sourced by the entrypoint and the job-started hook. Waits for general egress, then requires the
# metadata server to refuse a connection at once, so a lost firewall rule stops the runner.

# probe: returns 0 only when github.com resolves and 169.254.169.254:80 is refused within 1 second.
probe() {
	local i rc=0
	for ((i = 0; i < 30; i++)); do
		getent hosts github.com >/dev/null && break
		sleep 1
	done
	((i < 30)) || {
		echo "vm-runner-image: metadata reachable or firewall not ready" >&2
		return 1
	}
	timeout 1 bash -c ': </dev/tcp/169.254.169.254/80' 2>/dev/null || rc=$?
	((rc == 1)) || {
		echo "vm-runner-image: metadata reachable or firewall not ready" >&2
		return 1
	}
}
