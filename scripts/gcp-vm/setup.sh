#!/usr/bin/bash
# CI presetup for the VM. Streamed over IAP SSH and run as root:
#   sudo timeout -k 10 840 bash -c "$(cat)" < scripts/gcp-vm/setup.sh
# Plan: specs/001-ci-vm-iap (d), (e), (h). Only comments, main() and the final call sit at the top
# level, so a copy cut by a dropped stream is a syntax error and runs nothing.
# Tool output goes to the VM log. fd 3, the session's stdout, carries only "vm-setup:" lines.
# Each step checks the state first, so a second run prints "unchanged" for every step.
main() {
	umask 077
	# Children inherit fd 9 and keep the lock; a step that starts a long-lived process runs it with 9>&-.
	exec 9>/run/vm-setup.lock || { echo "vm-setup: cannot open lock (run as root)"; exit 1; }
	flock -n 9 || { echo "vm-setup: busy"; exit 75; }
	exec 3>&1 >>/var/log/vm-setup.log 2>&1
	say() { printf 'vm-setup: %s\n' "$*" >&3; }
	step=start
	set -euo pipefail
	set -o errtrace
	trap 'say "failed $step line $LINENO"' ERR
	say start

	step=marker
	local dir=/var/lib/vm-setup version=1
	if [[ -f $dir/version && $(<"$dir/version") == "$version" ]]; then
		say "$step unchanged"
	else
		mkdir -p "$dir"
		printf '%s\n' "$version" >"$dir/version.tmp"
		mv "$dir/version.tmp" "$dir/version"
		say "$step changed"
	fi

	say ok
}
main "$@"
