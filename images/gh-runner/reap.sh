#!/bin/bash
# Stops, then kills, every process of the runner's uid except this script, its ancestors (the hook, the
# worker and the listener) and PID 1. Processes that respawn each other are all frozen first (up to 10
# passes over /proc, until no new pid appears), then killed, so none can start another.
# GH_PROC_DIR is a variable only so a test can point it at a fake process tree.
proc=${GH_PROC_DIR:-/proc}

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

declare -A keep=([1]=1) frozen=()
pid=$$
while [[ -n $pid && $pid != 0 ]]; do
	keep[$pid]=1
	pid=$(status_field PPid "$pid") || break
done

for ((pass = 0; pass < 10; pass++)); do
	new=0
	for dir in "$proc"/[0-9]*; do
		pid=${dir##*/}
		[[ -z ${keep[$pid]:-} && -z ${frozen[$pid]:-} && $(status_field Uid "$pid") == "$UID" ]] || continue
		if kill -STOP "$pid" 2>/dev/null; then
			frozen[$pid]=1
			new=1
		fi
	done
	((new)) || break
done
for pid in "${!frozen[@]}"; do kill -9 "$pid" 2>/dev/null || true; done
exit 0
