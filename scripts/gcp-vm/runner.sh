#!/usr/bin/bash
# CI step for the self-hosted GitHub runner. Streamed over IAP SSH and run as root. The CI wrapper reads
# the first two stdin lines into RUNNER_REG_TOKEN (empty when the runner is already online) and
# RUNNER_REPO, then runs the rest of the stream with bash -c.
# Plan: specs/002-vm-gh-runner (S5). Only comments, main() and the final call sit at the top level, so a
# copy cut by a dropped stream is a syntax error and runs nothing.
# Tool output goes to the VM log. fd 3, the session's stdout, carries only "vm-runner:" lines, never the
# token or the repository. Each step checks the state first, so a second run prints "unchanged".
main() {
	umask 077
	# Children inherit fd 9 and keep the lock; a step that starts a long-lived process runs it with 9>&-.
	exec 9>/run/vm-runner.lock || { echo "vm-runner: cannot open lock (run as root)"; exit 1; }
	flock -n 9 || { echo "vm-runner: busy"; exit 75; }
	local token=${RUNNER_REG_TOKEN:-} repo=${RUNNER_REPO:-}
	unset RUNNER_REG_TOKEN RUNNER_REPO
	LC_ALL=C
	local log=/var/log/vm-runner.log
	{ IFS= read -r -N 1048577 _ <"$log"; } 2>/dev/null && : >"$log"
	exec 3>&1 >>/var/log/vm-runner.log 2>&1
	say() { printf 'vm-runner: %s\n' "$*" >&3; }
	# phase: 0 nothing to undo; 1 the old container was stopped; 2 it was renamed to gh-runner-old.
	local step=start phase=0
	set -euo pipefail
	set -o errtrace
	# restore_old puts the old container back, so a failed replacement does not leave the runner down.
	restore_old() {
		case $phase in
		1)
			# The stop may have been followed by a rename the trap saw only half of.
			if ! docker inspect gh-runner >/dev/null 2>&1 && docker inspect gh-runner-old >/dev/null 2>&1; then
				docker rename gh-runner-old gh-runner || true
			fi
			docker start gh-runner || true
			;;
		2)
			docker rm -f gh-runner || true
			docker rename gh-runner-old gh-runner || true
			docker start gh-runner || true
			;;
		*) return 0 ;;
		esac
		phase=0
		say "restored previous container"
	}
	on_err() {
		local line=$1
		restore_old
		say "failed $step line $line"
	}
	on_signal() {
		restore_old
		say "interrupted during $step"
		exit 143
	}
	trap 'on_err $LINENO' ERR
	trap on_signal TERM HUP INT
	say start

	# Values the script is pinned to. Bump CONFIG_REV whenever a container flag changes.
	# Memory caps: 640 + 160 + 80 = 880 MB of caps on a 1 GB VM (feiyi 640m, this runner 160m, tailscaled 80M).
	local image="ghcr.io/sudtanj/gh-runner@sha256:bd41e87bc94edb93991d1bdf612530c629fbf393d0ce7696272d465f9604dd27"
	local CONFIG_REV=7 BOOT_REV_EXPECTED=8
	# The host's resolver is MagicDNS (tailscale --accept-dns), which Docker would copy into each container and
	# which the tailscale0 drop cuts off. The GCP metadata resolver is the one address the firewall lets DNS reach.
	# --dns-search . keeps the host's search domains, the tailnet name among them, out of job containers.
	local -a dns=(--dns 169.254.169.254 --dns-search .)
	local name=gh-runner state_vol=gh-runner-state work_vol=gh-runner-work
	local swapfile=/mnt/stateful_partition/swapfile stateful=/mnt/stateful_partition swap_mib=2048
	# The rules live in two dedicated chains, each reached by one jump at the top of its parent chain, so
	# the order is checked with one line and a repair never leaves a half-applied set in front of traffic.
	# TCP gets a reset first: on this host the default ICMP refusal never reaches the container, which then hangs.
	local -a chains=(GHR_FW GHR_FW GHR_FW GHR_FW GHR_FW GHR_FW GHR_FW GHR_FW GHR_FW GHR_FW GHR_FW GHR_FW GHR_IN GHR_IN)
	local -a rules=(
		"-i docker0 -d 169.254.169.254 -p udp --dport 53 -j ACCEPT"
		"-i docker0 -d 169.254.169.254 -p tcp --dport 53 -j ACCEPT"
		"-i docker0 -d 169.254.169.254 -p tcp -j REJECT --reject-with tcp-reset"
		"-i docker0 -d 169.254.169.254 -j REJECT"
		"-i docker0 -d 10.0.0.0/8 -p tcp -j REJECT --reject-with tcp-reset"
		"-i docker0 -d 10.0.0.0/8 -j REJECT"
		"-i docker0 -d 172.16.0.0/12 -p tcp -j REJECT --reject-with tcp-reset"
		"-i docker0 -d 172.16.0.0/12 -j REJECT"
		"-i docker0 -d 192.168.0.0/16 -p tcp -j REJECT --reject-with tcp-reset"
		"-i docker0 -d 192.168.0.0/16 -j REJECT"
		"-i docker0 -d 100.64.0.0/10 -p tcp -j REJECT --reject-with tcp-reset"
		"-i docker0 -d 100.64.0.0/10 -j REJECT"
		"-i docker0 -p tcp -m conntrack --ctstate NEW -j REJECT --reject-with tcp-reset"
		"-i docker0 -m conntrack --ctstate NEW -j REJECT"
	)
	# tailscaled puts its ts-forward chain, which accepts -o tailscale0, on top of FORWARD again at every start.
	# The mangle table is traversed before any filter chain, so this drop holds in either order. No REJECT there.
	local ts_drop="-i docker0 -o tailscale0 -j DROP"
	local i out avail rows changed peak swap_peak oom have

	# free_kb: free space of the stateful partition in KiB.
	free_kb() {
		mapfile -t rows < <(df -Pk "$stateful")
		read -r _ _ _ avail _ <<<"${rows[1]:-}"
		echo "${avail:-0}"
	}
	# wait_idle: waits up to 240 s for the runner to have no job, else exits 75 without touching it.
	# A container that runs but whose process list cannot be read does not count as idle.
	wait_idle() {
		local state top
		for ((i = 0; i < 48; i++)); do
			state=$(timeout 60 docker inspect --format '{{.State.Running}} {{.State.Restarting}}' "$name" 2>/dev/null) || return 0
			# A crash loop has no job, and docker top fails on it.
			[[ $state == true* && $state != *" true" ]] || return 0
			if top=$(timeout 60 docker top "$name" 2>/dev/null) && [[ $top != *Runner.Worker* ]]; then return 0; fi
			sleep 5 || true
		done
		say "busy running a job"
		exit 75
	}
	step=docker
	command -v docker >/dev/null || { echo "vm-runner: docker missing" >&3; exit 1; }
	for ((i = 0; i < 30; i++)); do
		docker version --format '{{.Server.Version}}' >/dev/null 2>&1 && break
		sleep 2 || true
	done
	((i < 30)) || { echo "vm-runner: docker not answering" >&3; exit 1; }
	say "$step unchanged"

	step=input
	[[ -z $token || $token =~ ^[A-Za-z0-9_=-]{10,200}$ ]] || { say "bad token format"; exit 2; }
	if [[ -n $token ]]; then
		[[ $repo =~ ^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$ && ${repo%%/*} != .. && ${repo##*/} != .. ]] ||
			{ say "bad repository format"; exit 2; }
	fi
	say "$step unchanged"

	# A run killed between the rename and the removal leaves only gh-runner-old: put it back first.
	step=recover
	if timeout 60 docker inspect gh-runner-old >/dev/null 2>&1; then
		if ! timeout 60 docker inspect "$name" >/dev/null 2>&1; then
			timeout 60 docker rename gh-runner-old "$name"
			say "$step changed"
		elif [[ $(timeout 60 docker inspect --format '{{.State.Running}}' "$name" 2>/dev/null) == true ]]; then
			timeout 60 docker rm -f gh-runner-old >/dev/null
			say "$step changed"
		fi
	fi

	# swap_on FILE: true when FILE is one whole line of the active swap areas.
	swap_on() {
		local line
		while IFS= read -r line; do [[ $line == "$1" ]] && return 0; done < <(swapon --show=NAME --noheadings)
		return 1
	}
	# swap_idle_enough: the swap in use is under half of MemAvailable, so turning swap off cannot
	# push the host into an OOM kill. An unreadable /proc/meminfo counts as not enough.
	swap_idle_enough() {
		local key val total=0 free=0 avail=0
		while read -r key val _; do
			case $key in
			SwapTotal:) total=$val ;;
			SwapFree:) free=$val ;;
			MemAvailable:) avail=$val ;;
			esac
		done </proc/meminfo
		((total - free < avail / 2))
	}
	# new_swap HOW FILE: builds, formats and activates FILE with fallocate or dd. It runs in a
	# condition, where set -e is off, so every step must return on failure: a truncated file is never
	# formatted or activated. FILE must not be an active swap area.
	new_swap() {
		rm -f "$2"
		if [[ $1 == dd ]]; then
			timeout 300 dd if=/dev/zero of="$2" bs=1M count="$swap_mib" || return 1
		else
			fallocate -l "${swap_mib}M" "$2" || return 1
		fi
		chmod 600 "$2" && mkswap "$2" && swapon "$2"
	}

	# The new file is built and activated at $swapfile.new first, so the old one is only switched off
	# once the new one works. After the move the kernel still lists it under the .new name until the
	# next boot, where boot.sh activates $swapfile. A listed .new is never unlinked: it is moved into
	# place when it has the target size, else the resize waits for the next boot. When the old file
	# cannot be switched off, the new one is switched off and removed if that works, else both stay
	# active and the next run finishes the move.
	step=swap
	local swap_new=$swapfile.new old=0 newact=0 want=$((swap_mib * 1048576))
	swap_on "$swapfile" && old=1
	swap_on "$swap_new" && newact=1
	have=0
	if ((old || newact)); then have=$(stat -c %s "$swapfile" 2>/dev/null) || have=0; fi
	if ((have == want)); then
		say "$step unchanged"
	elif ((newact)) && [[ $(stat -c %s "$swap_new" 2>/dev/null) != "$want" ]]; then
		say "$step resize skipped"
	elif ((!newact)) && (($(free_kb) < 6 * 1024 * 1024)); then
		say "$step skipped (low disk)"
	elif ((!newact)) && ! { new_swap fallocate "$swap_new" || new_swap dd "$swap_new"; }; then
		rm -f "$swap_new"
		if ((old)); then say "$step resize skipped"; else say "$step skipped (kernel refused the swap file)"; fi
	elif ((old)) && ! { swap_idle_enough && timeout 120 swapoff "$swapfile"; }; then
		if swap_idle_enough && timeout 120 swapoff "$swap_new"; then rm -f "$swap_new"; fi
		say "$step resize skipped"
	elif mv "$swap_new" "$swapfile"; then
		say "$step changed"
	else
		say "$step resize skipped"
	fi

	step=sysctl
	if [[ -r /proc/sys/vm/swappiness && $(</proc/sys/vm/swappiness) == 20 ]]; then
		say "$step unchanged"
	else
		printf '20\n' >/proc/sys/vm/swappiness
		say "$step changed"
	fi

	# runner_down: true only when docker answers that the runner container is stopped or does not exist.
	runner_down() {
		local state
		state=$(timeout 60 docker ps -a --filter name='^/gh-runner$' --format '{{.State}}' 2>/dev/null) || return 1
		[[ -z $state || $state == created || $state == exited || $state == dead ]]
	}

	# fw_complete: every rule is in its chain, and each chain is the first rule of its parent chain.
	fw_complete() {
		local j
		for i in "${!rules[@]}"; do
			# shellcheck disable=SC2086
			iptables -w -C "${chains[i]}" ${rules[i]} 2>/dev/null || return 1
		done
		# shellcheck disable=SC2086
		iptables -w -t mangle -C FORWARD $ts_drop 2>/dev/null || return 1
		for j in DOCKER-USER:GHR_FW INPUT:GHR_IN; do
			mapfile -t rows < <(iptables -w -S "${j%%:*}" 2>/dev/null)
			[[ ${rows[1]:-} == "-A ${j%%:*} -j ${j##*:}" ]] || return 1
		done
	}

	# stop_exposed LINE: stops the runner when nothing confines it, even mid-job, says so if that fails, and fails.
	stop_exposed() {
		timeout 45 docker stop "$name" >/dev/null 2>&1 || true
		runner_down || say "firewall: the runner container is not confirmed stopped"
		say "$1"
		exit 1
	}

	step=firewall
	if ! iptables -w -n -L DOCKER-USER >/dev/null 2>&1; then
		stop_exposed "firewall: no DOCKER-USER chain"
	fi
	# The IPv6 twin of the drop, best effort: the container has no IPv6 address, which the isolation step checks.
	# shellcheck disable=SC2086
	ip6tables -w -t mangle -C FORWARD $ts_drop 2>/dev/null || ip6tables -w -t mangle -I FORWARD $ts_drop || true
	if fw_complete; then
		say "$step unchanged"
	else
		# The drop only adds a restriction, so it goes in at once, even while the runner is busy. When it was all
		# that was missing, the runner is left alone.
		# shellcheck disable=SC2086
		iptables -w -t mangle -C FORWARD $ts_drop 2>/dev/null || iptables -w -t mangle -I FORWARD $ts_drop || true
		# shellcheck disable=SC2086
		iptables -w -t mangle -C FORWARD $ts_drop 2>/dev/null || stop_exposed "firewall: the tailscale drop could not be added"
		if ! fw_complete; then
			# No traffic from the runner while its rules are rebuilt: the container is stopped first and the
			# container step starts it again once the set is complete.
			if ! runner_down; then
				wait_idle
				timeout 45 docker stop "$name" >/dev/null 2>&1 || true
				runner_down || { say "firewall: the runner container is not confirmed stopped, the rules are left as they are"; exit 1; }
			fi
			# One rebuild at a time with boot.sh; whoever gets the lock second finds the set complete.
			exec 8>/run/ghr-fw.lock
			flock -w 120 8 || { say "firewall: lock busy"; exit 1; }
			if ! fw_complete; then
				for i in GHR_FW GHR_IN; do
					iptables -w -N "$i" 2>/dev/null || true
					iptables -w -F "$i"
				done
				for i in "${!rules[@]}"; do
					# shellcheck disable=SC2086
					iptables -w -A "${chains[i]}" ${rules[i]}
				done
				for i in DOCKER-USER:GHR_FW INPUT:GHR_IN; do
					if iptables -w -C "${i%%:*}" -j "${i##*:}" 2>/dev/null; then iptables -w -D "${i%%:*}" -j "${i##*:}"; fi
					iptables -w -I "${i%%:*}" 1 -j "${i##*:}"
				done
			fi
			exec 8>&-
			fw_complete || stop_exposed "firewall: the rules are not in place after the repair"
		fi
		say "$step changed"
	fi

	step=boot
	local boot_rev="" line
	mapfile -t rows < <(journalctl -u google-startup-scripts.service -n 300 --no-pager)
	for line in "${rows[@]}"; do
		[[ $line =~ vm-boot:\ rev\ ([0-9]+) ]] && boot_rev=${BASH_REMATCH[1]}
	done
	if [[ -z $boot_rev ]]; then
		say "boot rev unknown"
	elif [[ $boot_rev != "$BOOT_REV_EXPECTED" ]]; then
		say "boot rev $boot_rev expected $BOOT_REV_EXPECTED"
	else
		say "$step unchanged"
	fi

	step=journal
	out=$(journalctl --vacuum-size=64M 2>&1)
	if [[ $out == *'freed 0B'* ]]; then say "$step unchanged"; else say "$step changed"; fi

	step=image
	if timeout 60 docker image inspect "$image" >/dev/null 2>&1; then
		say "$step unchanged"
	else
		out=$(timeout 420 docker pull "$image" 2>&1) || {
			if [[ $out == *unauthorized* || $out == *denied* ]]; then
				say "image pull refused (the package must be public)"
			else
				say "image pull failed"
			fi
			exit 1
		}
		say "$step changed"
	fi

	step=volumes
	changed=0
	for i in "$state_vol" "$work_vol"; do
		timeout 60 docker volume inspect "$i" >/dev/null 2>&1 || { timeout 60 docker volume create "$i" >/dev/null; changed=1; }
	done
	if ((changed)); then say "$step changed"; else say "$step unchanged"; fi

	step=register
	local exists=0 running=false
	running=$(timeout 60 docker inspect --format '{{.State.Running}}' "$name" 2>/dev/null) && exists=1
	if [[ -z $token ]]; then
		timeout 60 docker run --rm "${dns[@]}" --entrypoint test -v "$state_vol:/state:ro" "$image" -f /state/.runner >/dev/null 2>&1 ||
			{ say "not registered and no token"; exit 1; }
		say "$step unchanged"
	else
		if ((exists)) && [[ $running == true ]]; then
			wait_idle
			phase=1
			timeout 45 docker stop "$name" >/dev/null
		fi
		# The pinned image runs config.sh, which exits unless ldconfig output names libicu. The image has none and
		# needs none (invariant globalization); ldconfig's "Can't stat /no-libicu" line passes that check.
		# Drop LD_LIBRARY_PATH when the pin moves to an image that calls Runner.Listener directly.
		local rc=0
		out=$(printf '%s\n%s\n' "$token" "$repo" |
			timeout 60 docker run --rm -i "${dns[@]}" --user 0 -e RUNNER_ALLOW_RUNASROOT=1 -e LD_LIBRARY_PATH=/no-libicu \
				--cap-drop ALL --cap-add CHOWN --security-opt no-new-privileges --memory 256m --pids-limit 128 \
				-v "$state_vol:/state" "$image" register 2>&1) || rc=$?
		if ((rc)); then
			restore_old
			out=${out//"$token"/[redacted]}
			out=${out//"$repo"/[redacted]}
			mapfile -t rows <<<"$out"
			for ((i = ${#rows[@]} > 15 ? ${#rows[@]} - 15 : 0; i < ${#rows[@]}; i++)); do
				say "register: ${rows[i]:0:200}"
			done
			say "registration failed (exit $rc)"
			exit 1
		fi
		say "$step changed"
	fi
	token=""

	step=container
	local cur_image="" cur_label="" cur_policy=""
	if ((exists)); then
		running=$(timeout 60 docker inspect --format '{{.State.Running}}' "$name")
		cur_image=$(timeout 60 docker inspect --format '{{.Config.Image}}' "$name")
		cur_label=$(timeout 60 docker inspect --format '{{index .Config.Labels "io.gh-runner.rev"}}' "$name")
		cur_policy=$(timeout 60 docker inspect --format '{{.HostConfig.RestartPolicy.Name}} {{.HostConfig.RestartPolicy.MaximumRetryCount}}' "$name")
	fi
	changed=1
	if ((exists)) && [[ $cur_image == "$image" && $cur_label == "$CONFIG_REV" && $cur_policy == "unless-stopped 0" ]]; then
		if [[ $running == true ]]; then
			changed=0
		else
			timeout 60 docker start "$name" >/dev/null
		fi
	else
		if ((exists)); then
			wait_idle
			if timeout 60 docker inspect gh-runner-old >/dev/null 2>&1; then timeout 60 docker rm -f gh-runner-old >/dev/null; fi
			phase=1
			timeout 45 docker stop "$name" >/dev/null
			timeout 60 docker rename "$name" gh-runner-old
			phase=2
		fi
		timeout 60 docker run -d --name "$name" "${dns[@]}" --init --restart unless-stopped --memory 160m --memory-swap 512m \
			--cpus 1 --cpu-shares 128 --oom-score-adj 1000 --pids-limit 512 --ulimit nofile=8192:8192 --cap-drop ALL --security-opt no-new-privileges \
			--ipc private --read-only --tmpfs /tmp:rw,exec,nosuid,size=32m \
			--tmpfs /home/runner/_diag:rw,nosuid,size=16m,uid=10001 -e HOME=/home/runner/_work/_home \
			--stop-timeout 30 --log-driver local --log-opt max-size=10m --log-opt max-file=3 \
			-v "$state_vol:/state:ro" -v "$work_vol:/home/runner/_work" --label "io.gh-runner.rev=$CONFIG_REV" \
			"$image" >/dev/null 9>&-
	fi
	if ((changed)); then say "$step changed"; else say "$step unchanged"; fi

	# A container that fails a check below is rolled back to the old one, or stopped when there is none.
	fail_container() {
		if ((phase == 2)); then restore_old; else timeout 45 docker stop "$name" >/dev/null || true; fi
	}

	# rule_packets CHAIN N: the packet count of the Nth rule of CHAIN, or nothing when it cannot be read.
	rule_packets() {
		local -a listing
		local packets=""
		mapfile -t listing < <(timeout 10 iptables -w -n -v -x -L "$1" 2>/dev/null || true)
		read -r packets _ <<<"${listing[$2 + 1]:-}" || true
		[[ ! $packets =~ ^[0-9]+$ ]] || echo "$packets"
	}

	# output_policy: the policy of the OUTPUT chain, which every refusal leaves through, and how many packets reached it.
	output_policy() {
		local -a listing
		mapfile -t listing < <(timeout 10 iptables -w -n -v -x -L OUTPUT 2>/dev/null || true)
		if [[ ${listing[0]:-} =~ ^Chain\ OUTPUT\ \(policy\ (ACCEPT|DROP)\ ([0-9]+)\ packets ]]; then
			echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
		fi
	}

	# diagnose_probe: the pinned image's probe does not name the check that failed, so the same checks run
	# one by one in a throwaway container with the runner's bridge, user and caps. Only a check name, an exit
	# status (124 hung, 0 connected) and the growth of two reject counters are printed. The counters tell
	# a refusal that was sent and lost from a connect that never reached the rule.
	diagnose_probe() {
		local script line rc=0 failed=0 meta_before host_before meta_after host_after out_before out_after
		script='
			. /opt/gh-runner/probe.sh
			check() {
				rc=0
				timeout 1 bash -c ": </dev/tcp/$2/$3" 2>/dev/null || rc=$?
				((rc == 1)) || echo "$1 $rc"
			}
			rc=0
			timeout 10 getent hosts github.com >/dev/null || rc=$?
			((rc == 0)) || echo "dns $rc"
			check metadata4 169.254.169.254 80
			check metadata6 fd20:ce::254 80
			if gw=$(gateway_ip); then check gateway-ssh "$gw" 22; fi
			echo done'
		# The restarting container would add to the counters.
		timeout 45 docker stop "$name" >/dev/null 2>&1 || true
		timeout 10 docker rm -f gh-runner-diag >/dev/null 2>&1 || true
		meta_before=$(rule_packets GHR_FW 3)
		host_before=$(rule_packets GHR_IN 1)
		out_before=$(output_policy)
		out=$(timeout -k 5 40 docker run --rm --name gh-runner-diag "${dns[@]}" --init --memory 160m --pids-limit 64 --cap-drop ALL \
			--security-opt no-new-privileges --ipc private --read-only --entrypoint bash "$image" -c "$script") || rc=$?
		meta_after=$(rule_packets GHR_FW 3)
		host_after=$(rule_packets GHR_IN 1)
		out_after=$(output_policy)
		# A client killed by the timeout leaves its container behind.
		timeout 10 docker rm -f gh-runner-diag >/dev/null 2>&1 || true
		mapfile -t rows <<<"$out"
		for line in "${rows[@]}"; do
			if [[ $line =~ ^(dns|metadata4|metadata6|gateway-ssh)\ [0-9]{1,3}$ ]]; then
				say "probe check failed: $line"
				failed=1
			fi
		done
		if [[ ${rows[-1]} != done ]]; then
			say "probe check unreadable (exit $rc)"
		elif ((!failed)); then
			say "probe checks all passed"
		fi
		if [[ -n $meta_before && -n $meta_after && -n $host_before && -n $host_after ]]; then
			say "probe reject packets: metadata $((meta_after - meta_before)), host $((host_after - host_before))"
		fi
		if [[ -n $out_before && -n $out_after ]]; then
			say "output policy ${out_after% *}, packets that reached it $((${out_after#* } - ${out_before#* }))"
		fi
	}

	# report_container: the state of a container that failed a check, and which known messages its last log
	# lines hold. The CI log is public and the listener traces the repository, job names and addresses, so
	# only the matched text below is printed, never a log line.
	report_container() {
		local line known
		local -a phrases=(
			"vm-runner-image: metadata or host reachable, or firewall not ready"
			"vm-runner-image: probe failed: dns"
			"vm-runner-image: probe failed: metadata4 124"
			"vm-runner-image: probe failed: metadata4 0"
			"vm-runner-image: probe failed: metadata6 124"
			"vm-runner-image: probe failed: metadata6 0"
			"vm-runner-image: probe failed: gateway-ssh 124"
			"vm-runner-image: probe failed: gateway-ssh 0"
			"vm-runner-image: not registered"
			"vm-runner-image: unknown mode"
			"Connected to GitHub"
			"Listening for Jobs"
			"Runner listener exit"
			"Runner connect error"
			"A session for this runner already exists"
			"registration has been deleted"
			"Not configured"
			"Unhandled exception"
			"An error occurred"
			"Access to the path"
			"Read-only file system"
			"No space left on device"
			"Out of memory"
		)
		line=$(timeout 10 docker inspect --format '{{.State.Status}}, exit {{.State.ExitCode}}, oom {{.State.OOMKilled}}, restarts {{.RestartCount}}' "$name" 2>/dev/null) || line=unreadable
		say "container state: $line"
		# || true: errtrace runs the ERR trap, and its rollback, inside the substitution.
		mapfile -t rows < <(timeout 10 docker logs --tail 40 "$name" 2>&1 || true)
		for line in "${rows[@]}"; do
			for known in "${phrases[@]}"; do
				[[ $line != *"$known"* ]] || say "log: $known"
			done
		done
		# Late in the 900 s budget, roll back first and skip the diagnosis.
		if ((SECONDS < 700)); then diagnose_probe; fi
	}

	step=isolation
	# The entrypoint probes and cleans before it starts the listener, and a container that goes down kills an
	# exec without a word. A wait that runs out still checks, and a failure then reports the state.
	# The bound is wall time: a slow daemon must not use up the step's outer timeout with no check made.
	local wait_end=$((SECONDS + 90))
	while ((SECONDS < wait_end)); do
		out=$(timeout 10 docker top "$name" 2>/dev/null) && [[ $out == *Runner.Listener* ]] && break
		sleep 2 || true
	done
	# Runs as the container user. Prints the failing check and exits 1.
	local checks='
		fail() { echo "$1"; exit 1; }
		[[ $(id -u) != 0 ]] || fail "user is root"
		[[ ! -e /var/run/docker.sock ]] || fail "docker socket present"
		rc=0
		timeout 2 bash -c ": </dev/tcp/169.254.169.254/80" 2>/dev/null || rc=$?
		((rc == 1)) || fail "metadata server not refused at once"
		getent hosts github.com >/dev/null || fail "dns not resolving"
		while read -r addr _; do
			[[ $addr == fe80* || $addr == 00000000000000000000000000000001 ]] || fail "global ipv6 address"
		done </proc/net/if_inet6
		timeout 2 bash -c ": </dev/tcp/fd20:ce::254/80" 2>/dev/null && fail "ipv6 metadata address connects"
		exit 0
	'
	rc=0
	out=$(timeout 60 docker exec "$name" bash -c "$checks" 2>&1) || rc=$?
	if ((rc)); then
		say "isolation failed (exit $rc): ${out:-no output}"
		report_container
		fail_container
		exit 1
	fi
	say "$step unchanged"

	step=health
	if ((changed)); then sleep 20 || true; fi
	if ! timeout 60 docker top "$name" >/dev/null 2>&1; then
		out=$(timeout 10 docker logs --tail 20 "$name" 2>&1 || true)
		case $out in
		*metadata*) say "container not running (metadata)" ;;
		*nauthorized* | *401* | *403*) say "container not running (auth)" ;;
		*) say "container not running (other)" ;;
		esac
		report_container
		fail_container
		exit 1
	fi
	say "$step unchanged"

	peak=$(timeout 10 docker exec "$name" cat /sys/fs/cgroup/memory.peak 2>/dev/null) || peak=
	swap_peak=$(timeout 10 docker exec "$name" cat /sys/fs/cgroup/memory.swap.peak 2>/dev/null) || swap_peak=
	oom=$(timeout 10 docker exec "$name" sed -n 's/^oom_kill //p' /sys/fs/cgroup/memory.events 2>/dev/null) || oom=
	[[ $peak =~ ^[0-9]+$ ]] && peak="$((peak / 1048576)) MiB" || peak=unknown
	[[ $swap_peak =~ ^[0-9]+$ ]] && swap_peak="$((swap_peak / 1048576)) MiB" || swap_peak=unknown
	[[ $oom =~ ^[0-9]+$ ]] || oom=unknown
	say "mem peak $peak, swap peak $swap_peak, oom_kill $oom"

	# The old container stays until both checks pass.
	if ((phase == 2)); then timeout 60 docker rm gh-runner-old >/dev/null; fi
	phase=0

	step=prune
	out=$(timeout 60 docker image prune -a -f --filter label=io.gh-runner.image=true 2>&1)
	if [[ -z $out || $out == *'reclaimed space: 0B'* ]]; then say "$step unchanged"; else say "$step changed"; fi

	step=df
	say "df $(($(free_kb) / 1024 / 1024)) GiB free"

	say ok
}
main "$@"
