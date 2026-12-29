#!/usr/bin/bash
# Boot hook for the self-hosted runner VM. The owner pastes this text into the startup-script metadata
# key once; it runs as root on every boot. Plan: specs/002-vm-gh-runner (S5).
# Firewall rules and swap are kernel state lost at reboot, and Docker may restart an unless-stopped
# container before the firewall rules exist (the entrypoint probe fails closed until they do). So this
# script re-applies both and then starts the runner container itself.
# It makes no network call, never creates the swap file or the container, and always exits 0.
# Bump BOOT_REV on every change; runner.sh compares it with the rev in the startup-script journal.
BOOT_REV=7
main() {
	echo "vm-boot: rev $BOOT_REV"
	# tailscaled puts its ts-forward chain, which accepts -o tailscale0, on top of FORWARD again at every start.
	# The mangle table is traversed before any filter chain, so this drop holds in either order. No REJECT there.
	# It goes in before any wait, so a boot on which Docker never answers has it too. IPv6 is best effort.
	local ts_drop="-i docker0 -o tailscale0 -j DROP"
	# shellcheck disable=SC2086
	iptables -w -t mangle -C FORWARD $ts_drop 2>/dev/null || iptables -w -t mangle -I FORWARD $ts_drop || true
	# shellcheck disable=SC2086
	ip6tables -w -t mangle -C FORWARD $ts_drop 2>/dev/null || ip6tables -w -t mangle -I FORWARD $ts_drop || true
	local swapfile=/mnt/stateful_partition/swapfile swappiness=/proc/sys/vm/swappiness wait_tries=60
	# The same rules as runner.sh, in two dedicated chains reached by one jump each.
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
	local i ready=0 rules_ok=0 running
	local -a rows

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

	# no_old_rules: true when the listing shows GHR_FW and GHR_IN absent or empty, so a rebuild flushes nothing.
	no_old_rules() {
		local listing
		listing=$(iptables -w -S 2>/dev/null) || return 1
		[[ $listing != *"-A GHR_"* ]]
	}

	for ((i = 0; i < wait_tries; i++)); do
		if timeout 10 docker version >/dev/null 2>&1 && iptables -w -n -L DOCKER-USER >/dev/null 2>&1; then
			ready=1
			break
		fi
		sleep 2 || true
	done

	if ((!ready)); then
		# Without the chain nothing confines the runner: it is stopped, not left running.
		timeout 45 docker stop gh-runner >/dev/null 2>&1 || true
		echo "vm-boot: DOCKER-USER chain wait timed out"
	elif fw_complete; then
		rules_ok=1
		echo "vm-boot: rules present"
	else
		# A running container is stopped before the set is rebuilt, and started again below. With no old rules,
		# as after a reboot, there is nothing to keep, so a failed stop does not hold back the install.
		runner_down || timeout 45 docker stop gh-runner >/dev/null 2>&1 || true
		if ! runner_down && ! no_old_rules; then
			echo "vm-boot: the container is not confirmed stopped, the rules are left as they are"
		else
			# One rebuild at a time with runner.sh; whoever gets the lock second finds the set complete.
			rules_ok=1
			if exec 8>/run/ghr-fw.lock && flock -w 120 8; then
				if ! fw_complete; then
					for i in GHR_FW GHR_IN; do
						iptables -w -N "$i" 2>/dev/null || true
						iptables -w -F "$i" || rules_ok=0
					done
					for i in "${!rules[@]}"; do
						# shellcheck disable=SC2086
						iptables -w -A "${chains[i]}" ${rules[i]} || rules_ok=0
					done
					for i in DOCKER-USER:GHR_FW INPUT:GHR_IN; do
						if iptables -w -C "${i%%:*}" -j "${i##*:}" 2>/dev/null; then iptables -w -D "${i%%:*}" -j "${i##*:}" || rules_ok=0; fi
						iptables -w -I "${i%%:*}" 1 -j "${i##*:}" || rules_ok=0
					done
				fi
				exec 8>&-
				fw_complete || rules_ok=0
			else
				rules_ok=0
			fi
		fi
		if ((rules_ok)); then echo "vm-boot: rules added"; else echo "vm-boot: rules failed"; fi
	fi

	if [[ ! -f $swapfile ]]; then
		echo "vm-boot: swap absent"
	elif [[ $(swapon --show=NAME --noheadings) == *"$swapfile"* ]]; then
		echo "vm-boot: swap already on"
	elif swapon "$swapfile"; then
		echo "vm-boot: swap on"
	else
		echo "vm-boot: swap failed"
	fi
	printf '20\n' >"$swappiness" || true

	if ((!rules_ok)); then
		if runner_down; then
			echo "vm-boot: container left stopped, the firewall rules are not confirmed"
		else
			echo "vm-boot: container not confirmed stopped, the firewall rules are not confirmed"
		fi
	elif ! running=$(timeout 60 docker inspect --format '{{.State.Running}}' gh-runner 2>/dev/null); then
		echo "vm-boot: container absent"
	elif [[ $running == true ]]; then
		echo "vm-boot: container running"
	elif timeout 60 docker start gh-runner >/dev/null; then
		echo "vm-boot: container started"
	else
		echo "vm-boot: container start failed"
	fi
	exit 0
}
main "$@"
