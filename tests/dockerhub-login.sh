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
	run)
		# the token reaches the container through the exported variable (-e NAME), never through argv
		[[ $* == "run --rm --cap-drop ALL --security-opt no-new-privileges -e BWS_ACCESS_TOKEN --entrypoint /usr/local/bin/bws image secret list -o json" &&
			${BWS_ACCESS_TOKEN@a} == *x* && $BWS_ACCESS_TOKEN == bws-sentinel ]] || return 9
		printf '%s\n' "$LIST"
		return "${BWS_RC:-0}"
		;;
	login)
		IFS= read -r in || true
		echo "argv: $*"
		echo "stdin: $in"
		echo "config: ${DOCKER_CONFIG-}"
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

want=$'::add-mask::hub-sentinel\nargv: login docker.io -u sudtanj --password-stdin\nstdin: hub-sentinel\nconfig: /nonexistent/docker-cfg'
run "[$other,$hub,$near]"
((rc == 0)) || bad "one match among other secrets: exit $rc"
[[ $out == "$want" ]] || bad "one match: the output must be the mask line and the login only"

run '[{"key":"DOCKERHUB_TOKEN","value":" hub-sentinel\r\n"}]'
[[ $rc == 0 && $out == "$want" ]] || bad "padded value: the trimmed value must be masked and sent"

BWS_RC=1 run "[$hub]"
((rc != 0)) && [[ $out != *argv:* ]] || bad "bws fails after printing a list: must not log in"

for row in "no match:[$other,$near]" "empty list:[]" "two matches:[$hub,$hub]" \
	'null value:[{"key":"DOCKERHUB_TOKEN","value":null}]' \
	'empty value:[{"key":"DOCKERHUB_TOKEN","value":""}]' \
	'blank value:[{"key":"DOCKERHUB_TOKEN","value":" \r\n"}]' \
	'value with a space:[{"key":"DOCKERHUB_TOKEN","value":"hub sentinel"}]' \
	'value on two lines:[{"key":"DOCKERHUB_TOKEN","value":"hub\nsentinel"}]' \
	'key in another case:[{"key":"dockerhub_token","value":"near-sentinel"}]' \
	'not json:sentinel'; do
	run "${row#*:}"
	((rc != 0)) || bad "${row%%:*}: must fail"
	[[ $out != *argv:* ]] || bad "${row%%:*}: must not log in"
	[[ $out != *other-sentinel* && $out != *near-sentinel* && $out != *bws-sentinel* ]] || bad "${row%%:*}: printed an unused value"
done

((fail)) || echo "ok dockerhub-login"
exit "$fail"
