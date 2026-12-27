#!/bin/bash
# Stops, then kills, every process of the runner's uid except this script, its ancestors (the hook, the
# worker and the listener) and PID 1. Processes that respawn each other are all frozen first (up to 10
# passes over /proc, until no new pid appears), then killed, then /proc is scanned again.
# It fails closed: exit 1 when a process still appears after 10 passes, survives the kill, or /proc cannot
# be listed. "reap.sh kill-listener" also kills the listener on failure, so the container restarts through
# its unless-stopped restart policy (no retry budget) and the entrypoint wipes the work volume. It uses
# only builtins, so it still works when the pids limit is exhausted.
# GH_PROC_DIR and GH_REAP_SELF are variables only so a test can point it at a fake process tree.
proc=${GH_PROC_DIR:-/proc}
self=${GH_REAP_SELF:-$$}
on_fail=${1:-}
declare -A keep=([1]=1) frozen=()
listener=
pausefd=
{ exec {pausefd}<> <(:); } 2>/dev/null || pausefd=

# read_status PID: sets S_UID, S_PPID, S_NAME and S_STATE from the status file; fails when it is unreadable.
read_status() {
	local k v
	S_UID= S_PPID= S_NAME= S_STATE=
	[[ -r $proc/$1/status ]] || return 1
	while read -r k v _; do
		case $k in
		Uid:) S_UID=$v ;;
		PPid:) S_PPID=$v ;;
		Name:) S_NAME=$v ;;
		State:) S_STATE=$v ;;
		esac
	done 2>/dev/null <"$proc/$1/status"
	[[ -n $S_UID ]]
}

fail() {
	echo "reap: $1" >&2
	[[ $on_fail == kill-listener && -n $listener ]] && kill -9 "$listener" 2>/dev/null
	exit 1
}

# scan: fills found[] with the live processes of this uid that are not kept.
scan() {
	local dir pid
	found=()
	for dir in "$proc"/[0-9]*; do
		pid=${dir##*/}
		[[ -z ${keep[$pid]:-} ]] || continue
		read_status "$pid" || continue
		[[ $S_UID == "$UID" && $S_STATE != Z* ]] && found+=("$pid")
	done
}

pid=$self
while [[ -n $pid && $pid != 0 ]]; do
	keep[$pid]=1
	read_status "$pid" || break
	[[ $S_NAME == Runner.Listener ]] && listener=$pid
	pid=$S_PPID
done

entries=("$proc"/[0-9]*)
[[ -e ${entries[0]} ]] || fail "cannot list $proc"

for ((pass = 0; pass < 10; pass++)); do
	new=0
	scan
	for pid in "${found[@]}"; do
		[[ -z ${frozen[$pid]:-} ]] || continue
		if kill -STOP "$pid" 2>/dev/null; then
			frozen[$pid]=1
			new=1
		fi
	done
	((new)) || break
done
((new == 0)) || fail "processes were still appearing after 10 passes"

for pid in "${!frozen[@]}"; do kill -9 "$pid" 2>/dev/null || true; done
for ((try = 0; try < 50; try++)); do
	scan
	((${#found[@]} == 0)) && exit 0
	[[ -z $pausefd ]] || read -r -t 0.1 -u "$pausefd" || true
	for pid in "${found[@]}"; do kill -9 "$pid" 2>/dev/null || true; done
done
fail "processes survived the kill: ${found[*]}"
