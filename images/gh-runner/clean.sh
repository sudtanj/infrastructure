#!/bin/bash
# Wipes what a job left behind. Two modes, one per runner hook:
#   clean.sh start   (job-started) empties HOME (_home) and /tmp, then checks free space. It must not touch
#                    _actions, _tool or the workspace: the runner has just created them for this job.
#   clean.sh         (job-completed) removes the workspace and every underscore entry of the work volume
#                    except _temp, which the runner manages, and empties /tmp.
# Only the free-space check can fail the start mode. The paths are variables only so tests can point
# them at scratch directories.
set -uo pipefail
work=${GH_CLEAN_WORK:-/home/runner/_work}
tmp=${GH_CLEAN_TMP:-/tmp}
[[ $work == /?* && $tmp == /?* ]] || exit 1
shopt -s dotglob nullglob

# wipe PATH: removes a tree, first making it writable (a Go module cache is read-only).
wipe() {
	chmod -R u+rwX -- "$1" 2>/dev/null || true
	rm -rf -- "$1" 2>/dev/null || true
}

# free_kb: free space of the work volume in KiB.
free_kb() {
	local -a rows
	local avail
	mapfile -t rows < <(df -Pk "$work")
	read -r _ _ _ avail _ <<<"${rows[1]:-}"
	echo "${avail:-0}"
}

if [[ ${1:-} != start ]]; then
	for p in "$work"/*; do
		[[ ${p##*/} == _temp ]] || wipe "$p"
	done
fi
for p in "$tmp"/*; do wipe "$p"; done
wipe "$work/_home"
mkdir -p -m 700 "$work/_home" 2>/dev/null || true

if [[ ${1:-} == start ]] && (($(free_kb) < 2 * 1024 * 1024)); then
	echo "disk low" >&2
	exit 1
fi
exit 0
