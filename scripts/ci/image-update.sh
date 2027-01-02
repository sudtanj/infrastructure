#!/usr/bin/bash
# The daily update check (specs/023-opi-honeygain; ACs 033, 035):
#   image-update.sh NAME
# Runs docker-images/NAME/upstream.sh and starts the image build from main when the inputs it resolves differ from
# the label of docker.io/sudtanj/NAME:current, or there is no current. It writes nothing to git. Reads REPO and
# GH_TOKEN. With FAIL_ON_FAILED_BUILD=1 it also exits 1, after the dispatch, when the newest completed build of NAME
# failed (specs/024-opi-packetstream, AC-046). Sourced: defines functions only.
# shellcheck source=scripts/ci/upstream-lib.sh
source "${BASH_SOURCE[0]%/*}/upstream-lib.sh"

io_upstream() { bash "${IMAGES_DIR:-docker-images}/$1/upstream.sh"; }

update_main() {
	local name=$1 env label rc runs="" status conclusion title failed=""
	[[ $name =~ ^[a-z0-9]+([_-][a-z0-9]+)*$ ]] || { up_err "invalid image name" "$name"; return 1; }
	io_upstream "$name"
	rc=$?
	# 3: the resolver found no acceptable upstream version
	((rc != 3)) || { up_note "nothing to build for $name"; return 0; }
	((rc == 0)) || { up_err "could not resolve the inputs of $name"; return 1; }
	env=$(<"${IMAGES_DIR:-docker-images}/$name/versions.env") && [[ -n $env ]] ||
		{ up_err "the resolver of $name wrote no versions.env"; return 1; }

	label=$(io_current_label "$name")
	rc=$?
	((rc == 0 || rc == 4)) || { up_err "could not read current of $name"; return 1; }
	if ((rc == 0)) && [[ $label == "${env//$'\n'/ }" ]]; then
		up_note "current of $name has the upstream inputs already"
		return 0
	fi
	# read before the dispatch, so the new run is not in the history
	if [[ ${FAIL_ON_FAILED_BUILD-} == 1 ]]; then
		runs=$(io_gh_build_runs) || { up_err "could not read the build history of" "$name"; return 1; }
	fi
	io_gh_dispatch docker-images.yml main "image=$name" || { up_err "could not dispatch the build of $name"; return 1; }
	up_note "dispatched the build of $name"
	while read -r status conclusion title; do
		[[ $status == completed && $title == "docker images $name" ]] || continue
		[[ $conclusion != @(failure|timed_out) ]] || failed=1
		break
	done <<<"$runs"
	[[ -z $failed ]] || { up_err "the last completed build failed:" "$name"; return 1; }
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -uo pipefail
	: "${REPO:?REPO is not set}"
	update_main "${1-}"
	exit
fi
