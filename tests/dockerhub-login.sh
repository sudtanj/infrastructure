#!/usr/bin/bash
# Runs scripts/ci/dockerhub-login.sh with docker, mkdir and rm stubbed as functions. The secret
# selection needs a real jq, which dilu-runner lacks: there this test skips, and tests/repo.sh checks
# the script text.
set -uo pipefail
cd "${0%/*}/.." || exit 1
command -v jq >/dev/null || { echo "skip dockerhub-login: no jq"; exit 0; }

docker() {
	local in=""
	case $1 in
	run) printf '%s\n' "$LIST" ;;
	login)
		IFS= read -r in || true
		echo "argv: $*"
		echo "stdin: $in"
		;;
	esac
}
mkdir() { :; }
rm() { :; }
export -f docker mkdir rm

fail=0
run() { # list
	out=$(LIST=$1 BWS_ACCESS_TOKEN=bws-sentinel RUNNER_TEMP=/nonexistent GITHUB_ENV=/dev/null \
		bash scripts/ci/dockerhub-login.sh image 2>&1)
	rc=$?
}
bad() {
	echo "FAIL $1"
	fail=1
}
hub='{"key":"DOCKERHUB_TOKEN","value":"hub-sentinel"}'
other='{"key":"OTHER","value":"other-sentinel\n{"}'
near='{"key":"DOCKERHUB_TOKEN_OLD","value":"near-sentinel"}'

run "[$other,$hub,$near]"
((rc == 0)) || bad "one match among other secrets: exit $rc"
want=$'::add-mask::hub-sentinel\nargv: login docker.io -u sudtanj --password-stdin\nstdin: hub-sentinel'
[[ $out == "$want" ]] || bad "one match: the output must be the mask line and the login only"

for row in "no match:[$other,$near]" "empty list:[]" "two matches:[$hub,$hub]" \
	'null value:[{"key":"DOCKERHUB_TOKEN","value":null}]' \
	'value with a space:[{"key":"DOCKERHUB_TOKEN","value":"hub sentinel"}]' \
	'not json:sentinel'; do
	run "${row#*:}"
	((rc != 0)) || bad "${row%%:*}: must fail"
	[[ $out != *argv:* ]] || bad "${row%%:*}: must not log in"
	[[ $out != *other-sentinel* && $out != *near-sentinel* && $out != *bws-sentinel* ]] || bad "${row%%:*}: printed an unused value"
done

((fail)) || echo "ok dockerhub-login"
exit "$fail"
