#!/bin/bash
# Entrypoint of the runner image. Modes:
#   register  one-shot, as root: reads the registration token (line 1) and the repository (line 2)
#             from stdin, registers the runner and copies its three credential files into /state.
#   run       (default) the listener as uid 10001, after the egress and metadata probe.
# Nothing arrives as an argument or an environment value; a bad value is never echoed.
set -euo pipefail

re_token='^[A-Za-z0-9_=-]{10,200}$'
re_repo='^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$'
runner_dir=/home/runner

register() {
	local token="" repo="" f
	IFS= read -r token || true
	IFS= read -r repo || true
	[[ $token =~ $re_token ]] || {
		echo "vm-runner-image: bad token format" >&2
		exit 2
	}
	[[ $repo =~ $re_repo && ${repo%%/*} != .. && ${repo##*/} != .. ]] || {
		echo "vm-runner-image: bad repository format" >&2
		exit 2
	}
	cd "$runner_dir"
	rm -f .runner .credentials .credentials_rsaparams
	export ACTIONS_RUNNER_INPUT_TOKEN=$token ACTIONS_RUNNER_INPUT_URL=https://github.com/$repo
	./config.sh --unattended --name gce-e2micro --labels e2micro --work _work --replace --disableupdate >/dev/null 2>&1 || {
		echo "vm-runner-image: registration failed" >&2
		exit 1
	}
	for f in .runner .credentials .credentials_rsaparams; do
		cp "$f" "/state/$f"
		chown 10001:10001 "/state/$f"
		chmod 0400 "/state/$f"
	done
	echo registered
}

run() {
	mkdir -p "$HOME"
	# shellcheck source=probe.sh
	. /opt/gh-runner/probe.sh
	probe || exit 1
	[[ -f /state/.runner ]] || {
		echo "vm-runner-image: not registered" >&2
		exit 78
	}
	exec "$runner_dir/bin/Runner.Listener" run
}

case ${1:-run} in
register) register ;;
run) run ;;
*)
	echo "vm-runner-image: unknown mode" >&2
	exit 2
	;;
esac
