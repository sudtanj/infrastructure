#!/usr/bin/bash
# Stub tests of scripts/opi/tailscale.sh (specs/022-opi-tailscale, step S5; AC-008 to 016, 018, 024 to 029, 033).
# Bash builtins only: every device command is an io_* function, replaced here by a fake Pi kept in one file.
# Run: bash tests/opi-tailscale.sh
#
# INTERFACE the script must provide
#   file      scripts/opi/tailscale.sh, mode 644. Top level holds definitions and constants and, last,
#             `if [[ -z ${BASH_SOURCE[0]:-} || ${BASH_SOURCE[0]} == "$0" ]]; then main "$@" </dev/null; fi`
#   main      main MODE [CHANGE_ID] [CLIENT_ADDR], returns or exits with the code below
#               check CLIENT_ADDR | apply CLIENT_ADDR | settings CLIENT_ADDR | ip CLIENT_ADDR
#               status CLIENT_ADDR | confirm CHANGE_ID CLIENT_ADDR
#               change | rollback          (internal, run by the units through run.sh)
#   inputs    OPI_IN_TAILSCALE_OAUTH_CLIENT_SECRET (required for apply, settings, ip; not exported onward),
#             OPI_IN_OPI_TS_TAGS, OPI_IN_IMAGE, OPI_IN_VERSION (required), OPI_IN_OPI_TS_{IP,ROUTES,HOSTNAME,
#             TAILSCALED_EXTRA_ARGS,EXIT_NODE,PORT} (optional: none, none, io_hostname, empty, 1, 41641).
#             OPI_IN_IMAGE matches image_re (the pin shape) and its tag equals OPI_IN_VERSION (else input VERSION).
#             SUDO_USER names the SSH user. Every `preflight fail input <NAME>` uses the name without OPI_IN_.
#   globals   STATE_DIR=/var/lib/tailscale-docker UNIT_DIR=/etc/systemd/system LOCK_FILE=/run/opi-tailscale.lock
#             a non-empty control_url becomes "ServerURL" in tailscaled.json (default empty: none); only check
#             calls io_manifest (a plain-HTTP CI registry cannot answer it for apply)
#             HOST_STATE=/var/lib/tailscale/tailscaled.state control_url image_re confirm_secs=300
#   state     $STATE_DIR (700): tailscaled.json, state/tailscaled.state, confirmed (current and previous
#             confirmed digests), run.sh, change/{id,phase,state,prev,tailscaled.state.prev,env(600),...}
#             change/id: 16 hex. change/state: changing|awaiting-confirm|confirmed|rolled-back|rollback-failed.
#             change/state is replaced by writing change/state.tmp, io_sync, io_mv, io_sync.
#   units     in $UNIT_DIR: opi-tailscale-change.service (RuntimeMaxSec=280, ExecStart ... run.sh change),
#             opi-tailscale-rollback.service (ExecStart ... run.sh rollback), opi-tailscale-rollback.timer
#             (OnActiveSec=$confirm_secs), opi-tailscale-boot.service (run.sh rollback). Armed with
#             io_systemctl (start or enable --now); the change unit is started with io_systemctl start.
#             apply, settings and ip only prepare, arm, start the change unit and return 0; the unit does the work.
#   exit      0 ok, 1 reapply failed on a converged node, 10 preflight refusal, 11 rolled back, 12 rollback failed, 13 busy.
#             status, confirm, change, rollback: 11 when the result is rolled-back, 12 when rollback-failed.
#             confirm with a wrong ID while a change is pending: 13.
#   output    stdout and stderr together: only these lines, anywhere, ever.
#               opi-tailscale: preflight pass
#               opi-tailscale: preflight fail <code>   |  preflight fail input <NAME>
#               opi-tailscale: change (none|takeover|replace|settings|ip)
#               opi-tailscale: version (deployed|target) (X.Y.Z|unknown)
#               opi-tailscale: state (idle|changing|awaiting-confirm|confirmed|rolled-back|rollback-failed)[ change <id>]
#               opi-tailscale: warn (serve-configured|ssh-enabled|quad100-dns|untagged-node|routes-not-approved|ip-refused|ip-taken|api-failed|settings-not-applied)
#               opi-tailscale: node <ID>    (status only; the workflow reads it and never prints it)
#             check prints preflight, change and both version lines. A warn about the API must reach the output
#             of the mode or of a later status: the unit's journal is not read by the workflow.
#
#   io_* (the only way to touch the device; each returns non-zero on failure; values on stdout)
#     io_arch                      uname -m
#     io_hostname                  short host name
#     io_have CMD                  curl flock nft sshd present
#     io_systemd                   systemd is running
#     io_tun                       /dev/net/tun usable
#     io_free_mb PATH              free MB (10^6) on the filesystem of PATH
#     io_docker_ok                 the Docker daemon answers
#     io_docker_memlimit           it supports a memory limit
#     io_docker_root               Docker's data root
#     io_manifest IMAGE            the registry has IMAGE (no pull)
#     io_pull IMAGE
#     io_docker_run ARGS...        docker run ARGS...
#     io_ctr_state NAME            running | exited | nothing when absent
#     io_ctr_image NAME            image reference the container was created from
#     io_ctr_label NAME            value of its tailscale-docker.spec label
#     io_ctr_stop NAME, io_ctr_start NAME, io_ctr_rm NAME, io_ctr_rename OLD NEW
#     io_images                    sudtanj/tailscale image references on the host, one per line
#     io_rmi IMAGE
#     io_quad100_dns               0 when a container or daemon.json uses 100.100.100.100 for DNS
#     io_ts ARGS...                tailscale ARGS... against the daemon that runs (host or container):
#                                  status --json --peers=false, version, ip -4, get ssh,
#                                  get advertise-routes, serve status --json, lock status
#     io_sshd_config USER ADDR     sshd -T -C user=USER,host=ADDR,addr=ADDR
#     io_systemctl ARGS...         systemctl ARGS...
#     io_link_exists IFACE, io_nft_ruleset, io_sysctl_get KEY, io_sysctl_apply FILE
#     io_default_iface             interface of the default route
#     io_legacy_drop               legacy iptables binaries whose FORWARD policy is DROP, one per line
#     io_iptables BIN ARGS...
#     io_lock                      exclusive lock until the process exits; non-zero when held by another run
#     io_random_hex                16 hex digits
#     io_sleep SECONDS
#     io_exists PATH, io_read PATH, io_write PATH MODE (content on stdin), io_mkdir PATH MODE,
#     io_rm PATH..., io_mv SRC DST, io_cp SRC DST, io_sync
#     io_api_authkey TAGS          one-off auth key for the comma separated tags
#     io_api_tags_set NODE TAGS    comma separated, replaces the list
#     io_api_routes_get NODE       approved routes, comma separated
#     io_api_routes_set NODE ROUTES
#     io_api_ip_set NODE IPV4
#     io_api_ip_holder IPV4        "NODE_ID HOSTNAME true|false(online) [TAGS]", nothing when free
#     io_api_delete NODE
#   The API functions read the secret from the script's own variable: no io_* argument ever holds it.
set -uo pipefail
cd "${0%/*}/.." || exit 1
root=$PWD

script=$root/scripts/opi/tailscale.sh
if [[ ! -f $script ]]; then
	echo "FAIL opi-tailscale: scripts/opi/tailscale.sh does not exist yet (022 S5)"
	exit 1
fi
dir=${TMPDIR:-/tmp}
[[ -d $dir && -w $dir ]] || dir=$root
id=opits.$$
world=$dir/$id.world
log=$dir/$id.log
stubs=$dir/$id.stubs
outf=$dir/$id.out
trap 'command -v rm >/dev/null && rm -f "$dir/$id".*' EXIT

fail=0
cur=""
t() { cur=$1; }
bad() {
	echo "FAIL opi-tailscale: $cur: $*"
	fail=1
}

# the fake Pi: W holds facts and files (f:PATH content, m:PATH mode). Every stub reloads it, so calls made in
# subshells and in separate processes (apply, change unit, confirm) see one machine.
IFS= read -r -d '' body <<'EOF'
load() { source "$WORLD"; }
save() {
	local s
	s=$(declare -p W)
	printf 'declare -gA %s\n' "${s#declare -A }" >"$WORLD"
}
rec() {
	local a s=$1
	for a in "${@:2}"; do s+="|${a//$'\n'/\\n}"; done
	printf '%s\n' "$s" >>"$LOG"
	load
}
# step NAME ARGS...: a call that changes the device. During `change` the FAIL_AT-th one fails (FAIL_HOW: skip the
# effect, do it and then fail, or kill the process, as power loss would).
step() {
	rec "$@"
	noise
	[[ $MODE == change && -n ${FAIL_AT-} ]] || return 0
	W[steps]=$((${W[steps]:-0} + 1))
	save
	((W[steps] == FAIL_AT)) || return 0
	case $FAIL_HOW in
	skip) return 1 ;;
	after) W[failafter]=1 ;;
	die) W[dieafter]=1 ;;
	esac
	save
}
# done_step: saves the effect and applies the injected failure that follows it.
done_step() {
	if [[ -n ${W[dieafter]-} ]]; then
		unset 'W[dieafter]'
		save
		kill -9 $$
	fi
	if [[ -n ${W[failafter]-} ]]; then
		unset 'W[failafter]'
		save
		return 1
	fi
	save
}
junk() {
	local p
	printf -v p '%05000d' 0
	printf '::add-mask::%s\n##[error]%s\n\033[2J%s\n%s\nopi-tailscale: preflight pass %s\n' \
		sentinel-hostile sentinel-hostile sentinel-hostile "$p" sentinel-hostile
}
noise() { [[ -z ${W[hostile]-} ]] || junk >&2; }
out() {
	printf '%s\n' "$1"
	[[ -z ${W[hostile]-} ]] || { junk; junk >&2; }
}
daemon() { # prints ready, broken or none
	if [[ ${W[ctr:tailscale]-} == running ]]; then
		[[ -z ${W[badimg:${W[cimg:tailscale]}]-} ]] && echo ready || echo broken
	elif [[ -n ${W[active:tailscaled]-} ]]; then
		echo ready
	else
		echo none
	fi
}
ver_of() { local r=${1#*:}; echo "${r%@*}"; }

io_arch() { rec io_arch; out "${W[arch]}"; }
io_hostname() { rec io_hostname; out "${W[hostname]}"; }
io_have() { rec io_have "$@"; [[ -z ${W[missing:$1]-} ]]; }
io_systemd() { rec io_systemd; [[ -z ${W[nosystemd]-} ]]; }
io_tun() { rec io_tun; [[ -z ${W[notun]-} ]]; }
io_free_mb() { rec io_free_mb "$@"; if [[ $1 == /srv/docker* ]]; then out "${W[free_docker]}"; else out "${W[free_lib]}"; fi; }
io_docker_ok() { rec io_docker_ok; [[ -z ${W[nodocker]-} ]]; }
io_docker_memlimit() { rec io_docker_memlimit; [[ -z ${W[nocgroup]-} ]]; }
io_docker_root() { rec io_docker_root; out /srv/docker; }
io_manifest() { rec io_manifest "$@"; [[ -z ${W[noimage]-} ]]; }
io_pull() {
	step io_pull "$@" || return 1
	[[ -z ${W[noimage]-} ]] || return 1
	W[img:$1]=1
	done_step
}
io_docker_run() {
	local a img= label=
	step io_docker_run "$@" || { echo "stderr-sentinel docker" >&2; return 125; }
	for a; do
		[[ $a == docker.io/sudtanj/tailscale:* ]] && img=$a
		[[ $a == tailscale-docker.spec=* ]] && label=${a#*=}
	done
	if [[ ${*: -1} == --version ]]; then
		out "${W[imgver:$img]:-$(ver_of "$img")}"
		done_step
		return
	fi
	[[ -z ${W[ctr:tailscale]-} && -z ${W[norun]-} ]] || return 125
	[[ -z ${W[active:tailscaled]-} ]] || W[twice]=1
	W[ctr:tailscale]=running
	W[cimg:tailscale]=$img
	W[clabel:tailscale]=$label
	W[croutes:tailscale]=
	local conf=${W[f:/var/lib/tailscale-docker/tailscaled.json]-}
	if [[ $conf =~ \"AdvertiseRoutes\":[[:space:]]*\[([^]]*)\] ]]; then
		a=${BASH_REMATCH[1]//\"/}
		W[croutes:tailscale]=${a// /}
	fi
	done_step
}
io_ctr_state() { rec io_ctr_state "$@"; out "${W[ctr:$1]-}"; }
io_ctr_image() { rec io_ctr_image "$@"; [[ -n ${W[ctr:$1]-} ]] && out "${W[cimg:$1]}"; }
io_ctr_label() { rec io_ctr_label "$@"; [[ -n ${W[ctr:$1]-} ]] && out "${W[clabel:$1]-}"; }
io_ctr_stop() {
	step io_ctr_stop "$@" || return 1
	[[ -z ${W[nostop]-} ]] || return 1
	[[ -n ${W[ctr:$1]-} ]] || return 1
	W[ctr:$1]=exited
	done_step
}
io_ctr_start() {
	step io_ctr_start "$@" || return 1
	[[ -n ${W[ctr:$1]-} && -z ${W[nostart]-} ]] || return 1
	[[ -z ${W[active:tailscaled]-} ]] || W[twice]=1
	W[ctr:$1]=running
	# an auth key in the config logs a logged out node in
	[[ -z ${W[keyworks]-} || ${W[f:/var/lib/tailscale-docker/tailscaled.json]-} != *AuthKey* ]] || unset 'W[deadkey]'
	done_step
}
io_ctr_rm() {
	step io_ctr_rm "$@" || return 1
	[[ -z ${W[norm]-} ]] || return 1
	unset "W[ctr:$1]" "W[cimg:$1]" "W[clabel:$1]" "W[croutes:$1]"
	done_step
}
io_ctr_rename() {
	step io_ctr_rename "$@" || return 1
	local k
	[[ -n ${W[ctr:$1]-} && -z ${W[ctr:$2]-} ]] || return 1
	for k in ctr cimg clabel croutes; do
		W[$k:$2]=${W[$k:$1]-}
		unset "W[$k:$1]"
	done
	done_step
}
io_images() {
	rec io_images
	local k
	for k in "${!W[@]}"; do [[ $k != img:* ]] || printf '%s\n' "${k#img:}"; done
}
io_rmi() {
	step io_rmi "$@" || return 1
	unset "W[img:$1]"
	done_step
}
io_quad100_dns() { rec io_quad100_dns; [[ -n ${W[quad100]-} ]]; }
io_ts() {
	rec io_ts "$@"
	local d v
	d=$(daemon)
	[[ $d != none ]] || { echo "stderr-sentinel no daemon" >&2; return 1; }
	case "$*" in
	"status --json --peers=false")
		[[ $d == ready ]] && v=Running || v=Starting
		local key=${W[f:/var/lib/tailscale-docker/state/tailscaled.state]-none}
		[[ -z ${W[logged_out]-} && ${W[deadkey]-} != "$key" ]] || v=NeedsLogin
		local tags=
		# seentags, seenip: what the daemon still reports after the control server changed
		local seen=${W[seentags]-${W[tags]-}}
		[[ -z $seen ]] || tags="\"Tags\": [\"${seen//,/\",\"}\"],"
		out "{
  \"BackendState\": \"$v\",
  ${W[exitid]+\"ExitNodeStatus\": {\"ID\": \"${W[exitid]}\"},}
  \"Self\": {
    \"ID\": \"${W[node:$key]-${W[node]}}\",
    \"HostName\": \"${W[hostname]}\",
    $tags
    \"TailscaleIPs\": [\"${W[ip:$key]-${W[ip]}}\"],
    \"Online\": true
  }
${W[exitid]+,\"Peer\": {\"k\": {\"ID\": \"${W[exitid]}\"}}}
}"
		;;
	version)
		if [[ ${W[ctr:tailscale]-} == running ]]; then out "$(ver_of "${W[cimg:tailscale]}")"; else out "${W[hostver]}"; fi
		;;
	"ip -4")
		local key=${W[f:/var/lib/tailscale-docker/state/tailscaled.state]-none}
		out "${W[seenip]-${W[ip:$key]-${W[ip]}}}"
		;;
	"get ssh") out "${W[ssh]:-false}" ;;
	"get advertise-routes")
		if [[ ${W[ctr:tailscale]-} == running ]]; then out "${W[badroutes]-${W[croutes:tailscale]}}"; else out ""; fi
		;;
	"serve status --json")
		v='{}'
		out "${W[serve]:-$v}"
		;;
	"lock status")
		[[ -z ${W[lockerr]-} ]] || { echo "stderr-sentinel lock" >&2; return 1; }
		[[ -n ${W[lockon]-} ]] && out "Tailnet Lock is ENABLED." || out "Tailnet Lock is NOT enabled."
		;;
	*) return 1 ;;
	esac
}
io_sshd_config() {
	rec io_sshd_config "$@"
	out "port 22
passwordauthentication ${W[pwauth]}
permitrootlogin no"
}
io_systemctl() {
	local verb= u units=() now=
	for u; do
		case $u in
		--now) now=1 ;;
		-*) ;;
		*) if [[ -z $verb ]]; then verb=$u; else units+=("$u"); fi ;;
		esac
	done
	case $verb in
	is-active | is-enabled)
		rec io_systemctl "$@"
		for u in "${units[@]}"; do
			u=${u%.service}
			if [[ $verb == is-active ]]; then [[ -n ${W[active:$u]-} ]]; else [[ -n ${W[enabled:$u]-} ]]; fi || return 3
		done
		return 0
		;;
	cat)
		rec io_systemctl "$@"
		[[ -n ${W[hostinstall]-} ]]
		return
		;;
	esac
	step io_systemctl "$@" || return 1
	[[ $verb != daemon-reload ]] || { done_step; return; }
	for u in "${units[@]}"; do
		u=${u%.service}
		[[ -z ${W[nounit:$u]-} ]] || { save; return 1; }
		case $verb in
		start | restart) start_unit "$u" || return 1 ;;
		stop) stop_unit "$u" ;;
		enable) W[enabled:$u]=1; [[ -z $now ]] || start_unit "$u" || return 1 ;;
		disable) unset "W[enabled:$u]"; [[ -z $now ]] || stop_unit "$u" ;;
		mask) W[masked:$u]=1 ;;
		unmask) unset "W[masked:$u]" ;;
		esac
	done
	done_step
}
start_unit() {
	[[ -z ${W[masked:$1]-} ]] || return 1
	if [[ $1 == tailscaled ]]; then
		[[ -n ${W[hostinstall]-} && -z ${W[nostart]-} ]] || return 1
		[[ ${W[ctr:tailscale]-} != running ]] || W[twice]=1
	fi
	if [[ $1 == opi-tailscale-rollback.timer ]]; then
		local unit=${W[f:/etc/systemd/system/opi-tailscale-rollback.timer]-}
		[[ $unit =~ OnActiveSec=([0-9]+) ]] || return 1
		W[deadline]=$((W[now] + BASH_REMATCH[1]))
	fi
	W[active:$1]=1
}
stop_unit() {
	unset "W[active:$1]"
	[[ $1 != opi-tailscale-rollback.timer ]] || unset 'W[deadline]'
}
io_link_exists() { rec io_link_exists "$@"; [[ -z ${W[nolink]-} && $(daemon) == ready ]]; }
io_nft_ruleset() {
	rec io_nft_ruleset
	[[ -n ${W[nonft]-} || $(daemon) != ready ]] || out "table ip filter { chain ts-forward { } chain ts-input { } }
table ip nat { chain ts-postrouting { } }"
}
io_sysctl_get() { rec io_sysctl_get "$@"; out "${W[sys:$1]:-0}"; }
io_sysctl_apply() {
	step io_sysctl_apply "$@" || return 1
	[[ -z ${W[sysfail]-} ]] || return 1
	local k eq v
	while read -r k eq v; do [[ $eq != = ]] || W[sys:$k]=$v; done <<<"${W[f:$1]-}"
	[[ -z ${W[nosysctl]-} ]] || unset 'W[sys:net.ipv4.ip_forward]'
	done_step
}
io_default_iface() { rec io_default_iface; out end0; }
io_legacy_drop() { rec io_legacy_drop; [[ -z ${W[legacy]-} ]] || out "${W[legacy]}"; }
io_iptables() { step io_iptables "$@" || return 1; done_step; }
io_lock() {
	rec io_lock
	# the state another run wrote while this one waited for the lock
	[[ -z ${W[onlock]-} ]] || { W[f:/var/lib/tailscale-docker/change/state]=${W[onlock]}; unset "W[onlock]"; save; }
	[[ -z ${W[lock_busy]-} ]] || return 1
	# a change unit that is still active holds the lock
	[[ $MODE == change || -z ${W[stuck]-} || -z ${W[active:opi-tailscale-change]-} ]]
}
io_random_hex() {
	rec io_random_hex
	W[seq]=$((${W[seq]:-0} + 1))
	save
	printf 'feed%012x\n' "${W[seq]}"
}
io_sleep() { rec io_sleep "$@"; W[slept]=$((${W[slept]:-0} + ${1%.*})); save; }
io_exists() { rec io_exists "$@"; [[ -v W[f:$1] || -v W[d:$1] ]]; }
io_read() {
	rec io_read "$@"
	[[ -v W[f:$1] ]] || { echo "stderr-sentinel no file" >&2; return 1; }
	printf '%s' "${W[f:$1]}"
}
io_write() {
	# $(</dev/stdin) reads in blocks; read -d on a pipe is one system call per byte, and run.sh is large
	local data
	data=$(</dev/stdin)
	step io_write "$@" || return 1
	W[f:$1]=$data
	W[m:$1]=$2
	# marks of what any write ever held
	[[ $data != *"$AUTHKEY_SENTINEL"* ]] || W[sawkey]=1
	[[ $data != *"\"RunSSHServer\": true"* ]] || W[sshon]=1
	# run.sh is large: kept beside the world, which every call reloads
	if [[ $1 == */run.sh ]]; then
		printf "%s" "$data" >"$WORLD.runsh"
		W[f:$1]=@side
	fi
	done_step
}
io_mkdir() { step io_mkdir "$@" || return 1; W[d:$1]=$2; done_step; }
io_rm() {
	step io_rm "$@" || return 1
	local p k
	for p; do
		[[ $p != -* ]] || continue
		for k in "${!W[@]}"; do
			[[ $k != [fmd]:"$p" && $k != [fmd]:"$p"/* ]] || unset 'W[$k]'
		done
	done
	done_step
}
io_cp() {
	step io_cp "$@" || return 1
	[[ -v W[f:$1] ]] || return 1
	W[f:$2]=${W[f:$1]}
	W[m:$2]=${W[m:$1]-600}
	done_step
}
io_mv() {
	step io_mv "$@" || return 1
	[[ -z ${W[nomv]-} ]] || return 1
	[[ -v W[f:$1] ]] || return 1
	W[f:$2]=${W[f:$1]}
	W[m:$2]=${W[m:$1]-600}
	unset 'W[f:$1]' 'W[m:$1]'
	done_step
}
io_sync() { step io_sync || return 1; done_step; }
# lie KIND: once, the call takes effect and still reports failure, as a lost answer would
lie() { [[ -z ${W[lie:$1]-} ]] || { unset "W[lie:$1]"; save; return 28; }; }
# the API: no call without the secret in the script's own variables
api() {
	step "$@" || return 1
	if ((${W[flaky]:-0} > 0)); then W[flaky]=$((W[flaky] - 1)); save; return 22; fi
	[[ -z ${W[apidown]-} ]] || { echo "stderr-sentinel api response-body-sentinel" >&2; return 22; }
}
io_api_authkey() { api io_api_authkey "$@" || return 1; out "$AUTHKEY_SENTINEL"; done_step; }
io_api_tags_set() { api io_api_tags_set "$@" || return 1; [[ -z ${W[ro:tags]-} ]] || return 22; W[tags]=$2; done_step; lie tags; }
io_api_routes_get() { api io_api_routes_get "$@" || return 1; out "${W[seenroutes]-${W[approved]-}}"; }
io_api_routes_set() { api io_api_routes_set "$@" || return 1; [[ -z ${W[ro:routes]-} ]] || return 22; [[ -n ${W[noapprove]-} ]] || W[approved]=$2; done_step; lie routes; }
io_api_ip_set() {
	api io_api_ip_set "$@" || return 1
	[[ -z ${W[iprefused]-} ]] || return 22
	W[ip]=$2
	done_step
	lie ip
}
io_api_ip_holder() { api io_api_ip_holder "$@" || return 1; out "${W[holder:$1]-}"; }
io_api_delete() { api io_api_delete "$@" || return 1; W[deleted]+=" $1"; done_step; }
command_not_found_handle() {
	printf 'NOTFOUND|%s\n' "$*" >>"$LOG"
	return 127
}
EOF
printf '%s\n' "$body" >"$stubs"

# --- driving the script -----------------------------------------------------------------------------
# sentinels: nothing with these values may be printed
secret=tskey-client-kSENTINELCLIENT-sentinelsecretvalue
authkey=tskey-auth-sentinelauthkey
host=sentinelhost
user=sentineluser
tag=tag:sentineltag
net=192
lan=$net.168.77.0/24
net=100
ip=$net.101.102.103
ip2=$net.99.98.97
client=$net.90.80.70
node=nSENTINELNODE1
hex_a=$(printf 'a%.0s' {1..64})
repo=docker.io/sudtanj/tailscale
img_old=$repo:1.106.1@sha256:${hex_a//a/1}
img=$repo:1.106.7@sha256:$hex_a
img_older=$repo:1.106.0@sha256:${hex_a//a/2}
img_same=$repo:1.106.7@sha256:${hex_a//a/3}
sd=/var/lib/tailscale-docker
hs=/var/lib/tailscale/tailscaled.state
timer=opi-tailscale-rollback.timer
grammar='^opi-tailscale: (preflight pass|preflight fail (arch|tools|systemd|tun|docker|cgroup|disk|image|version|downgrade|sshd|tailnet-lock|extra-args|rollback-failed)|preflight fail input (TAILSCALE_OAUTH_CLIENT_SECRET|OPI_TS_TAGS|OPI_TS_IP|OPI_TS_ROUTES|OPI_TS_HOSTNAME|OPI_TS_TAILSCALED_EXTRA_ARGS|OPI_TS_EXIT_NODE|OPI_TS_PORT|IMAGE|VERSION|CLIENT_ADDR)|node [A-Za-z0-9]{1,32}|change (none|takeover|replace|settings|ip)|version (deployed|target) ([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|unknown)|state (idle|changing|awaiting-confirm|confirmed|rolled-back|rollback-failed)( change [0-9a-f]{16})?|warn (serve-configured|ssh-enabled|quad100-dns|untagged-node|routes-not-approved|ip-refused|ip-taken|api-failed|settings-not-applied))$'

declare -A W=() IN=()
rc=0 out="" calls="" all=""
source "$stubs"
WORLD=$world LOG=$log
: >"$log"

put() { load; W[$1]=$2; save; }
drop() { load; unset "W[$1]"; save; }
get() { load; printf '%s' "${W[$1]-}"; }
inputs() {
	IN=([TAILSCALE_OAUTH_CLIENT_SECRET]=$secret [OPI_TS_TAGS]=$tag [OPI_TS_ROUTES]=$lan [OPI_TS_HOSTNAME]=$host
		[IMAGE]=$img [VERSION]=1.106.7)
}
base_world() {
	W=([arch]=aarch64 [hostname]=$host [free_docker]=5000 [free_lib]=5000 [pwauth]=yes [ip]=$ip [node]=$node
		[tags]=$tag [now]=1000 [hostver]=1.104.1 [d:/var/lib]=755)
}
# host_pi: a packaged tailscaled runs; nothing from this script yet
host_pi() {
	base_world
	W+=([hostinstall]=1 [active:tailscaled]=1 [enabled:tailscaled]=1 ["f:$hs"]=host-node-key ["m:$hs"]=600)
	save
	inputs
}
# ctr_pi: the container of the source script runs an older image
ctr_pi() {
	base_world
	W+=([ctr:tailscale]=running [cimg:tailscale]=$img_old [img:$img_old]=1 [croutes:tailscale]=$lan
		["f:$sd/state/tailscaled.state"]=ctr-node-key ["m:$sd/state/tailscaled.state"]=600
		["f:$sd/tailscaled.json"]="{\"Version\": \"alpha0\", \"AdvertiseRoutes\": [\"$lan\"]}")
	save
	inputs
}

# run MODE [ARGS...]: one process on the device. Sets rc, out and calls; all collects every output of a case.
run() {
	local mode=$1 k
	: >"$log"
	{ (
		for k in "${!IN[@]}"; do export "OPI_IN_$k=${IN[$k]}"; done
		export SUDO_USER=$user
		WORLD=$world LOG=$log MODE=$mode AUTHKEY_SENTINEL=$authkey FAIL_AT=${FAIL_AT-} FAIL_HOW=${FAIL_HOW-} \
			PATH='' "$BASH" -c 'source "$1"; source "$2"; shift 2; main "$@" </dev/null' _ "$script" "$stubs" "$@"
	) >"$outf" 2>&1; } 2>/dev/null
	rc=$?
	out=$(<"$outf")
	calls=$(<"$log")
	all+=$out$'\n'
	load
	local l
	while IFS= read -r l; do
		[[ -z $l || $l =~ $grammar ]] || bad "[$mode] line outside the output grammar: ${l:0:200}"
		[[ $mode == status || $l != 'opi-tailscale: node '* ]] || bad "[$mode] only status names the node"
	done <<<"$out"
	[[ $calls != *NOTFOUND* ]] || bad "[$mode] a command outside io_*: $(grep_calls NOTFOUND)"
	[[ $calls != *"$secret"* ]] || bad "[$mode] the OAuth secret is an argument of an io_* call"
	[[ -z ${W[twice]-} ]] || bad "[$mode] two tailscaled ran at once"
}
check() { run check "$client"; }
apply() { run apply "$client"; }
settings() { run settings "$client"; }
ipmode() { run ip "$client"; }
status() { run status "$client"; }
confirm() { run confirm "${1-$(cid)}" "$client"; }
change() {
	put steps 0
	run change
	drop active:opi-tailscale-change
}
rollback() { run rollback; }
cid() { load; local v=${W[f:$sd/change/id]-}; printf '%s' "${v%$'\n'}"; }
state() { load; local v=${W[f:$sd/change/state]-}; printf '%s' "${v%$'\n'}"; }
# tick N: the fake clock moves; systemd fires the armed timer.
tick() {
	load
	W[now]=$((W[now] + $1))
	local due=0
	[[ -z ${W[deadline]-} ]] || ((W[now] < W[deadline])) || due=1
	((due)) && unset 'W[deadline]' 'W[active:opi-tailscale-rollback.timer]'
	save
	((due)) && rollback
	return 0
}
# boot: what systemd starts after a power cut
boot() {
	load
	local k
	for k in "${!W[@]}"; do [[ $k != active:* && $k != deadline ]] || unset 'W[$k]'; done
	[[ -z ${W[enabled:tailscaled]-} || -n ${W[masked:tailscaled]-} ]] || W[active:tailscaled]=1
	local en=${W[enabled:opi-tailscale-boot]-}
	save
	[[ -z $en ]] || rollback
}
grep_calls() {
	local l
	while IFS= read -r l; do [[ $l != *$1* ]] || printf '%s; ' "$l"; done <<<"$calls"
}
# idx PATTERN: line number of the first call that matches the glob, 0 when none does
idx() {
	local l n=0
	while IFS= read -r l; do
		((n++))
		[[ $l != $1 ]] || { echo "$n"; return; }
	done <<<"$calls"
	echo 0
}
mutating='^(io_(write|mkdir|rm|mv|cp|pull|docker_run|ctr_(stop|start|rm|rename)|rmi|sysctl_apply|iptables|api_[a-z_]+)(\||$)|io_systemctl\|([^|]*\|)*(enable|disable|start|stop|restart|mask|unmask|daemon-reload)(\||$))'
no_writes() {
	local l
	while IFS= read -r l; do
		[[ ! $l =~ $mutating ]] || { bad "changed the device: ${l:0:120}"; return; }
	done <<<"$calls"
}
untouched() {
	local l
	while IFS= read -r l; do
		[[ ! $l =~ ^(io_(docker_run\|-d|ctr_(stop|start|rm|rename)|rmi|api_[a-z]+_set|api_delete)|io_systemctl\|([^|]*\|)*(stop|mask|disable)\|([^|]*\|)*tailscaled) ]] ||
			{ bad "touched the running setup: ${l:0:120}"; return; }
	done <<<"$calls"
}
says() { [[ $'\n'$out$'\n' == *$'\n'"opi-tailscale: $1"$'\n'* ]] || bad "no line '$1'; exit $rc, output: ${out//$'\n'/ | }"; }
silent_on() { [[ $out != *"$1"* ]] || bad "output must not say '$1': ${out//$'\n'/ | }"; }
exits() { [[ $rc == "$1" ]] || bad "exit $rc, expected $1; output: ${out//$'\n'/ | }"; }
is_state() { [[ $(state) == "$1" ]] || bad "change/state should be '$1', is '$(state)'"; }
no_leak() {
	local v rest=${all//"opi-tailscale: node $node"$'\n'/}
	for v in "$secret" "$authkey" "$host" "$user" sentineltag "${lan%/*}" "$ip" "$ip2" "$client" "$node" \
		host-node-key ctr-node-key stderr-sentinel response-body-sentinel sentinel-hostile; do
		[[ $rest != *"$v"* ]] || bad "the output holds a sentinel: $v"
	done
}
env_gone() { load; [[ ! -v W[f:$sd/change/env] ]] || bad "change/env still exists in state $(state)"; }
# the setup before the change runs again, and only it
old_host() {
	load
	[[ -n ${W[active:tailscaled]-} && -z ${W[masked:tailscaled]-} ]] || bad "the host tailscaled is not running again"
	[[ -n ${W[enabled:tailscaled]-} ]] || bad "the host tailscaled is not enabled again"
	[[ ${W[ctr:tailscale]-} != running ]] || bad "a container still runs next to the host tailscaled"
	[[ ${W[f:$hs]-} == host-node-key ]] || bad "the host state file is not back"
}
old_ctr() {
	load
	[[ ${W[ctr:tailscale]-} == running && ${W[cimg:tailscale]-} == "$img_old" ]] || bad "the previous container does not run"
	[[ ${W[f:$sd/state/tailscaled.state]-} == ctr-node-key ]] || bad "the previous node state is not back"
}
# new_setup IMAGE: the new container runs, the host daemon does not
new_setup() {
	load
	[[ ${W[ctr:tailscale]-} == running && ${W[cimg:tailscale]-} == "$1" ]] || bad "the new container does not run"
	[[ -z ${W[active:tailscaled]-} ]] || bad "the host tailscaled still runs"
}
# deploy IMAGE VERSION: a whole confirmed apply
deploy() {
	IN[IMAGE]=$1 IN[VERSION]=$2
	apply
	exits 0
	change
	exits 0
	confirm
	exits 0
}

# --- check writes nothing (AC-008, invariant 1) -----------------------------------------------------
for pi in host_pi ctr_pi; do
	t "check on $pi"
	all=""
	$pi
	unset 'IN[TAILSCALE_OAUTH_CLIENT_SECRET]'
	check
	exits 0
	no_writes
	says 'preflight pass'
	if [[ $pi == host_pi ]]; then
		says 'change takeover'
		says 'version deployed 1.104.1'
	else
		says 'change replace'
		says 'version deployed 1.106.1'
	fi
	says 'version target 1.106.7'
	[[ $calls == *"io_manifest|$img"* ]] || bad "check must ask the registry for the image"
	[[ $calls != *io_api_* ]] || bad "check has no secret and calls no API"
	[[ $(state) == "" ]] || bad "check left a change record"
	no_leak
done

# --- preflight, one case per code (AC-009, AC-026) --------------------------------------------------
# refused CODE: check and apply both end 10 with the one line, and apply changes nothing that runs.
refused() {
	check
	exits 10
	says "preflight fail $1"
	no_writes
	apply
	exits 10
	says "preflight fail $1"
	untouched
	[[ $calls != *io_api_* ]] || bad "a refused apply called the API"
	[[ $calls != *opi-tailscale-change* && $calls != *"|$timer"* ]] || bad "a refused apply armed or started a unit"
	[[ $calls != *"io_write|$sd/change/"* ]] || bad "a refused apply wrote a change record"
	no_leak
}
while IFS=' ' read -r code key value; do
	t "preflight $code ($key=$value)"
	all=""
	ctr_pi
	put "$key" "$value"
	refused "$code"
done <<'EOF'
arch arch x86_64
arch arch armv7l
tools missing:curl 1
tools missing:flock 1
tools missing:nft 1
tools missing:sshd 1
systemd nosystemd 1
tun notun 1
docker nodocker 1
cgroup nocgroup 1
disk free_docker 199
disk free_lib 199
disk free_docker garbage
image noimage 1
sshd pwauth no
tailnet-lock lockerr 1
EOF
for k in free_docker free_lib; do
	t "disk 200 MB on $k passes"
	ctr_pi
	put "$k" 200
	check
	exits 0
	says 'preflight pass'
done
t "disk is asked for Docker's data root and /var/lib"
ctr_pi
check
[[ $calls == *"io_free_mb|/srv/docker"* && $calls == *"io_free_mb|/var/lib"* ]] || bad "got: $(grep_calls io_free_mb)"
t "sshd is asked with the SSH user and the client address"
[[ $calls == *"io_sshd_config|$user|$client"* ]] || bad "got: $(grep_calls io_sshd_config)"
t "a pulled image that reports another version"
all=""
ctr_pi
put "imgver:$img" 1.106.6
apply
exits 10
says 'preflight fail version'
untouched
[[ $calls != *"|$timer"* ]] || bad "the timer was armed before the image was checked"
no_leak
t "lock on without a saved identity"
all=""
ctr_pi
put lockon 1
drop "f:$sd/state/tailscaled.state"
refused tailnet-lock
t "lock on with a saved identity passes"
ctr_pi
put lockon 1
check
exits 0
t "an earlier rollback-failed blocks"
all=""
ctr_pi
put "f:$sd/change/state" rollback-failed
put "f:$sd/change/id" 0123456789abcdef
apply
exits 10
says 'preflight fail rollback-failed'
untouched

for v in "--statedir=/x" "--port 1 --state=mem:" '--verbose 1' '--port' '--port=0x1' '--port 1;reboot' '$(reboot)'; do
	t "extra args refused: $v"
	all=""
	ctr_pi
	IN[OPI_TS_TAILSCALED_EXTRA_ARGS]=$v
	refused extra-args
done
for v in "--port 8806" "--port=8806" "--verbose=2" "--port=8806 --verbose=1"; do
	t "extra args accepted: $v"
	ctr_pi
	IN[OPI_TS_TAILSCALED_EXTRA_ARGS]=$v
	check
	exits 0
done

# --- inputs are validated again on the device (AC-018) ----------------------------------------------
bad_input() { # NAME VALUE
	t "input $1='${2//$'\n'/\\n}'"
	all=""
	ctr_pi
	IN[$1]=$2
	apply
	exits 10
	says "preflight fail input $1"
	untouched
	no_leak
	[[ $all != *evil* ]] || bad "the value was printed"
}
for v in "" tskey-auth-evil "tskey-client-evil x" $'tskey-client-evil\nx' evil; do bad_input TAILSCALE_OAUTH_CLIENT_SECRET "$v"; done
for v in "" evil 'tag:' 'tag:a,,tag:b' 'tag:a b' 'tag:evil",x' $'tag:a\nevil'; do bad_input OPI_TS_TAGS "$v"; done
for v in evil $net.63.0.1 $net.128.0.1 $net.64.256.1 $net.64.0 "$ip2;evil"; do bad_input OPI_TS_IP "$v"; done
for v in evil $net.64.0.0 $net.64.0.0/33 "$lan,evil" "$lan\"],evil"; do bad_input OPI_TS_ROUTES "$v"; done
for v in -evil 'evil host' 'evil"' evil.example "$(printf 'a%.0s' {1..64})"; do bad_input OPI_TS_HOSTNAME "$v"; done
for v in 2 yes evil; do bad_input OPI_TS_EXIT_NODE "$v"; done
for v in 0 65536 41641x evil; do bad_input OPI_TS_PORT "$v"; done
for v in "" "$repo:latest" "$repo:1.106.7" "$repo@sha256:$hex_a" "docker.io/evil/tailscale:1.106.7@sha256:$hex_a" \
	"$repo-evil:1.106.7@sha256:$hex_a" "sudtanj/tailscale:1.106.7@sha256:$hex_a" "$repo:1.106.7@sha256:${hex_a^^}" \
	"$repo:1.106.7@sha256:${hex_a:1}" "$repo:1.106.7@sha256:${hex_a}a" "$repo:1.106@sha256:$hex_a" \
	"$repo:1.1060.7@sha256:$hex_a" "$img " " $img" "$img"$'\n' "$img x"; do
	bad_input IMAGE "$v"
done
for v in "" 1.106 evil '1.106.7;evil'; do bad_input VERSION "$v"; done
# the tag of the image must be the requested version, whatever else is valid
for v in 1.106.6 2.106.7; do bad_input VERSION "$v"; done
t "image tag and version differ"
all=""
ctr_pi
IN[IMAGE]=$img_old
check
exits 10
says 'preflight fail input VERSION'
no_writes
[[ $calls != *io_manifest* ]] || bad "the registry was asked about a mismatched image"
t "image_re is the pin shape"
want_re='^docker\.io/sudtanj/tailscale:[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}@sha256:[0-9a-f]{64}$'
got=$(PATH='' "$BASH" -c 'source "$1"; printf %s "$image_re"' _ "$script" 2>&1)
[[ $got == "$want_re" ]] || bad "image_re is $got"
for v in "" evil "$client;evil" "$client evil"; do
	t "client address '$v'"
	all=""
	ctr_pi
	run apply "$v"
	exits 10
	says 'preflight fail input CLIENT_ADDR'
	untouched
done
t "optional values empty use their defaults"
ctr_pi
for k in OPI_TS_IP OPI_TS_ROUTES OPI_TS_HOSTNAME OPI_TS_TAILSCALED_EXTRA_ARGS OPI_TS_EXIT_NODE OPI_TS_PORT; do IN[$k]=""; done
apply
exits 0
change
exits 0
[[ $(get "f:$sd/tailscaled.json") == *"\"Hostname\": \"$host\""* ]] || bad "the hostname default is io_hostname"
[[ $(get "f:$sd/tailscaled.json") == *'"AdvertiseExitNode": true'* ]] || bad "the exit node default is on"
[[ $calls == *"|--port=41641"* ]] || bad "the port default is 41641"
[[ $(get "f:$sd/tailscaled.json") != *ServerURL* ]] || bad "ServerURL only when control_url is set"
[[ $calls != *io_manifest* ]] || bad "apply does not ask io_manifest"

# --- versions (AC-009, AC-033) ----------------------------------------------------------------------
t "older than the running one"
all=""
ctr_pi
IN[IMAGE]=$img_older IN[VERSION]=1.106.0
refused downgrade
t "equal version, another digest, replaces"
ctr_pi
deploy "$img" 1.106.7
IN[IMAGE]=$img_same
check
exits 0
says 'change replace'
t "the previous confirmed digest is accepted, any other older one refused"
all=""
ctr_pi
deploy "$img_old" 1.106.1
deploy "$img" 1.106.7
IN[IMAGE]=$img_older IN[VERSION]=1.106.0
apply
exits 10
says 'preflight fail downgrade'
untouched
IN[IMAGE]=$img_old IN[VERSION]=1.106.1
check
exits 0
says 'preflight pass'
apply
exits 0
change
exits 0
confirm
exits 0
new_setup "$img_old"
no_leak
t "confirm removes all but the current and previous confirmed image"
ctr_pi
deploy "$img" 1.106.7
deploy "$img_same" 1.106.7
[[ -n $(get "img:$img") && -n $(get "img:$img_same") && -z $(get "img:$img_old") ]] || bad "images left: $(io_images)"

# --- takeover and replace, the happy path, and a converged Pi (AC-010, invariant 4) -----------------
for pi in host_pi ctr_pi; do
	t "apply and confirm on $pi"
	all=""
	$pi
	apply
	exits 0
	says 'preflight pass'
	load
	[[ -n ${W[deadline]-} && -n ${W[enabled:opi-tailscale-boot]-} ]] || bad "the timer and the boot unit must be armed by apply"
	[[ -n ${W[active:opi-tailscale-change]-} ]] || bad "apply must start the change unit"
	(($(idx "io_pull|$img") > 0 && $(idx "io_docker_run|--rm|*") < $(idx "io_systemctl*$timer*"))) ||
		bad "the image is pulled and checked before the timer is armed"
	[[ ${W[m:$sd/change/env]-} == 600 && ${W[f:$sd/change/env]-} == *"$secret"* ]] || bad "change/env holds the secret, mode 600"
	[[ ${W[d:$sd]-} == 700 ]] || bad "$sd must be mode 700"
	[[ $(cid) =~ ^[0-9a-f]{16}$ ]] || bad "change/id: $(cid)"
	change
	exits 0
	is_state awaiting-confirm
	new_setup "$img"
	load
	if [[ $pi == host_pi ]]; then
		[[ -n ${W[masked:tailscaled]-} ]] || bad "the host tailscaled must be masked"
		[[ ${W[f:$hs]-} == host-node-key ]] || bad "the host state file is kept until confirmation"
		[[ ${W[f:$sd/state/tailscaled.state]-} == host-node-key ]] || bad "the node identity was not taken over"
	else
		local_prev=0
		for k in "${!W[@]}"; do [[ $k == cimg:* && $k != cimg:tailscale && ${W[$k]} == "$img_old" ]] && local_prev=1; done
		((local_prev)) || bad "the previous container is kept until confirmation"
	fi
	[[ -n ${W[img:$img]-} ]] || bad "the image was not pulled"
	status
	exits 0
	says "state awaiting-confirm change $(cid)"
	confirm
	exits 0
	says "state confirmed change $(cid)"
	is_state confirmed
	env_gone
	load
	[[ ! -v W[f:$sd/change/tailscaled.state.prev] ]] || bad "tailscaled.state.prev must be deleted at confirmed"
	[[ -z ${W[deadline]-} && -z ${W[enabled:opi-tailscale-boot]-} ]] || bad "confirm leaves the timer and boot unit disarmed"
	[[ ${W[f:$sd/confirmed]-} == *"$hex_a"* ]] || bad "confirmed lacks the digest"
	[[ -z ${W[sshon]-} && ${W[f:$sd/tailscaled.json]} == *'"RunSSHServer": false'* ]] ||
		bad 'the config must hold "RunSSHServer": false'
	[[ ${W[f:$sd/tailscaled.json]} != *AuthKey* ]] || bad "a node with state gets no auth key"
	[[ $calls != *io_api_authkey* ]] || bad "a node with state mints no key"
	if [[ $pi == ctr_pi ]]; then
		load
		for k in "${!W[@]}"; do [[ $k != ctr:* || $k == ctr:tailscale ]] || bad "leftover container ${k#ctr:}"; done
	fi
	no_leak

	t "second apply on a converged $pi changes nothing"
	apply
	exits 0
	says 'change none'
	untouched
	[[ $calls != *io_api_authkey* && $calls != *"io_docker_run|-d"* && $calls != *opi-tailscale-change* ]] ||
		bad "a converged Pi was changed: $(grep_calls io_docker_run)$(grep_calls io_api_)"
	check
	says 'change none'
	no_writes
done

t "a changed setting replaces the container"
ctr_pi
deploy "$img" 1.106.7
IN[OPI_TS_PORT]=41000
check
says 'change replace'

t "a new node logs in with a one-off key that leaves no trace"
all=""
base_world
save
inputs
deploy "$img" 1.106.7
load
[[ -n ${W[sawkey]-} ]] || bad "the key never reached the config"
for k in "${!W[@]}"; do [[ $k != f:* || ${W[$k]} != *"$authkey"* ]] || bad "the auth key stays in ${k#f:}"; done
no_leak

t "a converged node that got logged out is replaced, to log in again"
ctr_pi
deploy "$img" 1.106.7
put logged_out 1
check
says 'change replace'

# --- the daemon flags and the pre-change check (FR-006) ---------------------------------------------
t "exact docker run flags"
ctr_pi
IN[OPI_TS_TAILSCALED_EXTRA_ARGS]="--port 8806"
apply
pre=$(grep_calls 'io_docker_run|')
[[ $pre == "io_docker_run|--rm|--network|none|--cap-drop|ALL|--read-only|$img|--version; " ]] ||
	bad "pre-change check: $pre"
change
want="io_docker_run|-d|--name|tailscale|--label|tailscale-docker.spec=SPEC|--restart|unless-stopped|--network|host"
want+="|--device|/dev/net/tun:/dev/net/tun|--cap-drop|ALL|--cap-add|NET_ADMIN|--cap-add|NET_RAW"
want+="|--security-opt|no-new-privileges|--read-only|--tmpfs|/tmp:rw,noexec,nosuid,nodev,size=16m"
want+="|-v|$sd/state:/var/lib/tailscale|-v|/run/tailscale:/var/run/tailscale"
want+="|-v|$sd/tailscaled.json:/etc/tailscale/tailscaled.json:ro|--oom-score-adj|-500|--cpu-shares|512"
want+="|--memory|128m|--memory-swap|128m|--pids-limit|64|--log-driver|json-file|--log-opt|max-size=1m"
want+="|--log-opt|max-file=1|-e|GOMEMLIMIT=96MiB|-e|TS_TAILSCALED_EXTRA_ARGS=--port 8806"
want+="|$img|--config=/etc/tailscale/tailscaled.json|--port=41641"
got=$(grep_calls 'io_docker_run|-d')
got=${got%; }
[[ $got =~ tailscale-docker\.spec=([A-Za-z0-9]+) ]] && got=${got/"spec=${BASH_REMATCH[1]}"/spec=SPEC}
[[ $got == "$want" ]] || bad "daemon flags differ
 want $want
 got  $got"

# --- generated units and run.sh ---------------------------------------------------------------------
t "units"
ctr_pi
apply
load
u=/etc/systemd/system/opi-tailscale
[[ ${W[f:$u-change.service]-} == *RuntimeMaxSec=280* && ${W[f:$u-change.service]-} == *"$sd/run.sh change"* ]] ||
	bad "change unit: ${W[f:$u-change.service]-missing}"
[[ ${W[f:$u-rollback.service]-} == *"$sd/run.sh rollback"* ]] || bad "rollback service"
[[ ${W[f:$u-rollback.timer]-} == *OnActiveSec=300* ]] || bad "timer: ${W[f:$u-rollback.timer]-missing}"
[[ ${W[f:$u-rollback.timer]-} != *OnCalendar* ]] || bad "the timer must be monotonic"
[[ ${W[f:$u-boot.service]-} == *"$sd/run.sh rollback"* && ${W[f:$u-boot.service]-} == *WantedBy=* ]] || bad "boot unit"
t "no secret in units, run.sh or any file but change/env"
for k in "${!W[@]}"; do
	[[ $k != f:* || $k == "f:$sd/change/env" || ${W[$k]} != *"$secret"* ]] || bad "the secret is in ${k#f:}"
done
for k in "f:$u-change.service" "f:$u-rollback.service" "f:$u-rollback.timer" "f:$u-boot.service"; do
	for v in "$host" sentineltag "${lan%/*}" "$ip"; do [[ ${W[$k]-} != *"$v"* ]] || bad "${k#f:} holds $v"; done
done
t "run.sh parses and runs main"
run_sh=
[[ ${W[f:$sd/run.sh]-} != @side ]] || run_sh=$(<"$world.runsh")
[[ -n $run_sh ]] || bad "apply wrote no $sd/run.sh"
[[ $run_sh != *"$secret"* ]] || bad "run.sh holds the secret"
printf '%s\n' "$run_sh" >"$dir/$id.runsh"
"$BASH" -n "$dir/$id.runsh" || bad "run.sh does not parse"
[[ $run_sh == *'main ()'* && $run_sh == *'main "$@"'* ]] || bad 'run.sh must define main and call main "$@"'


# --- the legacy firewall, the CLI wrapper and identity recovery (FR-010) -----------------------------
t "a legacy FORWARD DROP policy lets tailscale0 through, now and after a reboot"
ctr_pi
put legacy /usr/sbin/iptables-legacy
apply
change
is_state awaiting-confirm
for v in '-i' '-o'; do
	[[ $calls == *"io_iptables|/usr/sbin/iptables-legacy|-w|10|-A|ts-docker-forward|$v|tailscale0|-j|ACCEPT"* ]] || bad "no $v rule"
done
[[ $(get "f:$sd/forward-rules") == *'ts-docker-forward -i tailscale0'* ]] || bad "no rules script for the boot unit"
[[ $calls == *'io_systemctl|enable|tailscale-docker-forward.service'* ]] || bad "the forward unit is not enabled"

t "a host without the CLI gets the wrapper"
ctr_pi
put missing:tailscale 1
apply
change
[[ $(get f:/usr/local/bin/tailscale) == *'docker exec -i tailscale tailscale'* ]] || bad "no wrapper"

t "a logged out node tries the saved identity, then a new key, then rolls back"
all=""
ctr_pi
put "f:$hs.moved-to-docker" original-node-key
put logged_out 1
apply
change
[[ $calls == *"io_cp|$hs.moved-to-docker|$sd/state/tailscaled.state"* ]] || bad "the saved identity was not tried"
[[ $calls == *io_api_authkey* ]] || bad "no new key was minted"
is_state rolled-back
old_ctr
no_leak

# --- identity recovery that succeeds (FR-010, FR-015) ------------------------------------------------
t "a logged out node comes back with the saved identity, no key"
all=""
ctr_pi
put "f:$hs.moved-to-docker" original-node-key
put deadkey ctr-node-key
apply
change
exits 0
is_state awaiting-confirm
[[ $(get "f:$sd/state/tailscaled.state") == original-node-key ]] || bad "the saved identity is not in use"
[[ $calls != *io_api_authkey* ]] || bad "a key was minted although the saved identity works"
confirm
exits 0
[[ -z $(get "f:$sd/state/tailscaled.state.before-recovery") ]] || bad "the copy of the dead node key stays"
[[ -z $(get deleted) ]] || bad "a machine was deleted although no address was asked for"
no_leak

t "a logged out node without a saved identity logs in with a new key"
all=""
ctr_pi
put deadkey ctr-node-key
put keyworks 1
apply
change
exits 0
is_state awaiting-confirm
[[ $calls == *io_api_authkey* && -n $(get sawkey) ]] || bad "no new key reached the config"
[[ $(get "f:$sd/tailscaled.json") != *AuthKey* ]] || bad "the auth key stays in the config"
no_leak

t "the saved identity that holds the wanted address is recovered; the replaced machine goes at confirm"
all=""
ctr_pi
put "f:$hs.moved-to-docker" original-node-key
put "ip:original-node-key" "$ip2"
put "node:original-node-key" nORIGINAL
IN[OPI_TS_IP]=$ip2
apply
change
exits 0
is_state awaiting-confirm
[[ $(get "f:$sd/state/tailscaled.state") == original-node-key ]] || bad "the saved identity is not in use"
[[ -z $(get deleted) ]] || bad "deleted before the confirmation"
confirm
[[ $(get deleted) == " $node" ]] || bad "deleted '$(get deleted)', expected the replaced node"
no_leak

t "a saved identity with another address is put back"
all=""
ctr_pi
put "f:$hs.moved-to-docker" original-node-key
IN[OPI_TS_IP]=$ip2
apply
change
exits 0
is_state awaiting-confirm
[[ $(get "f:$sd/state/tailscaled.state") == ctr-node-key ]] || bad "the running identity was not put back"
confirm
[[ -z $(get deleted) ]] || bad "deleted '$(get deleted)'"
no_leak

# --- kernel settings (FR-010) ------------------------------------------------------------------------
conf=/etc/sysctl.d/99-tailscale.conf
t "accept_ra and strict rp_filter are loosened, and stay so on the next deploy"
ctr_pi
put sys:net.ipv6.conf.all.forwarding 0
put sys:net.ipv6.conf.end0.accept_ra 1
put sys:net.ipv4.conf.all.rp_filter 1
deploy "$img" 1.106.7
IN[OPI_TS_PORT]=41000
deploy "$img" 1.106.7
for v in 'net.ipv6.conf.end0.accept_ra = 2' 'net.ipv4.conf.all.rp_filter = 2' 'net.ipv4.ip_forward = 1' \
	'net.ipv6.conf.all.forwarding = 1'; do
	[[ $'\n'$(get "f:$conf")$'\n' == *$'\n'"$v"$'\n'* ]] || bad "sysctl file lacks '$v'"
done
t "accept_ra 0 and loose rp_filter are left alone"
ctr_pi
put sys:net.ipv6.conf.end0.accept_ra 0
put sys:net.ipv4.conf.all.rp_filter 2
apply
change
[[ $(get "f:$conf") == *ip_forward* && $(get "f:$conf") != *accept_ra* && $(get "f:$conf") != *rp_filter* ]] ||
	bad "sysctl file: $(get "f:$conf")"
t "no exit node and no routes: no kernel setting and no firewall rule"
ctr_pi
IN[OPI_TS_EXIT_NODE]=0 IN[OPI_TS_ROUTES]=""
put legacy /usr/sbin/iptables-legacy
apply
change
is_state awaiting-confirm
[[ $calls != *io_sysctl_apply* && $calls != *io_iptables* && $calls != *io_legacy_drop* ]] || bad "forwarding was set up"

# --- the generated firewall script and CLI wrapper, executed -----------------------------------------
t "the boot firewall script inserts its jump once"
ctr_pi
put legacy fakeipt
apply
change
rules=$(get "f:$sd/forward-rules")
got=$("$BASH" -c 'jumped=0 n=0
fakeipt() {
	case "$*" in
	*-C\ FORWARD*) ((jumped)) ;;
	*-I\ FORWARD*) jumped=1; ((n++)); : ;;
	*) : ;;
	esac
}
( eval "$1" ) || echo first-failed
jumped=0 n=0
eval "${1%$'\''\nexit $rc'\''}"
eval "${1%$'\''\nexit $rc'\''}"
echo "inserts $n rc $rc"' _ "$rules" 2>&1)
[[ $got == 'inserts 1 rc 0' ]] || bad "got: $got"
"$BASH" -c 'fakeipt() { [[ $* != *-A\ * ]]; }; eval "$1"' _ "$rules" && bad "a failed rule must fail the unit"
t "the wrapper runs the CLI in the container, through sudo when not root"
ctr_pi
put missing:tailscale 1
apply
change
wrapper=$(get f:/usr/local/bin/tailscale)
for uid in 0 1000; do
	got=$("$BASH" -c 'exec() { echo "$*"; exit 0; }; id() { echo "$U"; }; U=$1 w=$2; set -- status; eval "$w"' _ "$uid" "$wrapper" 2>&1)
	want='docker exec -i tailscale tailscale status'
	((uid == 0)) || want="sudo $want"
	[[ $got == "$want" ]] || bad "uid $uid runs: $got"
done

# --- routes the control server does not approve ------------------------------------------------------
t "unapproved routes are reported by status"
all=""
ctr_pi
deploy "$img" 1.106.7
put noapprove 1
settings
exits 0
says 'change settings'
change
is_state awaiting-confirm
status
says 'warn routes-not-approved'
no_leak

# --- rollback restores the files the new daemon rewrote (AC-011, AC-012) -----------------------------
for pi in host_pi ctr_pi; do
	t "$pi: rollback brings back the old node state and config"
	$pi
	json=$(get "f:$sd/tailscaled.json")
	apply
	change
	put "f:$sd/state/tailscaled.state" rewritten-by-the-new-daemon
	tick 301
	is_state rolled-back
	load
	if [[ $pi == host_pi ]]; then
		[[ ! -v W[f:$sd/state/tailscaled.state] && ! -v W[f:$sd/tailscaled.json] ]] || bad "the container's state or config stays on a host install"
	else
		[[ ${W[f:$sd/state/tailscaled.state]-} == ctr-node-key ]] || bad "the old node state is not back"
		[[ ${W[f:$sd/tailscaled.json]-} == "$json" ]] || bad "the old config is not back: ${W[f:$sd/tailscaled.json]-missing}"
	fi
done

# --- what a damaged or half finished record may not do (FR-013, FR-022) ------------------------------
t "power loss right after the confirmation: the boot unit drops the secret and keeps the change"
ctr_pi
apply
change
put "f:$sd/change/state" confirmed
rollback
exits 0
env_gone
is_state confirmed
new_setup "$img"
t "a damaged change record prints nothing outside the grammar"
all=""
ctr_pi
put "f:$sd/change/state" confirmed
put "f:$sd/change/id" sentinel-hostile
put "f:$sd/change/warn" $'sentinel-hostile\napi-failed\n::add-mask::sentinel-hostile'
status
says 'state confirmed'
says 'warn api-failed'
silent_on sentinel

# --- daemon never ready (AC-011) --------------------------------------------------------------------
for pi in host_pi ctr_pi; do
	t "daemon never ready on $pi"
	all=""
	$pi
	put "badimg:$img" 1
	apply
	exits 0
	change
	exits 11
	is_state rolled-back
	env_gone
	if [[ $pi == host_pi ]]; then old_host; else old_ctr; fi
	load
	((${W[slept]:-0} < 280)) || bad "the readiness wait (${W[slept]} s) is over the unit's 280 s"
	status
	exits 11
	says "state rolled-back change $(cid)"
	no_leak
done
for f in nolink nonft badroutes nosysctl; do
	t "local check $f fails before awaiting-confirm"
	ctr_pi
	put "$f" 1
	apply
	change
	exits 11
	is_state rolled-back
	old_ctr
done

# --- the deadline (AC-012, invariant 3) -------------------------------------------------------------
for pi in host_pi ctr_pi; do
	t "$pi confirmed at 299 s stays"
	$pi
	apply
	change
	tick 299
	is_state awaiting-confirm
	confirm
	exits 0
	tick 2
	is_state confirmed
	new_setup "$img"
	rollback
	exits 0
	is_state confirmed
	new_setup "$img"

	t "$pi not confirmed by 301 s rolls back although the daemon is Running"
	all=""
	$pi
	apply
	change
	tick 301
	is_state rolled-back
	env_gone
	confirm
	exits 11
	is_state rolled-back
	if [[ $pi == host_pi ]]; then old_host; else old_ctr; fi
	no_leak
done

# --- a failure after each step of change (AC-011, AC-013, invariant 2) ------------------------------
# the six pi x failure kinds run side by side, each with its own fake Pi: run one after another they take minutes
sweep() { # pi how
	local n=0
	world=$dir/$id.world.$1.$2 log=$dir/$id.log.$1.$2 outf=$dir/$id.out.$1.$2
	WORLD=$world LOG=$log
	while ((n < 60)); do
		((n++))
		t "$1: step $n of change, $2"
		$1
		apply
		FAIL_AT=$n FAIL_HOW=$2
		change
		unset FAIL_AT FAIL_HOW
		((${W[steps]:-0} >= n)) || break
		tick 301
		load
		case $(state) in
		rolled-back)
			env_gone
			if [[ $1 == host_pi ]]; then old_host; else old_ctr; fi
			;;
		rollback-failed) env_gone ;;
		*) bad "ended in state '$(state)'" ;;
		esac
	done
	t "$1: change has a sane number of steps ($2)"
	((n > 2 && n < 60)) || bad "$n"
	exit "$fail"
}
pids=()
for pi in host_pi ctr_pi; do
	for how in skip after die; do
		sweep "$pi" "$how" &
		pids+=($!)
	done
done
for p in "${pids[@]}"; do wait "$p" || fail=1; done

# --- power loss, a stuck unit, a failed rollback (AC-013) -------------------------------------------
for pi in host_pi ctr_pi; do
	for at in 2 4 6; do
		t "$pi: reboot after step $at"
		$pi
		apply
		FAIL_AT=$at FAIL_HOW=die
		change
		unset FAIL_AT FAIL_HOW
		boot
		is_state rolled-back
		env_gone
		if [[ $pi == host_pi ]]; then old_host; else old_ctr; fi
	done
	t "$pi: reboot while awaiting confirmation"
	$pi
	apply
	change
	boot
	is_state rolled-back
	if [[ $pi == host_pi ]]; then old_host; else old_ctr; fi
done
t "rollback stops a stuck change unit before it takes the lock"
ctr_pi
apply
put stuck 1
rollback
exits 11
a=$(idx 'io_systemctl|*stop*opi-tailscale-change*') b=$(idx 'io_lock')
((a > 0 && b > a)) || bad "stop at call $a, lock at call $b"
old_ctr
t "arming the timer fails: nothing is changed"
ctr_pi
put nounit:opi-tailscale-rollback.timer 1
apply
[[ $rc != 0 ]] || bad "apply must fail"
untouched
[[ -z $(get active:opi-tailscale-change) ]] || bad "the change unit was started without a timer"
env_gone
for pi in host_pi ctr_pi; do
	t "$pi: rollback fails"
	all=""
	$pi
	apply
	change
	put nostart 1
	tick 301
	is_state rollback-failed
	env_gone
	load
	[[ -v W[f:$sd/change/tailscaled.state.prev] ]] || bad "the saved state must stay"
	status
	exits 12
	apply
	exits 10
	says 'preflight fail rollback-failed'
	no_leak
done

# --- confirm (AC-012) -------------------------------------------------------------------------------
t "confirm: rename and sync before the timer is disarmed"
ctr_pi
apply
change
confirm
w=$(idx "io_write|$sd/change/state.tmp|*") m=$(idx "io_mv|$sd/change/state.tmp|$sd/change/state")
s1=0 s2=0 n=0
while IFS= read -r l; do
	((n++))
	[[ $l != io_sync ]] && continue
	((n > w && n < m)) && s1=$n
	((n > m && s2 == 0)) && s2=$n
done <<<"$calls"
d=$(idx "io_systemctl|*@(stop|disable)*opi-tailscale-rollback.timer*")
((w > 0 && m > w && s1 > 0 && s2 > 0 && d > s2)) || bad "write $w sync $s1 rename $m sync $s2 disarm $d"
(($(idx io_lock) > 0 && $(idx io_lock) < w)) || bad "confirm takes the lock first"
t "confirm with a wrong ID"
ctr_pi
apply
change
confirm 0123456789abcdef
exits 13
is_state awaiting-confirm
[[ -n $(get deadline) ]] || bad "a wrong ID disarmed the timer"
for v in "" evil "$(cid)x" '../../x'; do
	confirm "$v"
	[[ $rc != 0 ]] || bad "confirm '$v' succeeded"
	is_state awaiting-confirm
done
silent_on evil
t "confirm while still changing"
ctr_pi
apply
confirm
[[ $rc != 0 ]] || bad "confirmed a change that has not finished"
is_state changing
t "status with no change"
ctr_pi
status
exits 0
says 'state idle'
no_writes

# --- two runs (AC-015, AC-027) ----------------------------------------------------------------------
for phase in changing awaiting-confirm; do
	for mode in apply settings ip; do
		t "$mode while a change is $phase"
		ctr_pi
		apply
		[[ $phase == changing ]] || change
		first=$(cid)
		run "$mode" "$client"
		exits 13
		says "state $phase change $first"
		[[ $(cid) == "$first" && $(state) == "$phase" ]] || bad "the second run changed the record"
		untouched
		[[ $calls != *"io_write|$sd/change/"* && $calls != *"io_systemctl|"@(start|restart)"|"* ]] || bad "the second run started something"
	done
done
t "apply while another holds the lock"
ctr_pi
put lock_busy 1
apply
exits 13
no_writes

# --- tags, routes and the address (AC-014, AC-024, AC-025) ------------------------------------------
# tagged_pi: an image change already confirmed; the next phase asks for another tag, approval and address
tagged_pi() {
	ctr_pi
	deploy "$img" 1.106.7
	put approved "$lan"
	IN[OPI_TS_TAGS]=tag:newtag
	all=""
}
t "settings change is kept after its own confirm"
tagged_pi
first=$(cid)
settings
exits 0
says 'change settings'
[[ $(cid) != "$first" ]] || bad "settings needs its own change ID"
change
is_state awaiting-confirm
confirm
exits 0
[[ $(get tags) == tag:newtag && $(get approved) == *"$lan"* && $(get approved) == *0.0.0.0/0* && $(get approved) == *::/0* ]] ||
	bad "tags $(get tags) routes $(get approved)"
env_gone
settings
says 'change none'
[[ $calls != *_set* ]] || bad "converged settings called the API"
no_leak
t "settings change without confirm is restored"
tagged_pi
settings
change
tick 301
is_state rolled-back
[[ $(get tags) == "$tag" && $(get approved) == "$lan" ]] || bad "tags $(get tags) routes $(get approved)"
new_setup "$img"
env_gone
no_leak
t "settings with a failing API"
tagged_pi
put apidown 1
settings
change
status
[[ $all == *'opi-tailscale: warn api-failed'* ]] || bad "no warn api-failed"
new_setup "$img"
no_leak
t "an untagged node is not tagged"
tagged_pi
drop tags
settings
exits 0
says 'warn untagged-node'
[[ $calls != *io_api_tags_set* ]] || bad "tagged an untagged node"
no_leak

# ip_pi: converged apart from the address
ip_pi() {
	ctr_pi
	deploy "$img" 1.106.7
	IN[OPI_TS_IP]=$ip2
	all=""
}
t "apply does not touch the address"
ip_pi
apply
[[ $calls != *io_api_ip_set* && $(get ip) == "$ip" ]] || bad "apply changed the address"
t "IP change is kept after its own confirm"
ip_pi
ipmode
exits 0
says 'change ip'
change
[[ $(get ip) == "$ip2" ]] || bad "the address was not changed"
is_state awaiting-confirm
confirm
exits 0
tick 301
[[ $(get ip) == "$ip2" ]] || bad "a confirmed address was reverted"
no_leak
t "IP change without confirm restores the address"
ip_pi
ipmode
change
tick 301
is_state rolled-back
[[ $(get ip) == "$ip" ]] || bad "address is $(get ip)"
env_gone
no_leak
t "address taken by another machine"
ip_pi
put "holder:$ip2" "nOTHER othername true"
ipmode
says 'warn ip-taken'
says 'change none'
[[ $calls != *io_api_ip_set* && $calls != *io_api_delete* && $(get ip) == "$ip" ]] || bad "touched the other machine"
silent_on othername
no_leak
for holder in "nOTHER othername false" "nOTHER $host true"; do
	t "address held by '$holder' is left alone"
	ip_pi
	put "holder:$ip2" "$holder"
	ipmode
	says 'warn ip-taken'
	[[ $calls != *io_api_delete* ]] || bad "deleted a machine that is not this Pi's offline leftover"
done
t "this Pi's offline leftover is removed"
ip_pi
put "holder:$ip2" "nOLD $host false $tag"
ipmode
change
[[ $(get deleted) == " nOLD" && $(get ip) == "$ip2" ]] || bad "deleted '$(get deleted)', ip $(get ip)"
t "API refuses the address"
ip_pi
put iprefused 1
ipmode
change
seen=$out
status
seen+=$'\n'$out
[[ $seen == *'opi-tailscale: warn ip-refused'* ]] || bad "ip-refused reaches neither the unit's output nor status"
[[ $seen == *'warn ip-refused'* && $out == *'warn ip-refused'* ]] || bad "status must report ip-refused: the journal is not read"
[[ $(get ip) == "$ip" ]] || bad "address changed"
no_leak
t "a node ID that does not match the pattern is never used"
ip_pi
put node 'evil/../x'
ipmode
change
[[ $calls != *evil* ]] || bad "an unchecked node ID reached an io_* call: $(grep_calls evil)"

# --- warnings (AC-028, AC-029) ----------------------------------------------------------------------
while IFS=' ' read -r key value warn; do
	t "warn $warn ($key)"
	all=""
	host_pi
	put "$key" "$value"
	check
	says "warn $warn"
	exits 0
	apply
	says "warn $warn"
	change
	exits 0
	[[ $(get "f:$sd/tailscaled.json") == *'"RunSSHServer": false'* ]] || bad "SSH must be off"
	no_leak
done <<'EOF'
serve {"TCP":{"443":{"HTTPS":true}}} serve-configured
ssh true ssh-enabled
quad100 1 quad100-dns
EOF
t "no warning on a clean host"
host_pi
check
silent_on warn

# --- only Self names this node ------------------------------------------------------------------------
t "IDs of other nodes in status are not taken for this node's"
tagged_world() {
	ctr_pi
	deploy "$img" 1.106.7
	put approved "$lan"
	IN[OPI_TS_TAGS]=tag:newtag
}
all=""
tagged_world
put exitid nEXITNODE
settings
says 'change settings'
change
is_state awaiting-confirm
[[ $(state) == awaiting-confirm && $calls == *"io_api_tags_set|$node|"* && $calls != *nEXITNODE* ]] ||
	bad "another node's ID was used: $(grep_calls io_api_)"
no_leak

# --- the lock -----------------------------------------------------------------------------------------
t "the lock file is where only root can create it"
got=$(PATH='' "$BASH" -c 'source "$1"; printf "%s\n" "$LOCK_FILE"; declare -f io_lock' _ "$script" 2>&1)
[[ ${got%%$'\n'*} == /run/opi-tailscale.lock && $got == *'umask 077'*'exec 9> "$LOCK_FILE"'* ]] || bad "got: $got"
t "the lock is taken under umask 077, which is then put back"
got=$(PATH='' "$BASH" -c 'source "$1"; LOCK_FILE=$2; mode=apply; flock() { :; }
exec() { umask; command exec "$@"; }; umask 022; io_lock; umask' _ "$script" "$dir/$id.lock" 2>&1)
[[ $got == $'0077\n0022' ]] || bad "got: ${got//$'\n'/ | }"

# --- a pending Honeygain change makes this script busy too (023 AC-021) -------------------------------
for v in changing awaiting-confirm; do
	for mode in apply settings ipmode; do
		t "$mode is busy while a Honeygain change is $v"
		all=""
		ctr_pi
		IN[OPI_TS_IP]=$ip2
		put "f:/var/lib/honeygain-deploy/change/state" "$v"
		"$mode"
		exits 13
		untouched
		[[ $calls != *io_api_* && $calls != *opi-tailscale-change* && $calls != *"io_write|$sd/change/"* ]] ||
			bad "a change was started next to Honeygain's"
		no_leak
	done
done
for v in confirmed rolled-back rollback-failed; do
	t "a finished Honeygain change ($v) does not block apply"
	ctr_pi
	put "f:/var/lib/honeygain-deploy/change/state" "$v"
	apply
	exits 0
done

# --- a pending PacketStream change makes this script busy too (024 AC-029) ---------------------------
for v in changing awaiting-confirm; do
	for mode in apply settings ipmode; do
		t "$mode is busy while a PacketStream change is $v"
		all=""
		ctr_pi
		IN[OPI_TS_IP]=$ip2
		put "f:/var/lib/packetstream-deploy/change/state" "$v"
		"$mode"
		exits 13
		untouched
		[[ $calls != *io_api_* && $calls != *opi-tailscale-change* && $calls != *"io_write|$sd/change/"* ]] ||
			bad "a change was started next to PacketStream's"
		no_leak
	done
done
for v in confirmed rolled-back rollback-failed; do
	t "a finished PacketStream change ($v) does not block apply"
	ctr_pi
	put "f:/var/lib/packetstream-deploy/change/state" "$v"
	apply
	exits 0
done

# --- the secret on disk -------------------------------------------------------------------------------
t "the secret is written only after the rollback is armed"
ctr_pi
apply
a=$(idx "io_systemctl|restart|$timer") b=$(idx "io_write|$sd/change/env|*")
((a > 0 && b > a)) || bad "timer start at call $a, env written at call $b"
t "confirm retires, then drops the secret, then disarms"
change
confirm
a=$(idx 'io_rmi|*') b=$(idx "io_rm|$sd/change/env*") c=$(idx "io_systemctl|stop|$timer")
((a > 0 && b > a && c > b)) || bad "retire $a, rm env $b, disarm $c"
t "rollback drops the secret, then disarms"
ctr_pi
apply
change
rollback
a=$(idx "io_rm|$sd/change/env") c=$(idx "io_systemctl|stop|$timer")
((a > 0 && c > a)) || bad "rm env $a, disarm $c"
for left in confirmed rolled-back rollback-failed none; do
	for mode in check status apply confirm; do
		t "a secret left behind with state $left goes at the start of $mode"
		ctr_pi
		put "f:$sd/change/env" "secret=$secret"
		# refuses apply before it can start a change of its own
		put arch x86_64
		[[ $left == none ]] || put "f:$sd/change/state" "$left"
		run "$mode" "$client"
		[[ -z $(get "f:$sd/change/env") ]] || bad "change/env stays"
	done
done
t "status leaves the secret of a pending change"
ctr_pi
apply
status
[[ -n $(get "f:$sd/change/env") ]] || bad "change/env of a pending change was deleted"

# --- another device's address ------------------------------------------------------------------------
for held in "" tag:other "$tag,tag:other"; do
	t "a device of the same name with tags '$held' is not this Pi's leftover"
	ip_pi
	put "holder:$ip2" "nOTHER $host false $held"
	ipmode
	says 'warn ip-taken'
	[[ $calls != *io_api_delete* ]] || bad "deleted it"
done

# --- no second copy of a node key after a rollback ---------------------------------------------------
t "the copy made during identity recovery goes with the rollback"
ctr_pi
put "f:$hs.moved-to-docker" original-node-key
put deadkey ctr-node-key
put nolink 1
apply
change
is_state rolled-back
[[ -z $(get "f:$sd/state/tailscaled.state.before-recovery") ]] || bad "the copy stays"

# --- docker fails during the restore -----------------------------------------------------------------
t "docker fails during restore: the host tailscaled still comes back, and boot tries again"
all=""
host_pi
apply
change
put norm 1
tick 301
is_state rollback-failed
[[ $calls == *'io_systemctl|unmask|tailscaled'* && $calls == *'io_systemctl|enable|--now|tailscaled'* ]] ||
	bad "the host tailscaled was not unmasked and started: $(grep_calls io_systemctl)"
[[ -n $(get active:tailscaled) ]] || bad "the host tailscaled does not run"
[[ -n $(get enabled:opi-tailscale-boot) ]] || bad "the boot unit must stay to retry"
env_gone
drop norm
boot
is_state rolled-back
old_host
[[ -z $(get enabled:opi-tailscale-boot) ]] || bad "the boot unit stays after a good rollback"
no_leak
t "docker fails during restore of a container: the new one is not started, the retry restores"
ctr_pi
apply
change
put norm 1
tick 301
is_state rollback-failed
[[ $(get ctr:tailscale) != running ]] || bad "the unconfirmed container was started again"
drop norm
boot
is_state rolled-back
old_ctr

# --- a result that cannot be written -----------------------------------------------------------------
t "nothing is cleaned up until the rollback result is on disk"
ctr_pi
apply
change
put nomv 1
rollback
[[ $(state) == awaiting-confirm && -n $(get "f:$sd/change/env") ]] || bad "state $(state), env dropped"
[[ -n $(get "f:$sd/change/tailscaled.state.prev") && -n $(get enabled:opi-tailscale-boot) ]] ||
	bad "cleaned up or disarmed without a result"
drop nomv
rollback
is_state rolled-back

# --- API calls whose answer is lost ------------------------------------------------------------------
for kind in tags routes; do
	t "$kind applied but reported as failed is undone"
	all=""
	tagged_world
	put "lie:$kind" 1
	settings
	change
	exits 11
	is_state rolled-back
	[[ $(get tags) == "$tag" && $(get approved) == "$lan" ]] || bad "tags $(get tags) routes $(get approved)"
	no_leak
done
t "an address change reported as failed but applied is undone"
ip_pi
put lie:ip 1
ipmode
change
tick 301
is_state rolled-back
[[ $(get ip) == "$ip" ]] || bad "address is $(get ip)"
t "a refused address leaves nothing to undo"
ip_pi
put iprefused 1
ipmode
change
tick 301
is_state rolled-back
[[ $calls != *io_api_ip_set* ]] || bad "set the address the node already has"
t "rollback retries the API"
tagged_world
settings
change
put flaky 2
tick 301
is_state rolled-back
[[ $(get tags) == "$tag" ]] || bad "tags $(get tags)"
t "rollback gives up after three attempts per call and keeps the markers"
tagged_world
settings
change
put apidown 1
tick 301
is_state rollback-failed
n=0
while IFS= read -r l; do [[ $l != io_api_tags_set* ]] || ((n++)); done <<<"$calls"
((n == 3)) || bad "$n attempts"
[[ -n $(get "f:$sd/change/did-tags") && -n $(get "f:$sd/change/did-routes") ]] || bad "a marker is gone"
env_gone

# --- IPv6 routes must be written the way tailscale reports them ---------------------------------------
for v in FD00::/64 fd00:0::/64 fd00:0db8::/32 fd00:0:0:0:0:0:0:1/128 fd00::0:1/128 \
	2001:db8:0:0:1::1/128 2001:db8::0:1:0:0:1/128 1:2:3:4:5:6:7/128 1:2:3:4:5:6:7::8/128 1:2:3:4:5:6:7::/128; do
	bad_input OPI_TS_ROUTES "$v"
done
for v in ::/0 fd00::/8 fd00:0:0:1::/64 fd00::1/128 2001:db8::1:0:0:1/128 2001:db8:0:1:1:1:1:1/128 2001:0:0:1::1/128 "$lan,fd00::/64"; do
	t "IPv6 route $v is accepted"
	ctr_pi
	IN[OPI_TS_ROUTES]=$v
	check
	exits 0
done

# --- a converged node gets its kernel settings and firewall rules back --------------------------------
t "second apply on a converged node reapplies sysctls and legacy rules"
ctr_pi
put legacy /usr/sbin/iptables-legacy
deploy "$img" 1.106.7
drop sys:net.ipv4.ip_forward
first=""
for n in 1 2; do
	apply
	exits 0
	says 'change none'
	untouched
	[[ $calls == *'io_sysctl_apply|'* && $calls == *'io_iptables|/usr/sbin/iptables-legacy|-w|10|-A|'* ]] ||
		bad "not reapplied"
	[[ $calls != *opi-tailscale* && $calls != *"io_docker_run|-d"* ]] || bad "started a change"
	got=$(get "f:$sd/forward-rules")$(get f:/etc/sysctl.d/99-tailscale.conf)
	[[ -z $first || $got == "$first" ]] || bad "the second run wrote other rules"
	first=$got
done
[[ $(get sys:net.ipv4.ip_forward) == 1 ]] || bad "ip_forward is not back"

# --- a client that may not write ---------------------------------------------------------------------
# put apidown would fail the reads too; here only the writes are refused, as a 403 does
for kind in tags routes; do
	t "$kind refused forward and back: nothing changed, so the rollback still succeeds"
	all=""
	tagged_world
	[[ $kind == tags ]] || IN[OPI_TS_TAGS]=$tag
	put "ro:$kind" 1
	settings
	change
	exits 11
	is_state rolled-back
	[[ $calls == *"io_api_${kind}_set"*"io_api_${kind}_set"* ]] || bad "the old value must be written before it is compared"
	env_gone
	no_leak
done

# --- docker cannot remove the new container ----------------------------------------------------------
t "the previous container runs under its other name when the new one cannot be removed"
ctr_pi
apply
change
put norm 1
rollback
exits 12
is_state rollback-failed
[[ $(get ctr:tailscale-previous) == running && $(get ctr:tailscale) != running ]] ||
	bad "previous $(get ctr:tailscale-previous), new $(get ctr:tailscale)"
drop norm
boot
is_state rolled-back
old_ctr

# --- a reapply that fails on a converged node ---------------------------------------------------------
t "a failed sysctl reapply still sets the firewall rules, warns and exits 1"
all=""
ctr_pi
put legacy /usr/sbin/iptables-legacy
deploy "$img" 1.106.7
put sysfail 1
apply
exits 1
says 'warn settings-not-applied'
[[ $calls == *'io_iptables|/usr/sbin/iptables-legacy|-w|10|-A|'* ]] || bad "the firewall rules were skipped"
no_leak

# --- the timer survives a result that cannot be written ----------------------------------------------
t "an unwritten rollback result arms the timer again"
ctr_pi
apply
change
put nomv 1
tick 301
[[ $calls == *"io_systemctl|restart|$timer"* && -n $(get deadline) ]] || bad "the timer was not armed again"
drop nomv
tick 301
is_state rolled-back
old_ctr

# --- disarming only under the lock -------------------------------------------------------------------
t "rollback with nothing pending leaves the timer alone while another run holds the lock"
ctr_pi
put lock_busy 1
rollback
exits 13
[[ $calls != *io_systemctl* ]] || bad "disarmed without the lock: $(grep_calls io_systemctl)"
t "a change recorded while rollback waits for the lock is left alone"
ctr_pi
apply
put "f:$sd/change/state" confirmed
# a confirmed change has no secret left, so the start of the run takes no lock of its own
drop "f:$sd/change/env"
put onlock changing
rollback
[[ $rc == 0 || $rc == 13 ]] || bad "exit $rc"
is_state changing
untouched
[[ $calls != *io_systemctl* ]] || bad "touched the units of the new change: $(grep_calls io_systemctl)"
[[ -n $(get deadline) && -n $(get enabled:opi-tailscale-boot) ]] || bad "the new change lost its timer or boot unit"

# --- never two daemons ---------------------------------------------------------------------------------
t "the previous container is not started while the new one still runs"
ctr_pi
apply
change
put norm 1
put nostop 1
rollback
exits 12
[[ $(get ctr:tailscale) == running && $(get ctr:tailscale-previous) != running ]] ||
	bad "new $(get ctr:tailscale), previous $(get ctr:tailscale-previous)"

t "a previous container left by an earlier run is not what a rollback brings back"
ctr_pi
put ctr:tailscale-previous exited
put cimg:tailscale-previous "$img_same"
apply
# the change unit never ran, so nothing renamed the running container
tick 301
is_state rolled-back
old_ctr

# --- the status the daemon reports can lag behind the control server ----------------------------------
t "tags that were set are written back although the daemon still reports the old ones"
tagged_world
settings
change
put seentags "$tag"
tick 301
is_state rolled-back
[[ $(get tags) == "$tag" ]] || bad "tags $(get tags)"
t "an address that was set is written back although the daemon still reports the old one"
ip_pi
ipmode
change
[[ $(get ip) == "$ip2" ]] || bad "the address was not set: $(get ip)"
put seenip "$ip"
tick 301
is_state rolled-back
[[ $(get ip) == "$ip" ]] || bad "address is $(get ip)"
t "tags whose answer was lost are written back although the daemon still reports the old ones"
tagged_world
put lie:tags 1
put seentags "$tag"
settings
change
exits 11
is_state rolled-back
[[ $(get tags) == "$tag" ]] || bad "tags $(get tags)"
t "routes whose answer was lost are written back although the control server still reports the old ones"
tagged_world
IN[OPI_TS_TAGS]=$tag
put lie:routes 1
put seenroutes "$lan"
settings
change
exits 11
is_state rolled-back
[[ $(get approved) == "$lan" ]] || bad "routes $(get approved)"

# --- status names this node, so the job can check a changed identity (S6) ------------------------------
t "status reports this node's ID"
ctr_pi
status
says "node $node"
t "status reports no node ID that does not match the pattern"
ctr_pi
put node 'n sentinel;x'
status
[[ $out != *'opi-tailscale: node'* ]] || bad "printed: $out"
says 'state idle'

# --- the window between arming and writing the secret -------------------------------------------------
for phase in image settings; do
	t "power lost after arming, before the secret is written: $phase"
	if [[ $phase == image ]]; then
		ctr_pi
		apply
	else
		tagged_world
		settings
	fi
	drop "f:$sd/change/env"
	boot
	is_state rolled-back
	[[ $calls != *io_api_*_set* ]] || bad "wrote to the control server although nothing had changed"
	[[ $phase != image ]] || old_ctr
done

# --- the secret and the terminal states -------------------------------------------------------------
t "the OAuth secret is not exported to commands"
ctr_pi
printf '%s\n' 'io_arch() { [[ ${OPI_IN_TAILSCALE_OAUTH_CLIENT_SECRET@a} != *x* ]] || echo EXPORTED >>"$LOG"; echo aarch64; }' >"$dir/$id.probe"
saved=$(<"$stubs")
printf '%s\n%s\n' "$saved" "$(<"$dir/$id.probe")" >"$stubs"
apply
printf '%s\n' "$saved" >"$stubs"
[[ $calls != *EXPORTED* ]] || bad "child processes inherit the secret"

# --- hostile command output (AC-016, invariant 5) ---------------------------------------------------
# run() checks every line against the grammar
for pi in host_pi ctr_pi; do
	t "hostile output on $pi"
	all=""
	$pi
	put hostile 1
	check
	apply
	change
	status
	confirm
	tick 301
	settings
	ipmode
	rollback
	no_leak
done
for k in hostver sshd-junk; do
	t "garbage from $k"
	all=""
	host_pi
	put hostver $'::add-mask::sentinel-hostile\n##[error]sentinel-hostile'
	check
	says 'version deployed unknown'
	no_leak
done

# --- the real API functions, with curl faked -----------------------------------------------------------------
t "API calls: parsing, and the secret never in argv"
: >"$log"
got=$(PATH='' "$BASH" -c '
source "$1"
log=$2
timeout() { shift; "$@"; }
mktemp() { echo "$log.hdr"; }
rm() { :; }
curl() {
	printf "%s\n" "curl $*" >>"$log"
	case ${*: -1} in
	*/oauth/token) echo "{\"access_token\": \"tok-1\", \"expires_in\": 3600}" ;;
	*/keys) echo "{\"id\": \"k1\", \"key\": \"tskey-auth-abc-DEF\"}" ;;
	*/routes) echo "{\"advertisedRoutes\": [], \"enabledRoutes\": [\"::/0\", \"0.0.0.0/0\"]}" ;;
	*/devices) echo "{\"devices\": [{\"addresses\": [\"100.64.0.1\"], \"nodeId\": \"nA\", \"hostname\": \"a\", \"connectedToControl\": true},
		{\"addresses\": [\"100.64.0.2\"], \"nodeId\": \"nB\", \"hostname\": \"b\", \"connectedToControl\": false},
		{\"addresses\": [\"100.64.0.3\"], \"nodeId\": \"nC\", \"hostname\": \"c\"}]}" ;;
	esac
}
secret=$3
io_api_authkey tag:a,tag:b
io_api_routes_get n1
for i in 1 2 3 4; do echo "holder $(io_api_ip_holder 100.64.0.$i)"; done
' _ "$script" "$log" "$secret" 2>&1)
want=$'tskey-auth-abc-DEF\n::/0,0.0.0.0/0\nholder nA a true\nholder nB b false\nholder nC c true\nholder '
[[ $got == "$want" ]] || bad "got: ${got//$'\n'/ | }"
calls=$(<"$log")
[[ $calls == *'curl '* && $calls != *"$secret"* && $calls != *tok-1* ]] || bad "a credential is a curl argument"

t "API calls: requests of the changing calls, empty routes and failures"
: >"$log"
got=$(PATH='' "$BASH" -c '
source "$1"
log=$2
timeout() { shift; "$@"; }
mktemp() { echo "$log.hdr"; }
rm() { :; }
curl() {
	[[ ${*: -1} != */oauth/token ]] || { echo "{\"access_token\":\"tok-1\"}"; return "${LOGIN:-0}"; }
	local a m= body=
	while (($#)); do
		case $1 in
		-X) m=$2; shift ;;
		--data-binary) body=$2; shift ;;
		esac
		a=$1
		shift
	done
	printf "%s\n" "$m ${a#*/api/v2} $body" >>"$log"
	[[ $a != */routes || $m != GET ]] || echo "{\"enabledRoutes\": $ROUTES}"
	[[ $a != */devices ]] || echo "{\"message\": \"no\"}"
	return "${RC:-0}"
}
secret=$3
io_api_authkey tag:a,tag:b
io_api_tags_set n1 tag:a,tag:b
io_api_routes_set n1 ::/0,0.0.0.0/0
io_api_routes_set n1 ""
io_api_ip_set n1 100.64.0.9
io_api_delete n1
for ROUTES in "[]" null; do v=$(io_api_routes_get n1); echo "routes $? [$v]"; done
io_api_ip_holder 100.64.0.1 || echo "no holder list"
RC=22 io_api_delete n1 || echo "delete failed"
LOGIN=22 io_api_delete n2 || echo "login failed"
' _ "$script" "$log" "$secret" 2>&1)
want=$'routes 0 []\nroutes 0 []\nno holder list\ndelete failed\nlogin failed'
[[ $got == "$want" ]] || bad "got: ${got//$'\n'/ | }"
calls=$(<"$log")
for v in 'POST /tailnet/-/keys {"capabilities": {"devices": {"create": {"reusable": false, "ephemeral": false, "preauthorized": true, "tags": ["tag:a", "tag:b"]}}}, "expirySeconds": 3600, "description": "opi-tailscale"}' \
	'POST /device/n1/tags {"tags": ["tag:a", "tag:b"]}' 'POST /device/n1/routes {"routes": ["::/0", "0.0.0.0/0"]}' \
	'POST /device/n1/routes {"routes": []}' 'POST /device/n1/ip {"ipv4": "100.64.0.9"}' 'DELETE /device/n1 '; do
	[[ $'\n'$calls$'\n' == *$'\n'"$v"$'\n'* ]] || bad "no request: $v"
done
[[ $calls != *n2* ]] || bad "a request was sent without a token"

# --- real device commands, with the programs faked ---------------------------------------------------
# real SCRIPT: runs SCRIPT after sourcing the real file; timeout just runs its command
real() {
	PATH='' "$BASH" -c 'source "$1"; timeout() { shift; "$@"; }; eval "$2"' _ "$script" "$1" 2>&1
}
t "io_images lists only this image, by digest when it has one"
got=$(real 'docker() { printf "%s\n" "sudtanj/tailscale <none> sha256:aa" "sudtanj/tailscale 1.2.3 <none>" "evil/other 1 sha256:bb"; }; io_images')
[[ $got == $'docker.io/sudtanj/tailscale@sha256:aa\ndocker.io/sudtanj/tailscale:1.2.3' ]] || bad "got: $got"
t "io_quad100_dns sees a container that resolves through 100.100.100.100"
got=$(real 'docker() { case $1 in ps) echo c1 ;; inspect) echo "[\"100.100.100.100\"]" ;; esac; }; io_quad100_dns && echo yes')
[[ $got == yes ]] || bad "got: $got"
got=$(real 'docker() { case $1 in ps) echo c1 ;; inspect) echo "[\"192.0.2.1\"]" ;; esac; }; io_quad100_dns || echo no')
[[ $got == no || -r /etc/docker/daemon.json ]] || bad "got: $got"
t "io_free_mb reads the available column of the nearest existing path"
got=$(real 'df() { local a=1; [[ ${*: -1} != '"$root"' ]] || a=199; echo header; echo "/dev/x 900 700 $a 80% /"; }; io_free_mb '"$root"'/no/such/dir')
[[ $got == 199 ]] || bad "got: $got"
t "io_pull tries three times"
got=$(real 'n=0; docker() { ((n++)); return 1; }; sleep() { :; }; io_pull x; echo "$? $n"')
[[ $got == '1 3' ]] || bad "got: $got"

# --- the file itself --------------------------------------------------------------------------------
t "sourcing runs nothing"
: >"$log"
got=$(LOG=$log WORLD=$world PATH='' "$BASH" -c 'source "$1"; command_not_found_handle() { echo "ran $1"; }; declare -F main' _ "$script" 2>&1)
[[ $got == main ]] || bad "sourcing printed: $got"
t "bash -s runs main"
# every input valid and no command available: the first device check refuses
got=$(OPI_IN_OPI_TS_TAGS=$tag OPI_IN_OPI_TS_HOSTNAME=$host OPI_IN_IMAGE=$img OPI_IN_VERSION=1.106.7 PATH='' \
	"$BASH" -s -- check "$client" <"$script" 2>&1)
rc=$?
out=$got
[[ $rc == 10 && $got == 'opi-tailscale: preflight fail arch' ]] || bad "exit $rc: $got"
t "shape"
[[ ! -x $script ]] || bad "mode must be 644: the job sends the file on stdin"
src=$(<"$script")
last=""
while IFS= read -r l; do
	[[ -z ${l//[[:space:]]/} ]] || last=$l
	[[ $l =~ ^[[:space:]]*# ]] && continue
	[[ $l =~ (^|[[:space:];])set[[:space:]]+-[a-z]*x ]] && bad "set -x: $l"
done <<<"$src"
[[ $last == 'fi' && $src == *'main "$@" </dev/null'* ]] || bad 'the file must end with the guarded main "$@" </dev/null'
[[ $src != *'BASH_XTRACEFD'* ]] || bad "no tracing"

# --- the job blocks of .github/workflows/opi-tailscale.yml (022 S6) ----------------------------------------------
# The golden copy's run: blocks run as the job runs them: an empty PATH, only the keys DILU_KEYS lists (the OAuth
# secret only with DILU_TAILNET_PASS_KEY=1), dilu-ssh and dilu's private curl as functions, and a fake clock.
#
# INTERFACE the workflow must provide
#   steps     1 the guard (run:, its env: holds the github.* values), checkout, the step that calls dilu-ssh, cleanup
#   http      only /usr/local/libexec/dilu/curl, called directly, with --max-time; no credential in its argv
#   image     023 S2a (AC-034): before anything reaches the Pi, once per run, with the same private curl: an anonymous
#             pull token from auth.docker.io for repository:sudtanj/tailscale:pull, then a GET of
#             registry-1.docker.io/v2/sudtanj/tailscale/manifests/current accepting an OCI index. The digest is the
#             Docker-Content-Digest header, the version the index annotation org.opencontainers.image.version. It
#             prints "opi-tailscale: image <x.y.z> sha256:<64 hex>" and sends
#             docker.io/sudtanj/tailscale:<x.y.z>@sha256:<64 hex> as OPI_IN_IMAGE.
#   ssh       the first connection is --command "sudo -k -S -p '' true" with only the password on stdin
#   waits     sleep N or read -t N, 10 s between status connections
#   node ID   scripts/opi/tailscale.sh status prints "opi-tailscale: node <ID>"; the job never prints it
#   output    script grammar lines, known dilu-ssh error lines, and its own "opi-tailscale: ..." lines
golden=$root/tests/golden/opi-tailscale.yml
jobf=$dir/$id.job
guardf=$dir/$id.guard
jstubs=$dir/$id.jstubs
jlogf=$dir/$id.jlog
jio=$dir/$id.io

IFS= read -r -d '' jbody <<'EOF'
jl() { printf '%s\n' "$*" >>"$JLOG"; }
command_not_found_handle() { jl "NOTFOUND $*"; return 127; }
# the clock: a wait costs no real time, moves SECONDS and is bounded so that an endless poll ends
jwait() {
	local n=${1%%.*} l w=0
	jl "WAIT $n"
	SECONDS=$((SECONDS + n))
	while IFS= builtin read -r l; do [[ $l != WAIT* ]] || ((++w)); done <"$JLOG"
	((w < 150)) || { jl RUNAWAY; exit 99; }
}
sleep() { jwait "$1"; }
read() {
	local a t= u= prev=
	for a; do
		[[ $prev != t ]] || t=$a
		prev=
		case $a in
		-*u*) u=1 ;;
		-*t) prev=t ;;
		-*t[0-9]*) t=${a##*t} ;;
		esac
	done
	if [[ -n $t && -z $u ]]; then
		jwait "$t"
		return 142
	fi
	builtin read "$@"
}
# exported: does any exported variable hold TEXT
# dilu-runner's bash has no compgen (built without progcomp), so export -p lists what is exported
exported() { [[ $(export -p) == *"$1"* ]]; }
/usr/local/libexec/dilu/curl() {
	local args=("$@") i a url= outfile= bounded= l text
	local headers= dump= include= wfmt= failing= status=200 head= hdrs=
	local secret=$J_S1$J_S2
	! exported "$secret" || jl SECRETENV-curl
	[[ "$*" != *"$secret"* && "$*" != *tok-sentinel* && "$*" != *"$J_S2"* ]] || jl SECRETARGV
	for ((i = 0; i < ${#args[@]}; i++)); do
		a=${args[i]}
		case $a in
		https://* | http://*) url=$a ;;
		--max-time* | -m | -m[0-9]*) bounded=1 ;;
		-o | --output) outfile=${args[i + 1]} ;;
		-D | --dump-header) dump=${args[i + 1]} ;;
		-w | --write-out) wfmt=${args[i + 1]} ;;
		-i | --include) include=1 ;;
		-f | --fail | --fail-with-body) failing=1 ;;
		-I | --head) head=1 include=1 ;;
		-H | --header)
			a=${args[i + 1]}
			[[ $a != @- ]] || a=$(</dev/stdin)
			[[ $a != @?* ]] || a=$(<"${a#@}")
			headers+=$a$'\n'
			;;
		-K | --config)
			a=${args[i + 1]}
			[[ $a != - ]] || a=/dev/stdin
			text=$(<"$a")
			[[ ! $text =~ url[[:space:]]*=[[:space:]]*\"?([^\"$'\n']+) ]] || url=${BASH_REMATCH[1]}
			[[ ! $text =~ (^|$'\n')(-m|max-time) ]] || bounded=1
			headers+=$text$'\n'
			;;
		esac
	done
	[[ -n $bounded ]] || jl NOMAXTIME
	[[ $1 == -q && " $* " == *" --noproxy * "* && " $* " == *" --proto =https "* && " $* " == *" --tlsv1.2 "* &&
		" $* " == *" --max-redirs 0 "* ]] || jl BADCURL
	[[ -z ${F_curlrc-} ]] || { echo "curl: (22) stderr-sentinel" >&2; jl "CURL fail"; return "$F_curlrc"; }
	case ${url%%\?*} in
	https://auth.docker.io/token | https://registry-1.docker.io/*)
		[[ "$* $headers" != *tok-sentinel-1* && "$* $headers" != *"$J_S2"* ]] || jl SECRETREGISTRY
		if [[ $url == https://auth.docker.io/* ]]; then
			jl "CURL regtoken"
			[[ "$url $*" == *service=registry.docker.io* && "$url $*" == *scope=repository:sudtanj/tailscale:pull* ]] || jl BADSCOPE
			status=${F_REG_TSTATUS-200}
			text=${F_REG_TOKEN-'{"token":"regpull-sentinel","access_token":"regpull-sentinel","expires_in":300}'}
		else
			jl "CURL manifest $url"
			[[ "$headers" == *"Bearer regpull-sentinel"* ]] || jl NOREGTOKEN
			status=${F_REG_STATUS-200}
			# a client that does not accept an index gets a single-platform manifest, which has no annotation
			if [[ "$headers" == *application/vnd.oci.image.index.v1+json* ]]; then
				text=$F_REG_BODY
				[[ -z $F_REG_DIGEST ]] || hdrs="docker-content-digest: $F_REG_DIGEST"$'\r\n'
			else
				text='{"schemaVersion":2,"config":{},"layers":[]}'
				hdrs="docker-content-digest: sha256:$J_S2"$'\r\n'
			fi
		fi
		;;
	https://api.tailscale.com/api/v2/oauth/token)
		jl "CURL token"
		text=${F_token-'{"access_token": "tok-sentinel-1", "token_type": "Bearer", "expires_in": 3600}'}
		;;
	https://api.tailscale.com/api/v2/tailnet/-/devices)
		# F_flaky lookups fail right after the first connection of mode F_flaky_after
		i=0 a=
		while IFS= builtin read -r l; do
			[[ $l != "SSH ${F_flaky_after-none} "* ]] || a=1
			[[ $l != 'CURL flaky' ]] || ((++i))
		done <"$JLOG"
		if [[ $a ]] && ((i < ${F_flaky-0})); then
			jl "CURL flaky"
			return 22
		fi
		jl "CURL devices"
		text=${F_DEV-}
		while IFS= builtin read -r l; do
			[[ $l == 'SSH '* ]] || continue
			l=${l#SSH }
			a=F_DEV_after_${l%% *}
			[[ ! -v $a ]] || text=${!a}
		done <"$JLOG"
		;;
	*) jl CURLBAD; return 22 ;;
	esac
	local block="HTTP/2 $status "$'\r\n'"content-type: application/vnd.oci.image.index.v1+json"$'\r\n'"$hdrs"$'\r\n'
	local rc=0
	if [[ $failing && $status != 2* ]]; then rc=22 text=; fi
	[[ -z $head ]] || text=
	[[ -z $include ]] || text=$block$text
	if [[ -n $dump ]]; then
		if [[ $dump == - ]]; then printf '%s' "$block"; else printf '%s' "$block" >"$dump"; fi
	fi
	if [[ -n $outfile ]]; then printf '%s\n' "$text" >"$outfile"; elif [[ -n $text ]]; then printf '%s\n' "$text"; fi
	if [[ -n $wfmt ]]; then
		local digest=${hdrs#docker-content-digest: }
		digest=${digest%$'\r\n'}
		wfmt=${wfmt//'%{http_code}'/$status}
		wfmt=${wfmt//'%header{docker-content-digest}'/$digest}
		printf '%b' "$wfmt"
	fi
	return "$rc"
}
dilu-ssh() {
	local host= port= user= cmd= mode=unknown cid= n=1 seq=1 l in= v last= lastid= secret=$J_S1$J_S2
	while (($#)); do
		case $1 in
		--host) host=$2; shift ;;
		--port) port=$2; shift ;;
		--user) user=$2; shift ;;
		--command) cmd=$2; shift ;;
		*) jl "BADARG" ;;
		esac
		shift
	done
	IFS= builtin read -r -d '' in || true
	if [[ $cmd == "sudo -k -S -p '' true" ]]; then
		mode=probe
	elif [[ $cmd =~ bash\ -s\ --\ ([a-z]+)(\ ([0-9a-f]{16}))?\ \"\$c\" ]]; then
		mode=${BASH_REMATCH[1]} cid=${BASH_REMATCH[3]}
	fi
	while IFS= builtin read -r l; do
		[[ $l != 'SSH '* ]] || ((++seq))
		[[ $l != "SSH $mode "* ]] || ((++n))
		[[ $l =~ ^SSH\ (apply|settings|ip)\  ]] && last=${BASH_REMATCH[1]}
	done <"$JLOG"
	jl "SSH $mode host=$host port=$port user=$user id=$cid key=${DILU_SSH_HOST_KEY-}"
	printf '%s' "$in" >"$JIO.stdin.$seq"
	printf '%s' "$cmd" >"$JIO.cmd.$seq"
	! exported "$secret" || jl SECRETENV
	[[ "$host $port $user $cmd" != *"$secret"* ]] || jl SECRETARGV
	[[ ! -v OPI_SSH_PASSWORD ]] || jl PASSWORDLEFT
	[[ ${DILU_SSH_PASSWORD-} == "${J_PW-}" && ${DILU_SSH_PASSWORD@a} == *x* ]] || jl BADPW
	case $last in apply) lastid=$J_IDA ;; settings) lastid=$J_IDS ;; ip) lastid=$J_IDI ;; esac
	v=F_out_${mode}_$n
	[[ -v $v ]] || v=F_out_$mode
	if [[ -v $v ]]; then
		printf '%s\n' "${!v}"
	else
		case $mode in
		check) printf 'opi-tailscale: %s\n' 'preflight pass' 'change replace' 'version deployed 1.106.1' 'version target 1.106.7' ;;
		apply) printf 'opi-tailscale: %s\n' 'preflight pass' 'change replace' "state changing change $J_IDA" ;;
		settings | ip) printf 'opi-tailscale: %s\n' 'preflight pass' 'change none' ;;
		status) printf 'opi-tailscale: %s\n' "node $F_pinode" "state awaiting-confirm change $lastid" ;;
		confirm) printf 'opi-tailscale: state confirmed change %s\n' "$cid" ;;
		esac
	fi
	v=F_err_${mode}_$n
	[[ -v $v ]] || v=F_err_${mode}
	[[ ! -v $v ]] || printf '%s\n' "${!v}" >&2
	v=F_rc_${mode}_$n
	[[ -v $v ]] || v=F_rc_$mode
	return "${!v-0}"
}
EOF
printf '%s\n' "$jbody" >"$jstubs"

# steps of the golden file: SENV[n] holds "NAME: value" lines, SRUN[n] the dedented run: block
declare -a G=() SENV=() SRUN=()
if [[ -f $golden ]]; then
	mapfile -t G <"$golden"
	ns=0 part=
	for l in "${G[@]}"; do
		if [[ $l == '      - '* ]]; then
			((++ns))
			part=
		elif [[ $l == '        env:' ]]; then
			part=env
		elif [[ $l == '        run: |' ]]; then
			part=run
		elif [[ $part == env && $l =~ ^\ {10}([A-Za-z_][A-Za-z0-9_]*):\ +(.*)$ ]]; then
			SENV[ns]+="${BASH_REMATCH[1]}: ${BASH_REMATCH[2]}"$'\n'
		elif [[ $part == run && (-z $l || $l == '          '*) ]]; then
			SRUN[ns]+=${l:10}$'\n'
		else
			part=
		fi
	done
fi
mstep=0
for i in "${!SRUN[@]}"; do [[ ${SRUN[i]} != *dilu-ssh* ]] || mstep=$i; done

# GH: what GitHub puts into ${{ }}
declare -A GH=() ME=() E=()
greset() {
	GH=([github.ref]=refs/heads/main [github.event_name]=workflow_dispatch [github.actor]=sentinelowner
		[github.triggering_actor]=sentinelowner [github.repository_owner]=sentinelowner [inputs.mode]=check
		[secrets.BWS_ACCESS_TOKEN]=bws-sentinel)
}
# step_env N: ME gets the env: of step N with every ${{ }} replaced
step_env() {
	local line k v
	ME=()
	while IFS= read -r line; do
		[[ -n $line ]] || continue
		k=${line%%:*} v=${line#*: }
		if [[ $v =~ ^\$\{\{\ *([a-zA-Z0-9_.]+)\ *\}\}$ ]]; then
			[[ -v GH[${BASH_REMATCH[1]}] ]] || bad "env $k uses an unexpected expression: $v"
			v=${GH[${BASH_REMATCH[1]}]-}
		else
			v=${v#[\"\']} v=${v%[\"\']}
		fi
		ME[$k]=$v
	done <<<"${SENV[$1]-}"
}

jsecret=tskey-client-kSENTINELCLIENT-sentinelsecretvalue
jpw=password-sentinel
jkey='ssh-ed25519 AAAAsentinelkey'
jnode=nSENTINELNODE1
jnode2=nSENTINELNODE2
jip=$net.101.102.103
jip2=$net.99.98.97
jip3=$net.88.87.86
jida=aaaaaaaaaaaaaaaa
jids=bbbbbbbbbbbbbbbb
jidi=cccccccccccccccc
# what current resolves to; its digest is not one of the change IDs
rdig=sha256:$(printf '0123456789abcdef%.0s' {1..4})
pin_line=docker.io/sudtanj/tailscale:1.106.7@$rdig
# index VERSION: the manifest index as the registry returns it
index() {
	printf '{\n  "schemaVersion": 2,\n  "mediaType": "application/vnd.oci.image.index.v1+json",\n  "manifests": [\n    {"digest": "sha256:%s", "platform": {"architecture": "amd64", "os": "linux"}}\n  ],\n  "annotations": {\n    "org.opencontainers.image.version": "%s"\n  }\n}' "$hex_a" "$1"
}
jgrammar=${grammar/'|node [A-Za-z0-9]{1,32}'/}
errline='^dilu-ssh: error\[(usage|auth|hostkey|tunnel|ssh|status|lost|internal)\]: [A-Za-z0-9_ ,;-]{1,100}$'
own='^opi-tailscale: [A-Za-z0-9_ ,;:()?.=-]{1,120}$'

# dev ID HOSTNAME TAGS IPV4 [AUTHORIZED] [EXPIRES] [KEY_EXPIRY_DISABLED] [CONNECTED]: one device of the API
dev() {
	local t= a=
	[[ -z $3 ]] || t=$',\n      "tags": ["'"${3//,/\",\"}"'"]'
	[[ ${5-true} == - ]] || a=$'\n      "authorized": '"${5-true},"
	printf '    {\n      "addresses": ["fd7a:115c:a1e0::1","%s"],%s\n      "connectedToControl": %s,\n      "expires": "%s",\n      "hostname": "%s",\n      "keyExpiryDisabled": %s,\n      "name": "%s.sentinel-net.example.test",\n      "id": "100%s",\n      "nodeId": "%s"%s\n    }' \
		"$4" "$a" "${8-true}" "${6-2099-01-01T00:00:00Z}" "$2" "${7-false}" "$2" "${#1}" "$1" "$t"
}
devs() {
	local IFS=,
	printf '{\n  "devices": [\n%s\n  ]\n}' "$*"
}
pi_dev() { dev "${1-$jnode}" "$host" "$tag" "${2-$jip}" "${@:3}"; }
other_dev() { dev nSENTINELOTHER sentinelother tag:sentinelother "$net.111.112.113"; }

jreset() {
	greset
	E=([TAILSCALE_OAUTH_CLIENT_SECRET]=$jsecret [OPI_TS_TAGS]=$tag [OPI_TS_HOSTNAME]=$host
		[OPI_SSH_USER]=$user [OPI_SSH_PASSWORD]=$jpw)
	unset "${!F_@}"
	F_DEV=$(devs "$(other_dev)" "$(pi_dev)")
	F_pinode=$jnode
	F_REG_BODY=$(index 1.106.7)
	F_REG_DIGEST=$rdig
}

# jrun [MODE]: the dilu-ssh step. Sets jrc, jout, jlog, seq (SSH modes without the password probes).
jrun() {
	local k v l
	GH[inputs.mode]=${1-check}
	step_env "$mstep"
	: >"$jlogf"
	(
		unset ALL_PROXY all_proxy TZ "${!OPI_@}" TAILSCALE_OAUTH_CLIENT_SECRET DILU_SSH_PASSWORD DILU_SSH_HOST_KEY
		for k in "${!ME[@]}"; do export "$k=${ME[$k]}"; done
		for k in ${ME[DILU_KEYS]-}; do
			k=${k%\?}
			[[ -v E[$k] ]] || continue
			[[ $k != TAILSCALE_OAUTH_CLIENT_SECRET || ${ME[DILU_TAILNET_PASS_KEY]-} == 1 ]] || continue
			export "$k=${E[$k]}"
		done
		[[ -z ${E[TZ]-} ]] || export TZ="${E[TZ]}"
		for k in ALL_PROXY all_proxy; do [[ -z ${E[$k]-} ]] || export "$k=${E[$k]}"; done
		for v in "${!F_@}"; do export "$v"; done
		# the secret reaches the stubs in two halves, so that their own variables never look like a leak
		export JLOG=$jlogf JIO=$jio BASH_ENV=$jstubs J_S1=tskey-client- J_S2=${jsecret#tskey-client-} \
			J_PW=${E[OPI_SSH_PASSWORD]-} J_IDA=$jida J_IDS=$jids J_IDI=$jidi
		PATH='' "$BASH" --noprofile --norc -euo pipefail "$jobf"
	) >"$outf" 2>&1
	jrc=$?
	jout=$(<"$outf")
	jlog=$(<"$jlogf")
	seq=
	local nssh=0 fresh=0
	while IFS= read -r l; do
		case $l in
		'CURL devices') fresh=1 ;;
		'SSH '*)
			((fresh)) || bad "a connection without a device lookup since the last one: ${l%% host=*}"
			fresh=0
			((++nssh != 1)) || [[ $l == 'SSH probe '* ]] || bad "the first connection must be the sudo probe: ${l%% host=*}"
			[[ $l == 'SSH probe '* ]] || { l=${l#SSH }; seq+=${seq:+ }${l%% *}; }
			;;
		NOTFOUND* | SECRET* | NOMAXTIME | BADPW | PASSWORDLEFT | CURLBAD | BADCURL | BADARG | BADSCOPE | NOREGTOKEN | RUNAWAY) bad "$l" ;;
		esac
	done <<<"$jlog"
	while IFS= read -r l; do
		[[ -z $l ]] && continue
		[[ $l != 'opi-tailscale: node '* && ($l =~ $jgrammar || $l =~ $errline || $l =~ $own) ]] ||
			bad "output line outside the allowed forms: ${l:0:160}"
	done <<<"$jout"
	v=${jout,,}
	[[ $v != *sentinel* && $jout != *"$net."* && $jout != *fd7a:* ]] || bad "a value reached the public log: ${jout//$'\n'/ | }"
	# whoever reads a change ID in the log can pose as the node that runs that change
	[[ $jout != *"$jida"* && $jout != *"$jids"* && $jout != *"$jidi"* ]] || bad "a change ID reached the public log: ${jout//$'\n'/ | }"
}
green() { [[ $jrc == 0 ]] || bad "exit $jrc, expected 0; calls: $seq; output: ${jout//$'\n'/ | }"; }
red() { [[ $jrc != 0 && $jrc != 99 && $jrc != 127 ]] || bad "exit $jrc, expected a failure; calls: $seq; output: ${jout//$'\n'/ | }"; }
modes() { [[ $seq == "$*" ]] || bad "connections should be '$*', were '$seq'; output: ${jout//$'\n'/ | }"; }
nossh() { [[ $jlog != *'SSH '* ]] || bad "connected although it must not: $seq"; }
nconn() {
	local l n=0
	while IFS= read -r l; do [[ $l != 'SSH '* ]] || ((++n)); done <<<"$jlog"
	REPLY=$n
}
jsays() { [[ $'\n'$jout$'\n' == *$'\n'"opi-tailscale: $1"$'\n'* ]] || bad "no line '$1': ${jout//$'\n'/ | }"; }
# hosts_of MODE: the --host of every connection of that mode
hosts_of() {
	local l out=
	while IFS= read -r l; do
		[[ $l != "SSH $1 "* ]] || { l=${l#*host=}; out+=${out:+ }${l%% *}; }
	done <<<"$jlog"
	REPLY=$out
}
never_host() { [[ $jlog != *"host=$1 "* ]] || bad "contacted $1"; }
# stdin_of N: the Nth connection's stdin (1 is the first)
stdin_of() {
	REPLY=
	IFS= read -r -d '' REPLY <"$jio.stdin.$1" || true
}
# conn MODE: the number of the first connection of that mode, 0 when none
conn() {
	local l n=0
	while IFS= read -r l; do
		[[ $l == 'SSH '* ]] || continue
		((++n))
		[[ $l != "SSH $1 "* ]] || { REPLY=$n; return; }
	done <<<"$jlog"
	REPLY=0
}

if [[ ! -f $golden ]]; then
	t "job"
	bad "tests/golden/opi-tailscale.yml does not exist yet (022 S6): no job case ran"
else
	printf '%s' "${SRUN[1]-}" >"$guardf"
	jobsrc=${SRUN[mstep]-}
	printf '%s' "$jobsrc" >"$jobf"

	t "job: the golden file has a guard step and one dilu-ssh step"
	((mstep > 1)) || bad "no run: block after the first step calls dilu-ssh"
	[[ $jobsrc != *scripts/opi/tailscale.image* && $jobsrc == *scripts/opi/tailscale.sh* ]] ||
		bad "the step must send scripts/opi/tailscale.sh and read no pin file (023 AC-034)"

	# --- the guard step (AC-023, AC-030, invariant 10) ---------------------------------------------------
	guard() {
		local k
		step_env 1
		: >"$jlogf"
		(
			unset "${!GITHUB_@}" "${!OPI_@}"
			for k in "${!ME[@]}"; do export "$k=${ME[$k]}"; done
			export JLOG=$jlogf BASH_ENV=$jstubs
			PATH='' "$BASH" --noprofile --norc -euo pipefail "$guardf"
		) >"$outf" 2>&1
		jrc=$?
		jout=$(<"$outf")
		jlog=$(<"$jlogf")
		seq=
		[[ -z $jlog ]] || bad "the guard step ran something: $jlog"
		[[ $jout != *sentinel* ]] || bad "the guard printed a value: $jout"
	}
	t "job guard: an owner dispatch on main passes"
	greset
	guard
	green
	while IFS='|' read -r what key value; do
		t "job guard: $what fails"
		greset
		GH[$key]=$value
		guard
		red
	done <<'EOF'
another branch|github.ref|refs/heads/sentinel
a tag named main|github.ref|refs/tags/main
a push|github.event_name|push
a schedule|github.event_name|schedule
a bot actor|github.actor|github-actions[bot]
another triggering actor|github.triggering_actor|sentinelintruder
an empty actor|github.actor|
EOF
	t "job guard: every value empty fails"
	greset
	for k in github.ref github.event_name github.actor github.triggering_actor github.repository_owner; do GH[$k]=; done
	guard
	red
	t "job guard: an empty owner with empty actors fails"
	greset
	for k in github.actor github.triggering_actor github.repository_owner; do GH[$k]=; done
	guard
	red

	# --- values from Bitwarden (AC-018) ------------------------------------------------------------------
	# refused_key KEY: red before any connection, naming the key
	refused_key() {
		jrun apply
		red
		nossh
		[[ $jout == *"$1"* ]] || bad "the message must name $1: ${jout//$'\n'/ | }"
	}
	for k in TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_SSH_USER OPI_SSH_PASSWORD; do
		t "job: $k missing"
		jreset
		unset 'E[$k]'
		refused_key "$k"
		t "job: $k empty"
		jreset
		E[$k]=
		refused_key "$k"
	done
	while IFS='|' read -r k v; do
		t "job: malformed $k '$v'"
		jreset
		E[$k]=$v
		refused_key "$k"
	done <<'EOF'
TAILSCALE_OAUTH_CLIENT_SECRET|tskey-auth-sentinel
OPI_TS_TAGS|sentineltag
OPI_TS_TAGS|tag:sentineltag,
OPI_SSH_USER|-sentinel
OPI_SSH_USER|sentinel user
OPI_SSH_PORT|0
OPI_SSH_PORT|65536
OPI_SSH_PORT|22 sentinel
OPI_TS_IP|sentinel
OPI_TS_IP|192.0.2.1
OPI_TS_IP|100.63.0.1
OPI_TS_IP|100.128.0.1
OPI_TS_HOSTNAME|-sentinel
OPI_TS_HOSTNAME|sentinel.host
EOF
	for k in ALL_PROXY all_proxy; do
		t "job: $k set is refused before any request"
		jreset
		E[$k]=socks5://sentinel:1055
		refused_key ALL_PROXY
		[[ $jlog != *CURL* ]] || bad "a request went out with a proxy set"
	done
	for k in TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_TS_IP OPI_TS_ROUTES OPI_TS_HOSTNAME OPI_TS_TAILSCALED_EXTRA_ARGS \
		OPI_TS_EXIT_NODE OPI_TS_PORT OPI_SSH_USER OPI_SSH_PASSWORD OPI_SSH_HOST_KEY OPI_SSH_PORT; do
		t "job: newline in $k"
		jreset
		E[$k]=${E[$k]-x}$'\nOPI_BEGIN'
		refused_key "$k"
	done

	# --- the image: current, resolved once before the Pi (023 AC-034, invariant 10) ------------------------
	# lines PATTERN: REPLY counts the log lines that match the glob
	lines() {
		local l n=0
		while IFS= read -r l; do [[ $l != $1 ]] || ((++n)); done <<<"$jlog"
		REPLY=$n
	}
	printed_image() {
		local l n=0
		while IFS= read -r l; do [[ $l != "opi-tailscale: image 1.106.7 $rdig" ]] || ((++n)); done <<<"$jout"
		((n == 1)) || bad "the image line must be printed once, was $n times: ${jout//$'\n'/ | }"
	}
	resolved_once() {
		lines 'CURL regtoken'
		((REPLY == 1)) || bad "token requests: $REPLY, want 1"
		lines 'CURL manifest *'
		((REPLY == 1)) || bad "manifest requests: $REPLY, want 1"
		lines 'CURL manifest https://registry-1.docker.io/v2/sudtanj/tailscale/manifests/current'
		((REPLY == 1)) || bad "the manifest read must be of current"
		[[ $jlog == *'CURL manifest '*'SSH '* && ${jlog%%'SSH '*} == *'CURL manifest '* ]] || bad "current must be resolved before the first connection"
		printed_image
	}
	for m in check apply; do
		t "job: $m resolves current once and prints version and digest"
		jreset
		[[ $m == check ]] || E[OPI_TS_IP]=$jip2
		jrun "$m"
		green
		resolved_once
	done

	t "job: a compact index on one line resolves the same"
	jreset
	F_REG_BODY=${F_REG_BODY//$'\n'/}
	F_REG_BODY=${F_REG_BODY// /}
	jrun check
	green
	printed_image

	# unresolved: red, nothing contacted, no image line
	unresolved() {
		jrun apply
		red
		nossh
		[[ $jlog == *'CURL regtoken'* ]] || bad "the registry was not asked"
		[[ $jout != *'opi-tailscale: image '* ]] || bad "an image line for an unresolved current: ${jout//$'\n'/ | }"
		[[ $jout == *'opi-tailscale: '* ]] || bad "no message"
	}
	while IFS='|' read -r what var val; do
		t "job: $what"
		jreset
		printf -v "$var" '%s' "$val"
		unresolved
	done <<EOF2
the token request fails|F_REG_TSTATUS|503
the token answer has no token|F_REG_TOKEN|{"details":"sentinel"}
the token answer is empty|F_REG_TOKEN|
there is no current tag (404)|F_REG_STATUS|404
the registry errs (500)|F_REG_STATUS|500
there is no digest header|F_REG_DIGEST|
the digest is short|F_REG_DIGEST|${rdig%?}
the digest is long|F_REG_DIGEST|${rdig}0
the digest is upper case|F_REG_DIGEST|${rdig^^}
the digest is another algorithm|F_REG_DIGEST|sha512:${rdig#sha256:}
the digest has shell characters|F_REG_DIGEST|sha256:\$(id)
the index has no annotation|F_REG_BODY|{"schemaVersion":2,"manifests":[]}
the answer is not JSON|F_REG_BODY|<html>sentinel</html>
the answer is empty|F_REG_BODY|
EOF2
	for v in '' latest 1.106 1.106.7.1 2.0.0 1.1000.0 '1.106.7;id' '1.106.7 x' '1.106.7\n::add-mask::sentinel' v1.106.7; do
		t "job: the version annotation is '$v'"
		jreset
		F_REG_BODY=$(index "$v")
		unresolved
	done

	# --- the mode -----------------------------------------------------------------------------------------
	for v in "" settings ip confirm status APPLY ' check' 'check apply' 'apply; true' '$(true)' $'check\napply'; do
		t "job: mode '$v' is refused"
		jreset
		jrun "$v"
		red
		nossh
	done

	# --- find the Pi before any SSH (AC-034, invariant 9) -------------------------------------------------
	# no_device DEVICES: red, the API was asked, nothing was contacted
	no_device() {
		F_DEV=$1
		jrun apply
		red
		nossh
		[[ $jlog == *'CURL devices'* ]] || bad "the device list was not asked for"
	}
	past=2001-01-01T00:00:00Z
	t "job: zero devices"
	jreset
	no_device '{"devices": []}'
	t "job: no device matches"
	jreset
	no_device "$(devs "$(other_dev)")"
	t "job: two devices match"
	jreset
	no_device "$(devs "$(pi_dev)" "$(pi_dev "$jnode2" "$jip2")")"
	t "job: two devices match, one of them offline"
	jreset
	no_device "$(devs "$(pi_dev)" "$(pi_dev "$jnode2" "$jip2" true 2099-01-01T00:00:00Z false false)")"
	for v in false -; do
		t "job: authorized is '$v'"
		jreset
		no_device "$(devs "$(pi_dev "$jnode" "$jip" "$v")")"
	done
	t "job: an expired device"
	jreset
	no_device "$(devs "$(pi_dev "$jnode" "$jip" true "$past")")"
	t "job: a longer hostname does not match"
	jreset
	no_device "$(devs "$(dev "$jnode" "${host}2" "$tag" "$jip")")"
	t "job: without a hostname every tag is needed"
	jreset
	unset 'E[OPI_TS_HOSTNAME]'
	E[OPI_TS_TAGS]=$tag,tag:sentinelsecond
	no_device "$(devs "$(pi_dev)")"
	t "job: without a hostname a longer tag does not match"
	jreset
	unset 'E[OPI_TS_HOSTNAME]'
	no_device "$(devs "$(dev "$jnode" "$host" "${tag}2" "$jip")")"
	t "job: a device without a tailnet IPv4 address"
	jreset
	no_device "$(devs "$(pi_dev "$jnode" 192.0.2.7)")"
	t "job: a node ID outside the pattern"
	jreset
	no_device "$(devs "$(pi_dev 'n sentinel;x')")"
	t "job: the API call fails"
	jreset
	F_curlrc=22
	jrun apply
	red
	nossh
	t "job: the token is refused"
	jreset
	F_token='{"message": "sentinel denied"}'
	jrun apply
	red
	nossh
	for v in '' sentinel '{"message": "sentinel"}' '{"devices": [{"nodeId": "'; do
		t "job: device list body '$v'"
		jreset
		F_DEV=$v
		jrun apply
		red
		nossh
	done

	# found: check reaches the device at HOST
	found() {
		jrun check
		green
		modes check
		hosts_of check
		[[ $REPLY == "${1-$jip}" ]] || bad "--host was '$REPLY'"
	}
	t "job: the address comes from the API"
	jreset
	found
	[[ $jlog == *" port=22 user=$user id= key="$'\n'* ]] || bad "defaults: port 22, no host key: $jlog"
	t "job: a compact device list"
	jreset
	v=${F_DEV//$'\n'/}
	v=${v// }
	F_DEV=$v
	found
	t "job: tags select the device when no hostname is set"
	jreset
	unset 'E[OPI_TS_HOSTNAME]'
	E[OPI_TS_TAGS]=$tag,tag:sentinelsecond
	F_DEV=$(devs "$(other_dev)" "$(dev "$jnode" sentinelany "tag:sentinelsecond,tag:sentinelmore,$tag" "$jip")" "$(pi_dev "$jnode2" "$jip2")")
	found
	t "job: a device of that name without a tag is refused"
	jreset
	no_device "$(devs "$(dev nSENTINELX sentinelx "$tag" "$jip2")" "$(dev "$jnode" "$host" "" "$jip")")"
	t "job: a device of that name with another tag is refused"
	jreset
	no_device "$(devs "$(dev "$jnode" "$host" tag:sentinelother "$jip")")"
	t "job: the hostname and one of the tags select the Pi, past an untagged impostor"
	jreset
	E[OPI_TS_TAGS]=$tag,tag:sentinelsecond
	F_DEV=$(devs "$(dev nSENTINELX "$host" "" "$jip2")" "$(pi_dev)")
	found
	t "job: disabled key expiry ignores the date"
	jreset
	F_DEV=$(devs "$(pi_dev "$jnode" "$jip" true 0001-01-01T00:00:00Z true)")
	found
	# expiry is UTC, whatever the runner's zone
	printf -v now '%(%s)T' -1
	for z in UTC0 XXX-14 XXX12; do
		for d in 3600 -3600; do
			TZ=UTC0 printf -v when '%(%Y-%m-%dT%H:%M:%SZ)T' $((now + d))
			t "job: key expiry ${d}s from now, TZ=$z"
			jreset
			E[TZ]=$z
			F_DEV=$(devs "$(pi_dev "$jnode" "$jip" true "$when")")
			if ((d > 0)); then
				found
			else
				jrun check
				red
				nossh
			fi
		done
	done

	# --- transport and check (FR-022) ---------------------------------------------------------------------
	t "job: check sends no secret anywhere"
	jreset
	E[OPI_SSH_PORT]=2222 E[OPI_SSH_HOST_KEY]=$jkey
	jrun check
	green
	modes check
	for v in 'preflight pass' 'change replace' 'version deployed 1.106.1' 'version target 1.106.7'; do jsays "$v"; done
	[[ $jlog == *" port=2222 user=$user id= key=$jkey"* ]] || bad "port and host key: $jlog"
	nconn
	((REPLY == 2)) || bad "check makes two connections, made $REPLY"
	stdin_of 1
	[[ $REPLY == "$jpw"$'\n' || $REPLY == "$jpw" ]] || bad "the probe's stdin must be the password alone"
	stdin_of 2
	[[ $REPLY != *"$jsecret"* && $REPLY != *OPI_IN_TAILSCALE_OAUTH_CLIENT_SECRET=t* ]] || bad "check got the OAuth secret"

	t "job: the stdin of a changing call"
	jreset
	E[OPI_TS_IP]=$jip2 E[OPI_TS_ROUTES]=2001:db8::/64 E[OPI_TS_TAILSCALED_EXTRA_ARGS]='--verbose=1 --port 1'
	E[OPI_TS_EXIT_NODE]=0 E[OPI_TS_PORT]=41000 E[OPI_SSH_PASSWORD]='password-sentinel $x "y" \z *'
	jrun apply
	conn apply
	stdin_of "$REPLY"
	sent=$REPLY
	IFS= read -r -d '' want <"$script"
	[[ $sent == "${E[OPI_SSH_PASSWORD]}"$'\n'*$'\nOPI_BEGIN\n'* ]] || bad "stdin must be: password, inputs, OPI_BEGIN, script"
	[[ ${sent#*$'\nOPI_BEGIN\n'} == "$want" ]] || bad "after OPI_BEGIN comes scripts/opi/tailscale.sh unchanged"
	head=${sent%%$'\nOPI_BEGIN\n'*}
	head=${head#*$'\n'}
	declare -A got=()
	while IFS= read -r l; do
		[[ $l =~ ^OPI_IN_([A-Z_]+)=(.*)$ ]] || { bad "a line that is no input: ${l%%=*}"; continue; }
		[[ ! -v got[${BASH_REMATCH[1]}] ]] || bad "input ${BASH_REMATCH[1]} twice"
		got[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
	done <<<"$head"
	for k in TAILSCALE_OAUTH_CLIENT_SECRET OPI_TS_TAGS OPI_TS_IP OPI_TS_ROUTES OPI_TS_HOSTNAME OPI_TS_TAILSCALED_EXTRA_ARGS \
		OPI_TS_EXIT_NODE OPI_TS_PORT; do
		[[ ${got[$k]-} == "${E[$k]}" ]] || bad "OPI_IN_$k is not the Bitwarden value"
		unset 'got[$k]'
	done
	[[ ${got[IMAGE]-} == "$pin_line" && ${got[VERSION]-} == 1.106.7 ]] || bad "IMAGE and VERSION come from current"
	unset 'got[IMAGE]' 'got[VERSION]'
	((${#got[@]} == 0)) || bad "unexpected inputs: ${!got[*]}"

	t "job: a wrong sudo password stops after one connection"
	jreset
	F_rc_probe=1 F_err_probe=$'Sorry, try again.\nsudo: stderr-sentinel no password was provided'
	jrun apply
	red
	nconn
	((REPLY == 1)) || bad "$REPLY connections"
	stdin_of 1
	[[ $REPLY != *OPI_* ]] || bad "values were sent with a password sudo had not accepted"
	t "job: a wrong SSH password stops after one connection"
	jreset
	F_rc_probe=201 F_err_probe='dilu-ssh: error[auth]: password rejected'
	jrun apply
	red
	nconn
	((REPLY == 1)) || bad "$REPLY connections"
	[[ $jout == *'dilu-ssh: error[auth]: password rejected'* ]] || bad "the known error line is passed through"
	for rc in 10 203; do
		t "job: check ending $rc is red"
		jreset
		F_rc_check=$rc F_out_check='opi-tailscale: preflight fail disk'
		jrun check
		red
		modes check
		jsays 'preflight fail disk'
	done

	# --- hostile remote output and stderr (AC-016 as the job sees it) -------------------------------------
	junk=$'::add-mask::sentinel-hostile\n##[error]sentinel-hostile\n\033[2Jsentinel-hostile\nWelcome to sentinelhost\n'
	junk+="$net.101.102.103"$'\nopi-tailscale: sentinel-hostile\nopi-tailscale: preflight pass sentinel-hostile\n'
	junk+="opi-tailscale: node $jnode"$'\n x opi-tailscale: state confirmed change '"$jida"
	printf -v big 'x%.0s' {1..100000}
	t "job: hostile output of check"
	jreset
	F_out_check=$junk$'\n'$big$'\nopi-tailscale: preflight pass'
	F_err_check=$'stderr-sentinel\n::add-mask::sentinel\ndilu-ssh: error[tunnel]: sentinel.lan\ndilu-ssh: error[tunnel]: '"$jip"
	jrun check
	green
	jsays 'preflight pass'
	[[ $jout != *'error[tunnel]'* ]] || bad "an error line outside the pattern got through"
	t "job: hostile output of every changing mode"
	jreset
	E[OPI_TS_IP]=$jip2
	for m in apply settings ip; do
		printf -v "F_err_$m" 'stderr-sentinel %s' "$m"
	done
	F_out_apply=$junk$'\nopi-tailscale: preflight pass\nopi-tailscale: change none'
	F_out_settings=$F_out_apply F_out_ip=$F_out_apply
	jrun apply
	green
	modes apply settings ip

	t "job: a flood of grammar lines is capped in the log"
	jreset
	printf -v flood 'opi-tailscale: preflight pass\n%.0s' {1..200}
	F_out_check=${flood%$'\n'}
	jrun check
	green
	n=0
	# 40 lines of the device, and the job's own image line
	while IFS= read -r l; do [[ $l == "opi-tailscale: image "* ]] || ((++n)); done <<<"$jout"
	((n == 40)) || bad "$n lines printed"

	# --- the reader on the Pi --------------------------------------------------------------------------
	IFS= read -r -d '' jsudo <<'EOF'
sudo() {
	while [[ $1 == -* ]]; do
		[[ $1 != -p ]] || shift
		shift
	done
	# sudo -S takes the password line, unless its timestamp or NOPASSWD makes it read nothing
	[[ -z ${SUDO_EATS-} ]] || IFS= builtin read -r _
	command "$@"
}
EOF
	IFS= read -r -d '' jprobe <<'EOF'
printf 'ARGS %s\n' "$*"
for v in "${!OPI_@}" "${!LD_@}"; do
	[[ ${!v@a} != *x* ]] || printf 'IN %s=%s\n' "$v" "${!v}"
done
[[ $(export -p) != *password-''sentinel* ]] || echo LEAK
printf 'PATHIS %s\n' "$PATH"
exit 7
EOF
	printf '%s' "$jsudo" >"$dir/$id.jsudo"
	# reader N EATS STDIN: runs the remote command of connection N the way the Pi's login shell would
	reader() {
		local cmd=
		IFS= read -r -d '' cmd <"$jio.cmd.$1" || true
		rout=$(printf '%s' "$3" | SUDO_EATS=$2 SSH_CONNECTION="$net.90.80.70 1234 $jip 22" BASH_ENV=$dir/$id.jsudo \
			PATH=${BASH%/*} "$BASH" -c "$cmd" 2>&1)
		rrc=$?
	}
	jreset
	jrun apply
	for m in apply confirm; do
		conn "$m"
		n=$REPLY
		rest=
		if ((n > 0)); then
			stdin_of "$n"
			rest=${REPLY%%$'\nOPI_BEGIN\n'*}
			rest=${rest#*$'\n'}
		fi
		args="$m $net.90.80.70"
		[[ $m != confirm ]] || args="confirm $jida $net.90.80.70"
		for eats in 1 ""; do
			t "job: the reader for $m, password line ${eats:+read}${eats:-left unread} by sudo"
			((n > 0)) || { bad "no $m connection"; continue; }
			reader "$n" "$eats" "$jpw"$'\n'"$rest"$'\nOPI_IN_EVIL=1\nLD_PRELOAD=\nPATH=/sentinel\nOPI_BEGIN\n'"$jprobe"
			[[ $rrc == 7 ]] || bad "exit $rrc, the script's status is lost: ${rout//$'\n'/ | }"
			[[ $rout == *"ARGS $args"$'\n'* ]] || bad "args: ${rout%%$'\n'*}"
			[[ $rout == *"IN OPI_IN_OPI_TS_TAGS=$tag"* && $rout == *"IN OPI_IN_IMAGE=$pin_line"* ]] || bad "inputs not exported: $rout"
			[[ $rout != *LEAK* && $rout != *OPI_IN_EVIL* && $rout != *LD_PRELOAD* && $rout != *'PATHIS /sentinel'* ]] ||
				bad "a line that is no input was exported: $rout"
		done
	done
	t "job: a stream cut before OPI_BEGIN runs nothing"
	conn apply
	if ((REPLY > 0)); then
		reader "$REPLY" 1 "$jpw"$'\nOPI_IN_OPI_TS_TAGS='"$tag"$'\nprintf ran\n'
		[[ $rrc == 90 && $rout != *ran* ]] || bad "exit $rrc: $rout"
	else
		bad "no apply connection"
	fi

	# --- apply, settings, ip (plan S6 flow) ---------------------------------------------------------------
	changed() { # settings|ip ID: that mode's output when it starts a change
		printf 'opi-tailscale: %s\n' 'preflight pass' "change $1" "state changing change $2"
	}
	# confirmed_ids: the change IDs confirm was called with, in order
	confirmed_ids() {
		local l out=
		while IFS= read -r l; do
			[[ $l != 'SSH confirm '* ]] || { l=${l#*id=}; out+=${out:+ }${l%% *}; }
		done <<<"$jlog"
		REPLY=$out
	}
	st() { printf 'opi-tailscale: node %s\nopi-tailscale: state %s change %s' "$jnode" "$1" "${2-$jida}"; }

	t "job: apply is followed by settings, and ip is left out without OPI_TS_IP"
	jreset
	jrun apply
	green
	modes apply status confirm settings
	confirmed_ids
	[[ $REPLY == "$jida" ]] || bad "confirmed '$REPLY'"
	jsays "state confirmed"
	t "job: a converged Pi still gets settings"
	jreset
	F_out_apply=$'opi-tailscale: preflight pass\nopi-tailscale: change none'
	jrun apply
	green
	modes apply settings
	t "job: apply, settings and ip each confirm their own change, and only they get the secret"
	jreset
	E[OPI_TS_IP]=$jip2
	F_out_settings=$(changed settings "$jids") F_out_ip=$(changed ip "$jidi")
	F_DEV_after_ip=$(devs "$(pi_dev "$jnode" "$jip2")")
	jrun apply
	green
	modes apply status confirm settings status confirm ip status confirm
	confirmed_ids
	[[ $REPLY == "$jida $jids $jidi" ]] || bad "confirmed '$REPLY'"
	n=0
	while IFS= read -r l; do
		[[ $l == 'SSH '* ]] || continue
		l=${l#SSH }
		stdin_of $((++n))
		case ${l%% *} in
		apply | settings | ip) [[ $REPLY == *OPI_IN_TAILSCALE_OAUTH_CLIENT_SECRET="$jsecret"$'\n'* ]] || bad "${l%% *} needs the secret" ;;
		*) [[ $REPLY != *"$jsecret"* ]] || bad "${l%% *} got the secret" ;;
		esac
	done <<<"$jlog"

	t "job: status is polled every 10 s until awaiting-confirm"
	jreset
	F_out_status_1=$(st changing) F_out_status_2=$(st changing)
	jrun apply
	green
	modes apply status status status confirm settings
	n=0
	while IFS= read -r l; do [[ $l != 'WAIT 10' ]] || ((++n)); done <<<"$jlog"
	((n >= 2)) || bad "$n waits of 10 s"
	t "job: a status connection that fails is tried again"
	jreset
	F_rc_status_1=203 F_out_status_1= F_rc_status_2=206 F_out_status_2=
	jrun apply
	green
	modes apply status status status confirm settings
	t "job: a change that never settles ends red within 8 minutes"
	jreset
	F_out_status=$(st changing)
	jrun apply
	red
	n=0 w=0
	for v in $seq; do [[ $v != status ]] || ((++n)); done
	while IFS= read -r l; do [[ $l != WAIT* ]] || ((w += ${l#WAIT })); done <<<"$jlog"
	((n >= 31 && n <= 49)) || bad "$n status connections (the Pi's timer is 300 s, the limit 8 minutes)"
	((w <= 490)) || bad "waited $w s"
	[[ $seq != *confirm* && $seq != *settings* ]] || bad "went on: $seq"

	for rc in 13 10 1; do
		t "job: status ending $rc is red at once"
		jreset
		F_rc_status=$rc F_out_status=$(st awaiting-confirm)
		jrun apply
		red
		modes apply status
	done
	for v in '11 rolled-back' '12 rollback-failed'; do
		t "job: status reports ${v#* }"
		jreset
		F_rc_status=${v%% *} F_out_status=$(st "${v#* }")
		jrun apply
		red
		modes apply status
		jsays "state ${v#* }"
	done
	t "job: another run's change awaits confirmation: not confirmed"
	jreset
	F_out_status=$(st awaiting-confirm "$jids")
	jrun apply
	red
	[[ $seq != *confirm* && $seq != *settings* ]] || bad "went on: $seq"
	for v in 'awaiting-confirm change $(true)' 'awaiting-confirm change aaaa' 'awaiting-confirm'; do
		t "job: status '$v' is not confirmed"
		jreset
		F_out_status="opi-tailscale: node $jnode"$'\n'"opi-tailscale: state $v"
		jrun apply
		red
		[[ $seq != *confirm* ]] || bad "confirmed: $seq"
	done

	for rc in 13 11; do
		t "job: confirm ending $rc is red"
		jreset
		F_rc_confirm=$rc F_out_confirm=$(st rolled-back)
		jrun apply
		red
		modes apply status confirm
	done
	t "job: confirm that does not read confirmed is red"
	jreset
	F_out_confirm=$(st awaiting-confirm)
	jrun apply
	red
	[[ $seq != *settings* ]] || bad "went on: $seq"

	# any non-zero apply ends red, with nothing after it
	for rc in 1 10 11 12 203 206; do
		t "job: apply ending $rc is red"
		jreset
		E[OPI_TS_IP]=$jip2
		F_rc_apply=$rc
		((rc != 1)) || F_out_apply=$'opi-tailscale: preflight pass\nopi-tailscale: change none\nopi-tailscale: warn settings-not-applied'
		jrun apply
		red
		modes apply
		((rc != 1)) || jsays 'warn settings-not-applied'
	done
	for v in awaiting-confirm changing; do
		t "job: apply ending 13 while a change is $v confirms nothing"
		jreset
		F_rc_apply=13 F_out_apply="opi-tailscale: state $v change $jids" F_out_status=$(st awaiting-confirm "$jids")
		jrun apply
		red
		modes apply
		jsays "state $v"
	done
	for m in settings ip; do
		for rc in 10 13; do
			t "job: $m ending $rc is red"
			jreset
			E[OPI_TS_IP]=$jip2
			printf -v "F_rc_$m" %s "$rc"
			printf -v "F_out_$m" %s "opi-tailscale: state awaiting-confirm change $jids"
			jrun apply
			red
			if [[ $m == settings ]]; then modes apply status confirm settings; else modes apply status confirm settings ip; fi
		done
	done
	t "job: a settings change that is rolled back is red, and ip does not start"
	jreset
	E[OPI_TS_IP]=$jip2
	F_out_settings=$(changed settings "$jids") F_out_status_2=$(st rolled-back "$jids") F_rc_status_2=11
	jrun apply
	red
	modes apply status confirm settings status
	t "job: an ip change that is rolled back is red"
	jreset
	E[OPI_TS_IP]=$jip2
	F_out_ip=$(changed ip "$jidi") F_out_status_2=$(st rolled-back "$jidi") F_rc_status_2=11
	jrun apply
	red
	modes apply status confirm settings ip status
	t "job: settings finds the image not converged"
	jreset
	E[OPI_TS_IP]=$jip2
	F_out_settings=$'opi-tailscale: preflight pass\nopi-tailscale: change replace'
	jrun apply
	red
	modes apply status confirm settings
	for m in settings ip; do
		t "job: $m could not ask the control server"
		jreset
		E[OPI_TS_IP]=$jip2
		printf -v "F_out_$m" %s $'opi-tailscale: preflight pass\nopi-tailscale: warn api-failed\nopi-tailscale: change none'
		jrun apply
		red
		jsays 'warn api-failed'
	done

	# --- the node ID (plan S6, identity recovery) ---------------------------------------------------------
	# stopped: after the apply call, at most the one status connection that verifies a new node
	stopped() {
		red
		[[ $seq == apply || $seq == 'apply status' ]] || bad "connections went on: $seq"
	}
	# recovered NODE IP [OTHER...]: after apply the API shows the Pi as NODE at IP, which the Pi reports too
	recovered() {
		F_DEV_after_apply=$(devs "$(other_dev)" "$(pi_dev "$1" "$2")" "${@:3}")
		F_pinode=$1
	}
	t "job: a node replaced between the probe and apply stops the job"
	jreset
	F_DEV_after_probe=$(devs "$(pi_dev "$jnode2" "$jip2")")
	jrun apply
	red
	modes
	t "job: a recovered identity is followed once the Pi confirms its ID"
	jreset
	recovered "$jnode2" "$jip3"
	jrun apply
	green
	modes apply status confirm settings
	for m in status confirm settings; do
		hosts_of "$m"
		[[ $REPLY == "$jip3" ]] || bad "$m went to '$REPLY'"
	done
	t "job: the replaced machine is still listed, offline"
	jreset
	recovered "$jnode2" "$jip3" "$(pi_dev "$jnode" "$jip" true 2099-01-01T00:00:00Z false false)"
	jrun apply
	green
	modes apply status confirm settings
	hosts_of confirm
	[[ $REPLY == "$jip3" ]] || bad "confirm went to '$REPLY'"
	t "job: recovery of the identity that holds OPI_TS_IP"
	jreset
	E[OPI_TS_IP]=$jip2
	recovered "$jnode2" "$jip2"
	jrun apply
	green
	modes apply status confirm settings ip
	t "job: the Pi reports another ID than the new device's"
	jreset
	recovered "$jnode2" "$jip3"
	F_pinode=nSENTINELNODE3
	jrun apply
	stopped
	t "job: the Pi reports the old ID while the API shows a new device"
	jreset
	recovered "$jnode2" "$jip3"
	F_pinode=$jnode
	jrun apply
	stopped
	t "job: a new node ID that status does not report"
	jreset
	recovered "$jnode2" "$jip3"
	F_out_status="opi-tailscale: state awaiting-confirm change $jida"
	jrun apply
	stopped
	for v in "unauthorized|$host|$tag|false|2099-01-01T00:00:00Z" "expired|$host|$tag|true|2001-01-01T00:00:00Z" \
		"under another name|sentinelelse|tag:sentinelelse|true|2099-01-01T00:00:00Z"; do
		IFS='|' read -r what name tags auth exp <<<"$v"
		t "job: a new node that is $what is never contacted"
		jreset
		F_DEV_after_apply=$(devs "$(dev "$jnode2" "$name" "$tags" "$jip3" "$auth" "$exp")")
		F_pinode=$jnode2
		jrun apply
		red
		modes apply
		never_host "$jip3"
	done
	t "job: the node loses its authorization after apply"
	jreset
	F_DEV_after_apply=$(devs "$(pi_dev "$jnode" "$jip" false)")
	jrun apply
	red
	modes apply
	t "job: the same node with a new address is followed"
	jreset
	F_DEV_after_apply=$(devs "$(pi_dev "$jnode" "$jip3")")
	jrun apply
	green
	hosts_of confirm
	[[ $REPLY == "$jip3" ]] || bad "confirm went to '$REPLY'"
	t "job: a new node that cannot be reached yet is tried again"
	jreset
	recovered "$jnode2" "$jip3"
	F_rc_status_1=203 F_out_status_1=
	jrun apply
	green
	modes apply status status confirm settings
	t "job: the node changes between status and confirm"
	jreset
	F_DEV_after_status=$(devs "$(pi_dev "$jnode2" "$jip3")")
	jrun apply
	red
	modes apply status
	never_host "$jip3"
	t "job: a node ID change during settings is not accepted"
	jreset
	E[OPI_TS_IP]=$jip2
	F_out_settings=$(changed settings "$jids")
	F_DEV_after_settings=$(devs "$(pi_dev "$jnode2" "$jip3")")
	F_pinode=$jnode
	jrun apply
	red
	modes apply status confirm settings
	never_host "$jip3"

	t "job: a new node that reports its ID but not this run's change is not adopted"
	for v in "" $'\n'"opi-tailscale: state awaiting-confirm change $jids"; do
		jreset
		recovered "$jnode2" "$jip3"
		F_out_status="opi-tailscale: node $jnode2$v"
		jrun apply
		stopped
		jsays 'the Pi does not confirm the new node ID'
	done

	# --- a device list that fails between phases ----------------------------------------------------
	t "job: two failed device lookups between phases are retried"
	jreset
	F_flaky=2 F_flaky_after=confirm
	jrun apply
	green
	modes apply status confirm settings
	t "job: the device lookups between phases are 5 s apart"
	jreset
	F_flaky=2 F_flaky_after=confirm
	jrun apply
	n=0
	while IFS= read -r l; do [[ $l != "WAIT 5" ]] || ((++n)); done <<<"$jlog"
	((n == 2)) || bad "$n waits of 5 s"
	t "job: a device list that stays down between phases ends red"
	jreset
	F_flaky=3 F_flaky_after=confirm
	jrun apply
	red
	modes apply status confirm

	# --- OPI_TS_IP (FR-017) ---------------------------------------------------------------------------
	for m in check apply; do
		t "job: $m connects to the API's address, not to OPI_TS_IP"
		jreset
		E[OPI_TS_IP]=$jip2
		jrun "$m"
		green
		never_host "$jip2"
	done
	modes apply status confirm settings ip
	t "job: a refused address change is red"
	jreset
	E[OPI_TS_IP]=$jip2
	F_out_ip=$(changed ip "$jidi")
	F_out_status_2="opi-tailscale: node $jnode"$'\n''opi-tailscale: warn ip-refused'$'\n'"opi-tailscale: state awaiting-confirm change $jidi"
	jrun apply
	red
	modes apply status confirm settings ip status confirm
	jsays 'warn ip-refused'
	t "job: the new address is used once ip changed it and the API shows this node holding it"
	jreset
	E[OPI_TS_IP]=$jip2
	F_out_ip=$(changed ip "$jidi")
	F_DEV_after_ip=$(devs "$(pi_dev "$jnode" "$jip2")")
	jrun apply
	green
	hosts_of status
	[[ $REPLY == "$jip $jip2" ]] || bad "status went to '$REPLY'"
	hosts_of confirm
	[[ $REPLY == "$jip $jip2" ]] || bad "confirm went to '$REPLY'"
	hosts_of ip
	[[ $REPLY == "$jip" ]] || bad "the ip call itself went to '$REPLY'"
	t "job: the API does not show the change yet: OPI_TS_IP is not contacted"
	jreset
	E[OPI_TS_IP]=$jip2
	F_out_ip=$(changed ip "$jidi")
	jrun apply
	never_host "$jip2"
	t "job: another node holds OPI_TS_IP"
	jreset
	E[OPI_TS_IP]=$jip2
	F_DEV=$(devs "$(pi_dev)" "$(dev nSENTINELOTHER sentinelother tag:sentinelother "$jip2")")
	F_out_ip=$'opi-tailscale: preflight pass\nopi-tailscale: warn ip-taken\nopi-tailscale: change none'
	jrun apply
	red
	modes apply status confirm settings ip
	never_host "$jip2"
	jsays 'warn ip-taken'
	t "job: ip claims a change while the API shows another node holding OPI_TS_IP"
	jreset
	E[OPI_TS_IP]=$jip2
	F_DEV=$(devs "$(pi_dev)" "$(dev nSENTINELOTHER sentinelother tag:sentinelother "$jip2")")
	F_out_ip=$(changed ip "$jidi")
	jrun apply
	never_host "$jip2"

	# --- the cleanup step ---------------------------------------------------------------------------------
	# a fake /proc; kill is a function that only records
	proc=$dir/$id.proc.
	cleanf=$dir/$id.clean
	src=${SRUN[mstep + 1]-}
	src=${src//'/proc/[0-9]*/cmdline'/"$proc[0-9]*"}
	printf '%s' "${src//\/proc\//$proc}" >"$cleanf"
	printf '%s\n' "$jbody" 'kill() { jl "KILL $*"; }' >"$dir/$id.cstubs"
	# cleanup CMDLINE_OF_101: runs the step with that process and an unrelated one
	cleanup() {
		printf '%s\0' $1 >"${proc}101"
		printf '%s\0' bash sentinel >"${proc}102"
		: >"$jlogf"
		(
			export JLOG=$jlogf BASH_ENV=$dir/$id.cstubs
			PATH='' "$BASH" --noprofile --norc "$cleanf"
		) >"$outf" 2>&1
		jrc=$?
		jlog=$(<"$jlogf")
	}
	t "job: the cleanup ends a join that is left over, and nothing else"
	cleanup 'bash /usr/local/bin/dilu-env --dilu-run bash'
	[[ $jrc == 0 && $jlog == $'KILL -TERM 101\nWAIT 15' ]] || bad "exit $jrc: ${jlog//$'\n'/ | }"
	t "job: the cleanup does nothing without a join"
	cleanup 'bash /usr/local/bin/dilu-env bash'
	[[ $jrc == 0 && -z $jlog ]] || bad "exit $jrc: ${jlog//$'\n'/ | }"
fi

((fail)) || echo "ok opi-tailscale: fake Pi scenarios passed"
exit "$fail"
