#!/bin/bash
# Wipes what a job left behind. Two modes, one per runner hook, and the entrypoint runs the full one:
#   clean.sh start   (job-started) empties HOME (_home), /tmp and _tool, then checks free space. It must not
#                    touch _actions or the workspace: the runner has just created them for this job. Setup
#                    actions download into _tool later, during their steps.
#   clean.sh         (job-completed, container start) removes the workspace and every underscore entry of the
#                    work volume except _temp, which the runner manages, and empties /tmp.
# Exit status: 0 done, 1 free space is low (start mode), 2 something could not be removed (each failure is
# logged to stderr). job-started fails only on 1; job-completed ignores the status.
# The paths are variables only so tests can point them at scratch directories.
set -uo pipefail
work=${GH_CLEAN_WORK:-/home/runner/_work}
tmp=${GH_CLEAN_TMP:-/tmp}
[[ $work == /?* && $tmp == /?* ]] || exit 1
shopt -s dotglob nullglob
failed=0

# wipe PATH: removes a tree, first making it writable (a Go module cache is read-only). A symlink is only
# removed, never followed by the chmod.
wipe() {
	[[ -e $1 || -L $1 ]] || return 0
	[[ -L $1 ]] || chmod -R u+rwX -- "$1" || {
		echo "clean: chmod failed under $1" >&2
		failed=1
	}
	rm -rf -- "$1" || {
		echo "clean: cannot remove $1" >&2
		failed=1
	}
}

# free_kb: free space of the work volume in KiB.
free_kb() {
	local -a rows
	local avail
	mapfile -t rows < <(df -Pk "$work")
	read -r _ _ _ avail _ <<<"${rows[1]:-}"
	echo "${avail:-0}"
}

if [[ ${1:-} == start ]]; then
	wipe "$work/_tool"
else
	for p in "$work"/*; do
		[[ ${p##*/} == _temp ]] || wipe "$p"
	done
fi
for p in "$tmp"/*; do wipe "$p"; done
wipe "$work/_home"
mkdir -p -m 700 "$work/_home" || failed=1

if [[ ${1:-} == start ]] && (($(free_kb) < 2 * 1024 * 1024)); then
	echo "disk low" >&2
	exit 1
fi
exit $((failed ? 2 : 0))
