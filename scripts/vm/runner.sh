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
	local step=start replacing=0
	set -euo pipefail
	set -o errtrace
	# A failed replacement puts the old container back, so the runner is not left stopped.
	on_err() {
		local line=$1
		if ((replacing)); then
			replacing=0
			docker rm -f gh-runner || true
			docker rename gh-runner-old gh-runner || true
			docker start gh-runner || true
			say "restored previous container"
		fi
		say "failed $step line $line"
	}
	trap 'on_err $LINENO' ERR
	say start

	# Values the script is pinned to. Bump CONFIG_REV whenever a container flag changes.
	# The digest below is a placeholder: it is replaced by the first published digest (task T012).
	local image="ghcr.io/sudtanj/gh-runner@sha256:0000000000000000000000000000000000000000000000000000000000000000"
	local CONFIG_REV=1 BOOT_REV_EXPECTED=1
	local name=gh-runner state_vol=gh-runner-state work_vol=gh-runner-work
	local swapfile=/mnt/stateful_partition/swapfile stateful=/mnt/stateful_partition
	local -a chains=(DOCKER-USER DOCKER-USER DOCKER-USER DOCKER-USER DOCKER-USER DOCKER-USER INPUT)
	local -a rules=(
		"-i docker0 -d 169.254.169.254 -p udp --dport 53 -j ACCEPT"
		"-i docker0 -d 169.254.169.254 -p tcp --dport 53 -j ACCEPT"
		"-i docker0 -d 169.254.169.254 -j REJECT"
		"-i docker0 -d 10.0.0.0/8 -j REJECT"
		"-i docker0 -d 172.16.0.0/12 -j REJECT"
		"-i docker0 -d 192.168.0.0/16 -j REJECT"
		"-i docker0 -m conntrack --ctstate NEW -j REJECT"
	)
	local i out avail rows changed

	# free_kb: free space of the stateful partition in KiB.
	free_kb() {
		mapfile -t rows < <(df -Pk "$stateful")
		read -r _ _ _ avail _ <<<"${rows[1]:-}"
		echo "${avail:-0}"
	}
	# wait_idle: waits up to 240 s for the runner to have no job, else exits 75 without touching it.
	wait_idle() {
		for ((i = 0; i < 48; i++)); do
			[[ $(timeout 60 docker top "$name" 2>/dev/null) == *Runner.Worker* ]] || return 0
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

	# new_swap HOW: builds, formats and activates the swap file with fallocate or dd.
	new_swap() {
		if [[ $1 == dd ]]; then
			dd if=/dev/zero of="$swapfile" bs=1M count=512
		else
			fallocate -l 512M "$swapfile"
		fi
		chmod 600 "$swapfile"
		mkswap "$swapfile"
		swapon "$swapfile"
	}

	step=swap
	if [[ $(swapon --show=NAME --noheadings) == *"$swapfile"* ]]; then
		say "$step unchanged"
	elif (($(free_kb) < 4 * 1024 * 1024)); then
		say "$step skipped (low disk)"
	elif new_swap fallocate || new_swap dd; then
		say "$step changed"
	else
		say "$step skipped (kernel refused the swap file)"
	fi

	step=sysctl
	if [[ -r /proc/sys/vm/swappiness && $(</proc/sys/vm/swappiness) == 20 ]]; then
		say "$step unchanged"
	else
		printf '20\n' >/proc/sys/vm/swappiness
		say "$step changed"
	fi

	step=firewall
	iptables -w -n -L DOCKER-USER >/dev/null 2>&1 || { say "firewall: no DOCKER-USER chain"; exit 1; }
	local -a present=()
	changed=0
	for i in "${!rules[@]}"; do
		# shellcheck disable=SC2086
		if iptables -w -C "${chains[i]}" ${rules[i]}; then present[i]=1; else changed=1; fi
	done
	if ((changed)); then
		# A half-applied set could leave rule 3 above rule 1, so the set goes in whole and in order.
		for i in "${!rules[@]}"; do
			# shellcheck disable=SC2086
			[[ -z ${present[i]:-} ]] || iptables -w -D "${chains[i]}" ${rules[i]}
		done
		for i in "${!rules[@]}"; do
			# shellcheck disable=SC2086
			iptables -w -I "${chains[i]}" $((i < 6 ? i + 1 : 1)) ${rules[i]}
		done
		say "$step changed"
	else
		say "$step unchanged"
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
	out=$(journalctl --vacuum-size=64M)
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
		timeout 60 docker run --rm --entrypoint test -v "$state_vol:/state:ro" "$image" -f /state/.runner >/dev/null 2>&1 ||
			{ say "not registered and no token"; exit 1; }
		say "$step unchanged"
	else
		((exists)) && [[ $running == true ]] && { wait_idle; timeout 45 docker stop "$name" >/dev/null; }
		printf '%s\n%s\n' "$token" "$repo" |
			timeout 60 docker run --rm -i --user 0 -e RUNNER_ALLOW_RUNASROOT=1 --cap-drop ALL --cap-add CHOWN \
				--security-opt no-new-privileges --memory 256m --pids-limit 128 -v "$state_vol:/state" "$image" register >/dev/null 2>&1 ||
			{ say "registration failed"; exit 1; }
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
	if ((exists)) && [[ $cur_image == "$image" && $cur_label == "$CONFIG_REV" && $cur_policy == "on-failure 5" ]]; then
		if [[ $running == true ]]; then
			changed=0
		else
			timeout 60 docker start "$name" >/dev/null
		fi
	else
		if ((exists)); then
			wait_idle
			timeout 60 docker inspect gh-runner-old >/dev/null 2>&1 && timeout 60 docker rm -f gh-runner-old >/dev/null
			timeout 45 docker stop "$name" >/dev/null
			timeout 60 docker rename "$name" gh-runner-old
			replacing=1
		fi
		timeout 60 docker run -d --name "$name" --init --restart on-failure:5 --memory 512m --memory-swap 512m \
			--cpus 1 --pids-limit 512 --ulimit nofile=8192:8192 --cap-drop ALL --security-opt no-new-privileges \
			--ipc private --read-only --tmpfs /tmp:rw,exec,nosuid,size=64m \
			--tmpfs /home/runner/_diag:rw,nosuid,size=16m,uid=10001 -e HOME=/home/runner/_work/_home \
			--stop-timeout 30 --log-driver local --log-opt max-size=10m --log-opt max-file=3 \
			-v "$state_vol:/state:ro" -v "$work_vol:/home/runner/_work" --label "io.gh-runner.rev=$CONFIG_REV" \
			"$image" >/dev/null 9>&-
		if ((replacing)); then
			timeout 60 docker rm gh-runner-old >/dev/null
			replacing=0
		fi
	fi
	if ((changed)); then say "$step changed"; else say "$step unchanged"; fi

	step=isolation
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
	out=$(timeout 60 docker exec "$name" bash -c "$checks" 2>&1) || { say "isolation failed: ${out:-no output}"; exit 1; }
	say "$step unchanged"

	step=health
	if ((changed)); then sleep 20 || true; fi
	if ! timeout 60 docker top "$name" >/dev/null 2>&1; then
		out=$(timeout 60 docker logs --tail 20 "$name" 2>&1 || true)
		case $out in
		*metadata*) say "container not running (metadata)" ;;
		*nauthorized* | *401* | *403*) say "container not running (auth)" ;;
		*) say "container not running (other)" ;;
		esac
		exit 1
	fi
	say "$step unchanged"

	step=prune
	out=$(timeout 60 docker image prune -a -f 2>&1)
	if [[ -z $out || $out == *'reclaimed space: 0B'* ]]; then say "$step unchanged"; else say "$step changed"; fi

	step=df
	say "df $(($(free_kb) / 1024 / 1024)) GiB free"

	say ok
}
main "$@"
