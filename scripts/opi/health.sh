#!/usr/bin/bash
# Read-only health check of the Orange Pi (specs/021-opi-tailnet-test, plan step 2). The CI job sends this file
# over SSH on stdin of bash -s. Only comments, main() and the final call sit at the top level, so a copy cut by
# a dropped stream is a syntax error and runs nothing; </dev/null keeps every child away from the script.
# It prints one "opi-health: <field> <value>" line per field. The CI log is public, so a value that does not
# match its field pattern, or that could not be read, is printed as "unavailable".
main() {
	set -uo pipefail
	LC_ALL=C

	# emit FIELD VALUE PATTERN
	emit() {
		local v=$2
		[[ -n $v && ${#v} -le 80 && $v =~ $3 ]] || v=unavailable
		printf 'opi-health: %s %s\n' "$1" "$v"
	}

	local v out k n avail="" pct="" total="" free="" run="" all="" state="" cmd
	local -a up=() ids=()

	# never -a or -n: the node name is private
	v=$(uname -s -r -m 2>/dev/null) || v=
	emit kernel "$v" '^Linux [0-9]+\.[0-9]+\.[0-9]+([-+][a-z0-9]{1,16}){0,3}\+? (aarch64|armv[0-9]+l|x86_64)$'

	{ read -r -a up </proc/uptime; } 2>/dev/null
	v=${up[0]-}
	emit uptime "${v%%.*}" '^[0-9]{1,10}$'

	v=
	out=$(df -P -k / 2>/dev/null) || out=
	{ read -r _ && read -r _ _ _ avail pct _; } <<<"$out"
	[[ $avail =~ ^[0-9]{1,15}$ ]] && v="used $pct free $((10#$avail / 1024)) MiB"
	emit disk "$v" '^used [0-9]{1,3}% free [0-9]{1,9} MiB$'

	v=
	{
		while read -r k n _; do
			case $k in
			MemTotal:) total=$n ;;
			MemAvailable:) free=$n ;;
			esac
		done </proc/meminfo
	} 2>/dev/null
	[[ $total =~ ^[0-9]{1,15}$ && $free =~ ^[0-9]{1,15}$ ]] &&
		v="total $((10#$total / 1024)) MiB available $((10#$free / 1024)) MiB"
	emit memory "$v" '^total [0-9]{1,9} MiB available [0-9]{1,9} MiB$'

	# docker ps, not docker info: info can exit 0 with zero counts when the daemon refuses the user
	v=
	if run=$(timeout 10 docker ps -q 2>/dev/null) && all=$(timeout 10 docker ps -aq 2>/dev/null); then
		[[ -z $run ]] || mapfile -t ids <<<"$run"
		v="running ${#ids[@]}"
		ids=()
		[[ -z $all ]] || mapfile -t ids <<<"$all"
		v+=" total ${#ids[@]}"
	fi
	emit containers "$v" '^running [0-9]{1,5} total [0-9]{1,5}$'

	# The client runs on the host or in a container named tailscale. A Running answer wins, else the first one.
	v=
	for cmd in 'tailscale' 'docker exec tailscale tailscale'; do
		# shellcheck disable=SC2086
		out=$(timeout 10 $cmd status --json --peers=false 2>/dev/null) || continue
		[[ $out =~ \"BackendState\"[[:space:]]*:[[:space:]]*\"(NoState|NeedsLogin|NeedsMachineAuth|Stopped|Starting|Running|InUseOtherUser)\" ]] ||
			continue
		state=${BASH_REMATCH[1]}
		# --peers=false leaves Self as the only object with an Online key
		[[ $out =~ \"Online\"[[:space:]]*:[[:space:]]*(true|false) ]] || continue
		k=no
		[[ ${BASH_REMATCH[1]} == true ]] && k=yes
		if [[ -z $v || $state == Running ]]; then v="state $state online $k"; fi
		[[ $state != Running ]] || break
	done
	emit tailscale "$v" '^state (NoState|NeedsLogin|NeedsMachineAuth|Stopped|Starting|Running|InUseOtherUser) online (yes|no)$'
}
main </dev/null
