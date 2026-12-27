#!/bin/bash
# Wipes what the last job left behind. Called by both hooks. Without an argument it clears the
# workspace, /tmp and HOME. "check-disk" (the job-started hook) also removes every underscore directory
# in the work volume except _temp, which the runner manages, then fails when free space is low.
# The paths are variables only so tests can point them at scratch directories.
set -uo pipefail
work=${GH_CLEAN_WORK:-/home/runner/_work}
tmp=${GH_CLEAN_TMP:-/tmp}
[[ $work == /?* && $tmp == /?* ]] || exit 1
shopt -s dotglob nullglob
rc=0

# free_kb: free space of the work volume in KiB.
free_kb() {
	local -a rows
	local avail
	mapfile -t rows < <(df -Pk "$work")
	read -r _ _ _ avail _ <<<"${rows[1]:-}"
	echo "${avail:-0}"
}

for p in "$work"/* "$tmp"/*; do
	[[ $p == "$work"/_* ]] || rm -rf -- "$p" || rc=1
done
rm -rf -- "$work/_home" && mkdir -p -m 700 "$work/_home" || rc=1

if [[ ${1:-} == check-disk ]]; then
	for p in "$work"/_*; do
		case ${p##*/} in
		_temp | _home) ;;
		*) rm -rf -- "$p" || rc=1 ;;
		esac
	done
	if (($(free_kb) < 2 * 1024 * 1024)); then
		echo "disk low" >&2
		rc=1
	fi
fi
exit "$rc"
