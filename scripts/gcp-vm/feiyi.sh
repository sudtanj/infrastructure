#!/usr/bin/bash
# CI step that replaces the feiyi container on the VM with fixed caps. Streamed over IAP SSH and run as root.
# The CI wrapper reads a header of NAME=value lines and exports each one as GCPVM_IN_<NAME>, then runs the
# rest of the stream with bash -c. A header value of - means unset.
# Plan: specs/009-gcp-vm-init (T004). Port of init-feiyi.sh: the auto-sizing, the host swap file, the
# Docker socket mount, the debug switch and the drop-in files are gone. Only comments, main() and the final
# call sit at the top level, so a copy cut by a dropped stream is a syntax error and runs nothing.
# Tool output goes to the VM log. fd 3, the session's stdout, carries only "gcp-vm-feiyi:" lines, never a
# secret, address, name or container id. Each step checks the state first, so a second run prints "unchanged".
main() {
	umask 077
	trap '' PIPE
	local k v
	for k in CODEX_BASE_URL CODEX_API_KEY CODEX_MODEL GH_TOKEN GH_USERNAME GH_EMAIL ANTHROPIC_API_KEY \
		ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL ANTHROPIC_MODEL CLAUDE_CODE_OAUTH_TOKEN PASEO_PASSWORD \
		PASEO_APP_BASE_URL PASEO_ZILONG_MCP_URL FEIYI_BACKUP_TURSO_URL FEIYI_BACKUP_TURSO_TOKEN \
		FEIYI_BACKUP_PASSPHRASE; do
		v=GCPVM_IN_$k
		v=${!v:-}
		[[ $v != - ]] || v=
		printf -v "$k" %s "$v"
	done
	# No child process may see a header name, so this comes before the lock.
	unset "${!GCPVM_IN_@}"
	exec 9>/run/gcp-vm-feiyi.lock || { echo "gcp-vm-feiyi: cannot open lock (run as root)"; exit 1; }
	flock -n 9 || { echo "gcp-vm-feiyi: busy"; exit 75; }
	LC_ALL=C
	local log=/var/log/gcp-vm-feiyi.log
	{ IFS= read -r -N 1048577 _ <"$log"; } 2>/dev/null && : >"$log"
	exec 3>&1 >>"$log" 2>&1
	say() { printf 'gcp-vm-feiyi: %s\n' "$*" >&3 || true; }
	local step=start phase=0 action=unchanged
	envf="" pulllog="" pull_pid=""
	set -euo pipefail
	set -o errtrace

	# phase 1: the legacy container is stopped and feiyi is not yet stable; the legacy trio below undoes it.
	local legacy=no
	local image=sudtanj/feiyi:latest
	local home_vol=paseo-lite-home work_vol=paseo-workspace
	local legacy_name=paseo-lite legacy_image=sudtanj/paseo-lite:latest
	stop_legacy() {
		[[ $legacy == yes ]] || return 0
		echo "migrating: stopping the old $legacy_name container (volumes kept)"
		docker update --restart=no "$legacy_name" >/dev/null 2>&1 || true
		docker stop -t 30 "$legacy_name" >/dev/null 2>&1 || true
		phase=1
	}
	restore_legacy() {
		((phase == 1)) || return 0
		docker rm -f feiyi >/dev/null 2>&1 || true
		docker update --restart=always "$legacy_name" >/dev/null 2>&1 || true
		if docker start "$legacy_name" >/dev/null 2>&1; then
			echo "rolled back: the old $legacy_name container is running again"
		else
			echo "could not restart the old $legacy_name container"
		fi
		phase=0
	}
	remove_legacy() {
		[[ $legacy == yes ]] || return 0
		stop_legacy
		docker rm -f "$legacy_name" >/dev/null 2>&1 || true
		docker image rm "$legacy_image" >/dev/null 2>&1 || true
		phase=0
		echo "removed the old $legacy_name container"
	}
	# drop FILE: empties it first, so a secret does not outlive a failed unlink.
	drop() {
		[[ -n $1 && -e $1 ]] || return 0
		: >"$1"
		rm -f "$1"
	}
	cleanup() {
		[[ -z $pull_pid ]] || kill "$pull_pid" 2>/dev/null || true
		drop "$envf"
		drop "$pulllog"
	}
	on_signal() {
		restore_legacy
		say "interrupted during $step"
		exit 143
	}
	# errtrace copies this trap into every command substitution; only the main shell reports.
	trap 'if [[ $BASHPID == "$$" ]]; then say "failed $step line $LINENO"; restore_legacy; fi' ERR
	trap on_signal TERM HUP INT
	trap cleanup EXIT
	# redact: masks the literal value of every secret and the common token shapes in what is piped in.
	redact() {
		local t s n out="" re='(gh[pousr]_|github_pat_|sk-[A-Za-z0-9-]*)[A-Za-z0-9_]{6,}'
		t=$(cat)
		for n in CODEX_API_KEY GH_TOKEN ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN \
			PASEO_PASSWORD FEIYI_BACKUP_TURSO_TOKEN FEIYI_BACKUP_PASSPHRASE; do
			s=${!n}
			[[ -z $s ]] || t=${t//"$s"/***}
		done
		while [[ $t =~ $re ]]; do
			out+=${t%%"${BASH_REMATCH[0]}"*}${BASH_REMATCH[1]}***
			t=${t#*"${BASH_REMATCH[0]}"}
		done
		printf '%s\n' "$out$t"
	}
	# digest: 64-bit FNV-1a of its argument, 16 hex digits. It only tells whether the config changed; it is not
	# sha256sum because the test stub for that tool returns a constant, so a changed secret would go unseen.
	digest() {
		local s=$1 h=-3750763034362895579 i c
		for ((i = 0; i < ${#s}; i++)); do
			printf -v c %d "'${s:i:1}"
			h=$(((h ^ c) * 1099511628211))
		done
		printf '%016x' "$h"
	}
	say start

	step=input
	[[ -n $CODEX_API_KEY ]] || { say "failed input: CODEX_API_KEY is empty"; exit 2; }
	[[ -n $GH_TOKEN ]] || { say "failed input: GH_TOKEN is empty"; exit 2; }
	((${#PASEO_PASSWORD} >= 24)) || { say "failed input: PASEO_PASSWORD is empty or under 24 characters"; exit 2; }
	# CODEX_MODEL and CODEX_BASE_URL land in a TOML file, so no quote, backslash or control character.
	for k in CODEX_BASE_URL CODEX_MODEL; do
		v=${!k}
		[[ $v != *[\"\\]* && $v != *[[:cntrl:]]* ]] || { say "failed input: a Codex setting holds a quote, backslash or control character"; exit 2; }
	done
	for k in CODEX_BASE_URL ANTHROPIC_BASE_URL PASEO_APP_BASE_URL PASEO_ZILONG_MCP_URL; do
		v=${!k}
		[[ -z $v || $v =~ ^https?://[^[:space:]\"\\]+$ ]] || { echo "input: $k is not an http(s) URL"; say "failed input: a URL key is not an http(s) URL"; exit 2; }
	done
	[[ $FEIYI_BACKUP_TURSO_URL != *[[:space:]]* ]] || { say "failed input: FEIYI_BACKUP_TURSO_URL holds a space"; exit 2; }
	if [[ -n $FEIYI_BACKUP_TURSO_URL$FEIYI_BACKUP_TURSO_TOKEN$FEIYI_BACKUP_PASSPHRASE ]]; then
		[[ -n $FEIYI_BACKUP_TURSO_URL && -n $FEIYI_BACKUP_TURSO_TOKEN && -n $FEIYI_BACKUP_PASSPHRASE ]] ||
			{ say "failed input: the three FEIYI_BACKUP keys must be all set or all empty"; exit 2; }
	fi
	say "$step unchanged"

	step=docker
	command -v docker >/dev/null || { say "failed docker: not installed"; exit 1; }
	for ((k = 0; k < 10; k++)); do
		timeout 20 docker version --format '{{.Server.Version}}' >/dev/null 2>&1 && break
		sleep 2 || true
	done
	((k < 10)) || { say "failed docker: daemon not answering"; exit 1; }
	say "$step unchanged"

	# A run that was killed skips the EXIT trap and leaves its env file or pull log. An emptied file holds nothing.
	step=recover
	for v in /run/gcp-vm-feiyi.env.* /run/gcp-vm-feiyi.pull.*; do
		if [[ -s $v ]]; then
			rm -f "$v"
			action=changed
		fi
	done
	say "$step $action"
	action=unchanged

	step=zram
	local zram_kb=0 swap_mb=0 key f1 f3
	if [[ -r /proc/swaps ]]; then
		while read -r f1 _ f3 _; do
			if [[ $f1 == /dev/zram* ]]; then zram_kb=$((zram_kb + f3)); fi
		done </proc/swaps
	fi
	# enable_zram: best effort, lz4, half of the RAM. Runs in a condition, so each step must return on failure.
	enable_zram() {
		local mem_kb=0 val
		[[ -r /proc/meminfo ]] || return 1
		while read -r key val _; do
			if [[ $key == MemTotal: ]]; then mem_kb=$val; fi
		done </proc/meminfo
		((mem_kb > 0)) || return 1
		modprobe zram && [[ -e /sys/block/zram0 ]] || return 1
		echo 1 >/sys/block/zram0/reset || return 1
		echo lz4 >/sys/block/zram0/comp_algorithm || true
		echo "$((mem_kb / 2))K" >/sys/block/zram0/disksize || return 1
		mkswap /dev/zram0 && swapon -p 100 /dev/zram0 || return 1
		zram_kb=$((mem_kb / 2))
	}
	if ((zram_kb > 0)); then
		say "$step unchanged"
	elif enable_zram; then
		say "$step changed"
	else
		say "$step skipped"
	fi
	swap_mb=$((zram_kb / 1024))
	if ((swap_mb > 512)); then swap_mb=512; fi

	step=swap
	if [[ -z $(swapon --show --noheadings) ]]; then say "swap none"; else say "$step unchanged"; fi

	# The kernel clamps -900 and -500 to the same lowest score, so the real order is "the runner first".
	step=protect
	local svc pid cur
	for svc in docker containerd sshd; do
		pid=$(systemctl show --property MainPID --value "$svc.service" 2>/dev/null) || continue
		[[ $pid =~ ^[1-9][0-9]*$ ]] || continue
		cur=""
		if [[ -r /proc/$pid/oom_score_adj ]]; then cur=$(</proc/$pid/oom_score_adj); fi
		[[ $cur != -900 ]] || continue
		if printf '%s\n' -900 >/proc/$pid/oom_score_adj; then action=changed; fi
	done
	say "$step $action"
	action=unchanged

	# The chain limits port 6768 to lo and tailscale0. Its jump sits after the runner's GHR_IN jump when that
	# one is INPUT row 1, so GHR_IN stays row 1 (fw_complete in runner.sh needs that). A rebuild fills a new
	# chain, puts its jump in, deletes the old jump, then drops the old chain: there is no unfiltered moment.
	step=firewall
	local -a rows
	local jump="-p tcp --dport 6768 -j GCPVM_FEIYI" has_v6=0
	v=$(ip -6 addr show scope global 2>/dev/null) || v=
	if [[ $v == *inet6* ]]; then has_v6=1; fi
	# fw_ok IPTABLES REJECT: the chain holds exactly the wanted rules, in order, and INPUT jumps to it.
	fw_ok() {
		local want
		want="-N GCPVM_FEIYI"$'\n'"-A GCPVM_FEIYI -i lo -j ACCEPT"$'\n'"-A GCPVM_FEIYI -i tailscale0 -j ACCEPT"
		want+=$'\n'"-A GCPVM_FEIYI -j REJECT --reject-with $2"
		v=$("$1" -w -S GCPVM_FEIYI 2>/dev/null) || return 1
		[[ $v == "$want" ]] || return 1
		# shellcheck disable=SC2086
		"$1" -w -C INPUT $jump 2>/dev/null
	}
	fw_apply() {
		local pos=1 jnew="-p tcp --dport 6768 -j GCPVM_FEIYI_NEW"
		# A run that died after the old chain was dropped leaves INPUT jumping only to the new one: rename it
		# first, so the port stays filtered. Otherwise remove every leftover jump before the new chain goes.
		# shellcheck disable=SC2086
		if ! "$1" -w -S GCPVM_FEIYI >/dev/null 2>&1 && "$1" -w -C INPUT $jnew 2>/dev/null; then
			"$1" -w -E GCPVM_FEIYI_NEW GCPVM_FEIYI
		fi
		# shellcheck disable=SC2086
		while "$1" -w -D INPUT $jnew 2>/dev/null; do :; done
		if "$1" -w -F GCPVM_FEIYI_NEW 2>/dev/null; then "$1" -w -X GCPVM_FEIYI_NEW; fi
		"$1" -w -N GCPVM_FEIYI_NEW
		"$1" -w -A GCPVM_FEIYI_NEW -i lo -j ACCEPT
		"$1" -w -A GCPVM_FEIYI_NEW -i tailscale0 -j ACCEPT
		"$1" -w -A GCPVM_FEIYI_NEW -j REJECT --reject-with "$2"
		mapfile -t rows < <("$1" -w -S INPUT)
		if [[ ${rows[1]:-} == "-A INPUT -j GHR_IN" ]]; then pos=2; fi
		"$1" -w -I INPUT "$pos" -p tcp --dport 6768 -j GCPVM_FEIYI_NEW
		# shellcheck disable=SC2086
		if "$1" -w -C INPUT $jump 2>/dev/null; then "$1" -w -D INPUT $jump; fi
		if "$1" -w -F GCPVM_FEIYI 2>/dev/null; then "$1" -w -X GCPVM_FEIYI; fi
		"$1" -w -E GCPVM_FEIYI_NEW GCPVM_FEIYI
	}
	# fw_sync IPTABLES REJECT REQUIRED: IPv6 without a global address is best effort, everything else must hold.
	fw_sync() {
		if fw_ok "$1" "$2"; then return 0; fi
		if (($3)); then
			fw_apply "$1" "$2"
		else
			fw_apply "$1" "$2" >/dev/null 2>&1 || true
		fi
		if fw_ok "$1" "$2"; then
			action=changed
			return 0
		fi
		if (($3)); then
			say "failed $step line $LINENO"
			exit 1
		fi
	}
	fw_sync iptables icmp-port-unreachable 1
	if command -v ip6tables >/dev/null; then
		fw_sync ip6tables icmp6-port-unreachable "$has_v6"
	elif ((has_v6)); then
		say "$step warning: ip6tables is missing on a VM with IPv6"
	fi
	say "$step $action"
	action=unchanged

	# DNS64 resolvers only on an IPv6-only VM: no external IPv4 address, a global IPv6 address, readable metadata.
	step=dns
	local mds=http://169.254.169.254/computeMetadata/v1 dns1=2a00:1098:2b::1 dns2=2a01:4f9:c010:3f02::1
	local -a dns_args=()
	local dns_hash=dns:default
	if curl -sf -m 3 --proto '=http,https' --max-redirs 0 -H 'Metadata-Flavor: Google' "$mds/instance/id" >/dev/null 2>&1; then
		v=$(curl -sf -m 3 --proto '=http,https' --max-redirs 0 -H 'Metadata-Flavor: Google' \
			"$mds/instance/network-interfaces/0/access-configs/0/external-ip" 2>/dev/null) || v=
		if ! [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
			v=$(ip -6 addr show scope global 2>/dev/null) || v=
			if [[ $v == *inet6* ]]; then
				dns_args=(--dns "$dns1" --dns "$dns2")
				dns_hash=dns64:$dns1,$dns2
			fi
		fi
	fi
	say "$step unchanged"

	step=pull
	local PULL_TIMEOUT_SECS=360 t0 el beat=60 prev_id new_id
	prev_id=$(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null) || prev_id=none
	pulllog=/run/gcp-vm-feiyi.pull.$$
	: >"$pulllog"
	# 9>&- keeps the lock out of the pull; the log is root-only and removed on every exit.
	docker pull -q "$image" >"$pulllog" 2>&1 9>&- &
	pull_pid=$!
	t0=$(date +%s)
	while kill -0 "$pull_pid" 2>/dev/null; do
		el=$(($(date +%s) - t0))
		if ((el >= PULL_TIMEOUT_SECS)); then
			kill "$pull_pid" 2>/dev/null || true
			wait "$pull_pid" 2>/dev/null || true
			pull_pid=""
			echo "docker pull timed out after ${el}s; the current container is untouched and a retry resumes"
			say "pull timed out"
			say "failed $step line $LINENO"
			exit 1
		fi
		if ((el >= beat)); then
			say "pull waiting"
			beat=$((beat + 60))
		fi
		sleep 10 || true
	done
	if ! wait "$pull_pid"; then
		pull_pid=""
		redact <"$pulllog"
		say "failed $step line $LINENO"
		exit 1
	fi
	pull_pid=""
	new_id=$(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null) || new_id=unknown
	echo "image before pull: $prev_id, after: $new_id"
	if [[ $prev_id != none && $prev_id != "$new_id" ]]; then
		# D9: the replaced image stays reachable as :prev for a manual rollback.
		docker tag "$prev_id" "${image%:*}:prev"
		docker image prune -f >/dev/null 2>&1 || true
		action=changed
	fi
	say "$step $action"
	action=unchanged

	# Memory caps: 640 + 160 + 80 = 880 MB of caps on a 1 GB VM (feiyi 640m, the runner 160m, tailscaled 80M).
	# The swap ceiling is the 640 above plus zram, at most 512 MB, or 640 alone when there is no zram.
	# Bump CONFIG_REV whenever a flag below changes: the digest covers values, not flags.
	local caps="--memory 640m --memory-reservation 512m --cpu-shares 1024 --cpus 1.75 --oom-score-adj -500 --pids-limit 320 --ulimit nproc=640:640"
	local CONFIG_REV=9 cfg hash cur_hash running exists
	printf -v cfg '%s\n' "$new_id" "$CODEX_BASE_URL" "$CODEX_API_KEY" "$CODEX_MODEL" "$GH_TOKEN" "$GH_USERNAME" \
		"$GH_EMAIL" "$ANTHROPIC_API_KEY" "$ANTHROPIC_AUTH_TOKEN" "$ANTHROPIC_BASE_URL" "$ANTHROPIC_MODEL" \
		"$CLAUDE_CODE_OAUTH_TOKEN" "$PASEO_PASSWORD" "$PASEO_APP_BASE_URL" "$PASEO_ZILONG_MCP_URL" \
		"$FEIYI_BACKUP_TURSO_URL" "$FEIYI_BACKUP_TURSO_TOKEN" "$FEIYI_BACKUP_PASSPHRASE" \
		"$caps" "$swap_mb" "$dns_hash" "$CONFIG_REV"
	hash=$(digest "$cfg")
	cur_hash=$(docker inspect --format '{{ index .Config.Labels "init.hash" }}' feiyi 2>/dev/null) || cur_hash=
	running=$(docker inspect --format '{{.State.Running}}' feiyi 2>/dev/null) || running=false
	if docker inspect --format '{{.Id}}' feiyi >/dev/null 2>&1; then exists=yes; else exists=no; fi
	if docker inspect --format '{{.Id}}' "$legacy_name" >/dev/null 2>&1; then legacy=yes; fi

	step=container
	if [[ $cur_hash == "$hash" && $running == true ]]; then
		remove_legacy
		say "$step unchanged"
		say "done ok $action"
		exit 0
	fi
	echo "replacing feiyi: exists=$exists running=$running legacy=$legacy"
	if [[ $exists == yes ]]; then
		docker stop -t 30 feiyi >/dev/null 2>&1 || true
		docker rm -f feiyi >/dev/null 2>&1 || true
	fi
	stop_legacy
	if command -v ss >/dev/null && [[ -n $(ss -Hltn "sport = :6768" 2>/dev/null) ]]; then
		echo "port 6768 is in use on the host; free it and run again"
		restore_legacy
		say "failed $step line $LINENO"
		exit 1
	fi
	docker volume create "$home_vol" >/dev/null
	docker volume create "$work_vol" >/dev/null

	# Everything the container reads goes through a root-only file on tmpfs, never through argv.
	# CODEX_BASE_URL stays out: the seed step writes the whole Codex provider config.
	envf=/run/gcp-vm-feiyi.env.$$
	: >"$envf"
	{
		printf '%s\n' PASEO_LISTEN=0.0.0.0:6768 PASEO_RELAY_ENABLED=true PASEO_LOG_CONSOLE_LEVEL=warn \
			PASEO_CLAUDE_MAX_LIVE=auto PASEO_AGENT_MB=210 BUN_OPTIONS=--smol BUN_JSC_forceRAMSize=268435456 \
			MIMALLOC_PURGE_DELAY=0 PASEO_CLAUDE_MAX_SUBAGENTS=4 PASEO_CLAUDE_IDLE_SECS=60 \
			PASEO_CODEX_IDLE_SECS=300 CODEX_MAX_TOKEN=8192 CLAUDE_CODE_MAX_OUTPUT_TOKENS=32000 \
			TERM=xterm-256color CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_TELEMETRY=1 \
			DISABLE_ERROR_REPORTING=1 DISABLE_AUTOUPDATER=1 DISABLE_NON_ESSENTIAL_MODEL_CALLS=1 \
			BASH_DEFAULT_TIMEOUT_MS=120000 BASH_MAX_TIMEOUT_MS=600000 CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=0
		for k in CODEX_API_KEY CODEX_MODEL GH_TOKEN GH_USERNAME GH_EMAIL ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN \
			ANTHROPIC_BASE_URL ANTHROPIC_MODEL CLAUDE_CODE_OAUTH_TOKEN PASEO_PASSWORD PASEO_APP_BASE_URL \
			PASEO_ZILONG_MCP_URL FEIYI_BACKUP_TURSO_URL FEIYI_BACKUP_TURSO_TOKEN FEIYI_BACKUP_PASSPHRASE; do
			v=${!k}
			if [[ -n $v ]]; then printf '%s=%s\n' "$k" "$v"; fi
		done
		if [[ -n $PASEO_ZILONG_MCP_URL ]]; then printf 'PASEO_ZILONG_API_KEY=%s\n' "$CODEX_API_KEY"; fi
	} >>"$envf"
	# apparmor=unconfined lets bwrap make user namespaces for the Codex sandbox; --network=host is the reference's.
	local run_out
	# shellcheck disable=SC2086
	if ! run_out=$(docker run -d --name feiyi --restart always --label "init.hash=$hash" --stop-timeout 30 \
		--user 1000:1000 --network=host $caps --memory-swap "$((640 + swap_mb))m" --ulimit core=0 \
		--log-driver json-file --log-opt max-size=5m --log-opt max-file=2 --security-opt apparmor=unconfined \
		${dns_args[@]+"${dns_args[@]}"} -v "$home_vol":/home/paseo -v "$work_vol":/workspace:rw \
		--env-file "$envf" "$image" 2>&1); then
		printf '%s\n' "$run_out" | redact
		drop "$envf"
		restore_legacy
		say "failed $step line $LINENO"
		exit 1
	fi
	drop "$envf"
	for ((k = 0; k < 8; k++)); do
		v=$(docker inspect --format '{{.State.Status}}' feiyi 2>/dev/null) || v=missing
		[[ $v != running ]] || break
		sleep 1 || true
	done
	if [[ $v != running ]]; then
		echo "container not running (state $v)"
		docker logs --tail 80 feiyi 2>&1 | redact || true
		restore_legacy
		say "failed $step line $LINENO"
		exit 1
	fi
	say "$step changed"
	action=changed

	# Thread mode in the UI overrides these sandbox and approval defaults for agent sessions.
	step=seed
	local seed
	IFS= read -r -d '' seed <<'EOF' || true
set -e
D=/home/paseo/.codex
mkdir -p "$D"
rm -rf "$D/state" "$D"/*.sqlite "$D"/*.sqlite-shm "$D"/*.sqlite-wal 2>/dev/null || true
{
  echo '# Managed by gcp-vm feiyi.sh - do not edit manually.'
  echo ''
  echo 'sandbox_mode = "danger-full-access"'
  echo 'approval_policy = "never"'
  if [ -n "$CODEX_BASE_URL" ]; then
    echo 'model_provider = "custom"'
    [ -n "$CODEX_MODEL" ] && printf 'model = "%s"\n' "$CODEX_MODEL"
    echo ''
    echo '[model_providers.custom]'
    echo 'name = "Custom"'
    printf 'base_url = "%s"\n' "$CODEX_BASE_URL"
    echo 'env_key = "CODEX_API_KEY"'
    echo 'wire_api = "responses"'
    echo 'stream_max_retries = 100'
    echo 'request_max_retries = 100'
    echo 'stream_idle_timeout_ms = 300000'
  elif [ -n "$CODEX_MODEL" ]; then
    printf 'model = "%s"\n' "$CODEX_MODEL"
  fi
} > "$D/config.toml"
chown -R 1000:1000 "$D"
EOF
	# The URL and the model are the first two stdin lines, so no value reaches argv.
	if v=$({ printf '%s\n%s\n' "$CODEX_BASE_URL" "$CODEX_MODEL"; printf '%s\n' "$seed"; } |
		docker exec -i -u 0 feiyi sh -c 'IFS= read -r CODEX_BASE_URL; IFS= read -r CODEX_MODEL; export CODEX_BASE_URL CODEX_MODEL; exec sh -s' 2>&1); then
		say "$step changed"
	else
		printf '%s\n' "$v" | redact
		say "$step skipped"
	fi

	step=gitcred
	if v=$(docker exec -u 1000:1000 -e HOME=/home/paseo feiyi sh -c '
		gh auth setup-git --hostname github.com 2>/dev/null \
		|| { git config --global --replace-all credential.https://github.com.helper "" \
		     && git config --global --add credential.https://github.com.helper "!gh auth git-credential" \
		     && git config --global --replace-all credential.https://gist.github.com.helper "" \
		     && git config --global --add credential.https://gist.github.com.helper "!gh auth git-credential"; }
	' 2>&1); then
		say "$step changed"
	else
		printf '%s\n' "$v" | redact
		say "$step skipped"
	fi

	# The container shares the host network, so curl here takes the route Codex takes. The key goes in on
	# stdin so neither it nor the URL shows in ps. Only the host part of the URL is logged, and the check never fails the run.
	step=codex
	if [[ -n $CODEX_BASE_URL ]]; then
		local c_code c_rc=0 c_host=${CODEX_BASE_URL#*://}
		c_host=${c_host#*@}
		echo "codex endpoint host: ${c_host%%[/:?]*}"
		c_code=$(printf 'url = "%s/models"\nheader = "Authorization: Bearer %s"\n' "${CODEX_BASE_URL%/}" "$CODEX_API_KEY" |
			curl -s -o /dev/null -m 10 --proto '=http,https' --max-redirs 0 -w '%{http_code}' -K - 2>/dev/null) || c_rc=$?
		echo "codex endpoint answered ${c_code:-000} (curl exit $c_rc)"
		case ${c_code:-000} in
		401 | 403) say "$step rejects the key" ;;
		000) say "$step unreachable" ;;
		*) say "$step unchanged" ;;
		esac
	else
		say "$step skipped"
	fi

	# The old container goes only once feiyi has run 5 s without a restart.
	step=legacy
	if [[ $legacy == yes ]]; then
		sleep 5 || true
		v=$(docker inspect --format '{{.State.Status}}' feiyi 2>/dev/null) || v=missing
		k=$(docker inspect --format '{{.RestartCount}}' feiyi 2>/dev/null) || k=unknown
		if [[ $v == running && $k == 0 ]]; then
			remove_legacy
			say "$step changed"
		else
			echo "feiyi is not stable (state $v, restarts $k)"
			docker logs --tail 40 feiyi 2>&1 | redact || true
			restore_legacy
			say "failed $step line $LINENO"
			exit 1
		fi
	else
		say "$step unchanged"
	fi

	say "done ok $action"
}
main "$@"
