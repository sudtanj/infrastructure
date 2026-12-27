#!/usr/bin/bash
# Daily backstop: a bump that merged with GITHUB_TOKEN starts no push run, so a tag of docker-images/feiyi/tags
# can be missing on Docker Hub. When one is, this dispatches the publish (docker-images.yml, image=feiyi) on main
# unless a run is already active, and goes red when an earlier dispatch in the last 36 hours did not fix it.
# Reads TAGS_FILE. Sourced: defines functions only.
dir=${BASH_SOURCE[0]%/*}
# shellcheck source=scripts/ci/feiyi-pins.sh
source "$dir/feiyi-pins.sh"
# shellcheck source=scripts/ci/feiyi-io.sh
source "$dir/feiyi-io.sh"

# berr and bnotice print a workflow annotation; the optional second argument is upstream text, shown through %q.
berr() {
	local q=""
	(($# > 1)) && printf -v q ' %q' "$2"
	printf '::error::feiyi-backstop: %s%s\n' "$1" "$q"
}
bnotice() {
	local q=""
	(($# > 1)) && printf -v q ' %q' "$2"
	printf '::notice::feiyi-backstop: %s%s\n' "$1" "$q"
}

backstop_main() {
	local tags_file=${TAGS_FILE:-docker-images/feiyi/tags} text="" tag status now since runs line
	local red=0 missing=0 active=0 earlier_dispatch=0 event run_status epoch
	[[ -r $tags_file ]] || { berr "cannot read the tags file" "$tags_file"; return 1; }
	IFS= read -r -d '' text <"$tags_file"
	[[ -n $text ]] || { berr "the tags file is empty"; return 1; }
	check_tags_text feiyi-backstop "$text" || { berr "the tags file is invalid"; return 1; }

	now=$(io_now) || { berr "could not read the clock"; return 1; }
	for tag in "${TAG_LINES[@]}"; do
		[[ $tag != latest ]] || continue
		status=$(io_registry_status "$tag") || status=""
		case $status in
		200) bnotice "present on Docker Hub:" "$tag" ;;
		404) missing=1 ;;
		*)
			berr "Docker Hub answered an unexpected status for $tag:" "$status"
			red=1
			;;
		esac
	done
	((missing)) || return "$red"

	since=$((now - 36 * 3600))
	runs=$(io_gh_runs "$since") || { berr "could not list the recent publish runs"; return 1; }
	while IFS= read -r line; do
		[[ $line =~ ^(workflow_dispatch|push)\ ([a-z_]+)\ ([0-9]{1,12})$ ]] || continue
		event=${BASH_REMATCH[1]} run_status=${BASH_REMATCH[2]} epoch=${BASH_REMATCH[3]}
		((epoch >= since)) || continue
		if [[ $run_status == queued || $run_status == in_progress ]]; then
			active=1
		elif [[ $event == workflow_dispatch && $run_status == completed ]]; then
			earlier_dispatch=1
		fi
	done <<<"$runs"
	if ((active)); then
		bnotice "a tag is missing and a publish run is already active"
		return "$red"
	fi
	if ((earlier_dispatch)); then
		berr "a tag is still missing after the last dispatched publish: read that run"
		red=1
	fi
	io_gh_dispatch docker-images.yml main image=feiyi || { berr "could not dispatch docker-images.yml"; red=1; }
	return "$red"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	set -uo pipefail
	backstop_main "$@"
	exit
fi
