#!/bin/bash
# Runner job-completed hook: wipes the workspace and kills what the job left running. Never fails the job.
# GH_PROC_DIR is a variable only so a test can point it at a fake process tree.
here=${BASH_SOURCE[0]%/*}/..
proc=${GH_PROC_DIR:-/proc}
"$here/clean.sh" || true

# status_field KEY PID: the first value of that line in the process's status file.
status_field() {
	local key=$1 pid=$2 k v
	while read -r k v _; do
		[[ $k == "$key:" ]] && {
			echo "$v"
			return 0
		}
	done 2>/dev/null <"$proc/$pid/status"
	return 1
}

# Keep this script, its ancestors (the worker and listener) and PID 1.
declare -A keep=([1]=1)
pid=$$
while [[ -n $pid && $pid != 0 ]]; do
	keep[$pid]=1
	pid=$(status_field PPid "$pid") || break
done

for dir in "$proc"/[0-9]*; do
	pid=${dir##*/}
	[[ -z ${keep[$pid]:-} && $(status_field Uid "$pid") == "$UID" ]] || continue
	kill -9 "$pid" 2>/dev/null || true
done
exit 0
