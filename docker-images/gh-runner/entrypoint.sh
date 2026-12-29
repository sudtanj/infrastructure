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
	# Not config.sh: it requires libicu, which invariant globalization does not use, and otherwise only runs this.
	# Trace logging is off so that a failure ends with the listener's own message.
	local out
	out=$(ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT= ./bin/Runner.Listener configure --unattended --name gce-e2micro \
		--labels e2micro --work _work --replace --disableupdate 2>&1) || {
		# The CI log is public and the runner repository private: drop the token, repository, URLs and long opaque strings.
		out=${out//"$token"/[redacted]}
		out=${out//"$repo"/[redacted]}
		tail -n 15 <<<"$out" | sed -E 's#https?://[^[:space:]]+#[url]#g; s#[A-Za-z0-9_=-]{20,}#[redacted]#g' >&2
		echo "vm-runner-image: registration failed" >&2
		exit 1
	}
	# Root holds only CAP_CHOWN here: it cannot chmod a file after giving it away, and it cannot overwrite a
	# 0400 file owned by uid 10001. So all three files are staged under temp names (0400, handed over), and
	# only when every one is staged are they renamed into place. A failed staging leaves the old set whole.
	for f in .runner .credentials .credentials_rsaparams; do
		rm -f "/state/$f.new"
	done
	for f in .runner .credentials .credentials_rsaparams; do
		{ cp "$f" "/state/$f.new" && chmod 0400 "/state/$f.new" && chown 10001:10001 "/state/$f.new"; } || {
			rm -f /state/.runner.new /state/.credentials.new /state/.credentials_rsaparams.new
			echo "vm-runner-image: staging the credentials failed" >&2
			exit 1
		}
	done
	for f in .runner .credentials .credentials_rsaparams; do
		mv -f "/state/$f.new" "/state/$f"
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
	# A restart after a killed worker or listener starts from a clean work volume (_temp is kept).
	/opt/gh-runner/clean.sh || true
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
