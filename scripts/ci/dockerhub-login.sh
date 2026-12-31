#!/usr/bin/env bash
# Usage: dockerhub-login.sh IMAGE
# Logs in to Docker Hub as sudtanj with the access token held in the Bitwarden secret keyed
# DOCKERHUB_TOKEN. The machine account may read other secrets; exactly one may have that key.
# bws runs inside IMAGE (the pinned dilu-runner), so GitHub stores only BWS_ACCESS_TOKEN.
set -euo pipefail
: "${BWS_ACCESS_TOKEN:?BWS_ACCESS_TOKEN is not set}"
: "${RUNNER_TEMP:?RUNNER_TEMP is not set}"
: "${GITHUB_ENV:?GITHUB_ENV is not set}"

list=$(docker run --rm --cap-drop ALL --security-opt no-new-privileges -e BWS_ACCESS_TOKEN \
	--entrypoint /usr/local/bin/bws "$1" secret list -o json)
matches=$(jq -c '[.[] | select(.key == "DOCKERHUB_TOKEN")]' <<<"$list")

# Only the value that is used is masked: masking each line of unrelated multi-line secrets would
# blank common text such as braces throughout the log.
while IFS= read -r v; do
	v=${v//$'\r'/}
	v=${v#"${v%%[![:space:]]*}"} v=${v%"${v##*[![:space:]]}"}
	[[ -n $v ]] && echo "::add-mask::$v"
done < <(jq -r '.[].value // empty' <<<"$matches")

if [[ $(jq -r 'length' <<<"$matches") != 1 ]]; then
	echo "::error::the Bitwarden account must read exactly one secret keyed DOCKERHUB_TOKEN" >&2
	exit 1
fi

token=$(jq -j '.[0].value // empty' <<<"$matches")
token=${token//$'\r'/}
token=${token#"${token%%[![:space:]]*}"} token=${token%"${token##*[![:space:]]}"}
if [[ -z $token || $token == *[![:graph:]]* ]]; then
	echo "::error::DOCKERHUB_TOKEN is empty or contains spaces or non-printable characters" >&2
	exit 1
fi

umask 077
cfg=$RUNNER_TEMP/docker-cfg
rm -rf "$cfg"
mkdir "$cfg"
echo "DOCKER_CONFIG=$cfg" >>"$GITHUB_ENV"
printf '%s' "$token" | DOCKER_CONFIG=$cfg docker login docker.io -u sudtanj --password-stdin
