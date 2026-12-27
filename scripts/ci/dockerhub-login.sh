#!/usr/bin/env bash
# Usage: dockerhub-login.sh IMAGE
# Logs in to Docker Hub as sudtanj with the access token held in the one Bitwarden secret keyed
# DOCKERHUB_TOKEN. bws runs inside IMAGE (the pinned dilu-runner), so GitHub stores only BWS_ACCESS_TOKEN.
set -euo pipefail
: "${BWS_ACCESS_TOKEN:?BWS_ACCESS_TOKEN is not set}"
: "${RUNNER_TEMP:?RUNNER_TEMP is not set}"
: "${GITHUB_ENV:?GITHUB_ENV is not set}"

list=$(docker run --rm --cap-drop ALL --security-opt no-new-privileges -e BWS_ACCESS_TOKEN \
	--entrypoint /usr/local/bin/bws "$1" secret list -o json)

while IFS= read -r v; do
	v=${v//$'\r'/}
	v=${v#"${v%%[![:space:]]*}"} v=${v%"${v##*[![:space:]]}"}
	[[ -n $v ]] && echo "::add-mask::$v"
done < <(jq -r '.[].value // empty' <<<"$list")

if [[ $(jq -r 'length' <<<"$list") != 1 || $(jq -r '.[0].key' <<<"$list") != DOCKERHUB_TOKEN ]]; then
	echo "::error::the Bitwarden project must hold exactly one secret, keyed DOCKERHUB_TOKEN" >&2
	exit 1
fi

token=$(jq -j '.[0].value' <<<"$list")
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
