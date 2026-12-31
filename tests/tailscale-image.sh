#!/usr/bin/bash
# Checks docker-images/tailscale/ (specs/022-opi-tailscale, step S2; ACs 001, 002, 004, 005, 006, 020) as text,
# including what image-inputs.sh prints for it. Whether the image works is proven by its smoke.sh in the image
# workflow; what that smoke.sh must exercise is listed here.
#
# INTERFACE the engineer must provide in docker-images/tailscale/
#   versions.env   exactly TAILSCALE_VERSION, GO_VERSION (x.y.z), GOLANG_SHA256, DISTROLESS_SHA256 (64 hex)
#   Dockerfile     those four as ARG without a default before the first FROM; no literal version or digest.
#                  Every go build carries GOOS=$TARGETOS GOARCH=$TARGETARCH as a command prefix, and nothing
#                  else (ENV, ARG, export, other commands) sets GOOS or GOARCH.
#   features.txt   "keep <name>" or "omit <name>" lines; the omit names are the plan's remove list
#   platforms, tags, go.mod, go.sum, entrypoint/main.go, README.md, smoke.sh
#   smoke.sh       calls the CLI as "tailscale <args>" or through a helper named ts ("ts lock status"), names the
#                  status fields as Self.ID, Self.Tags, Self.Online, and holds the Pi's docker flags spelled as in
#                  the plan (one option, one space, its value)
# ponytail: line-based reading with continuation lines joined and comments dropped; a row in smoke.sh that only
# prints the words passes. The reviewer reads smoke.sh; CI running it is the proof.
# Bash builtins only (dilu-runner has no coreutils). Run: bash tests/tailscale-image.sh
set -uo pipefail
cd "${0%/*}/.." || exit 1

dir=docker-images/tailscale
declare -a msgs=()
add() { msgs+=("FAIL $1: [$2] $3"); }

# logical_lines TEXT: one line per instruction or command line, continuation lines joined, comments dropped.
logical_lines() {
	local line cur="" t
	while IFS= read -r line || [[ -n $line ]]; do
		line=${line%$'\r'}
		t=${line#"${line%%[![:space:]]*}"}
		[[ $t == '#'* ]] && continue
		if [[ $line == *'\' ]]; then
			cur+="${line%\\} "
			continue
		fi
		cur+=$line
		[[ -n ${cur//[[:space:]]/} ]] && printf '%s\n' "$cur"
		cur=""
	done <<<"$1"
	[[ -n ${cur//[[:space:]]/} ]] && printf '%s\n' "$cur"
	return 0
}

# read_file PATH: REPLY is the whole file; a missing file is a finding.
read_file() {
	REPLY=""
	if [[ ! -f $1 ]]; then
		add "$1" missing "the file does not exist yet (022 S2)"
		return 1
	fi
	IFS= read -r -d '' REPLY <"$1" || true
}

# check_go_env NAME LINE: GOOS and GOARCH appear only as the prefix of a go build command, and every go build
# has both, so neither the featuretags run nor either binary is built for the wrong platform.
check_go_env() {
	local name=$1 line=$2 cmd w os arch
	while [[ $line =~ \"[^\"]*\" ]]; do line=${line/"${BASH_REMATCH[0]}"/Q}; done
	line=${line//&&/$'\n'}
	line=${line//||/$'\n'}
	line=${line//;/$'\n'}
	line=${line//|/$'\n'}
	while IFS= read -r cmd; do
		os="" arch=""
		while :; do
			cmd=${cmd#"${cmd%%[![:space:]]*}"}
			w=${cmd%%[[:space:]]*}
			[[ $w == @(RUN|if|then|do|else|env|exec|--*) || $w =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || break
			[[ $w == GOOS=* ]] && os=${w#GOOS=}
			[[ $w == GOARCH=* ]] && arch=${w#GOARCH=}
			cmd=${cmd#"$w"}
		done
		if [[ $cmd =~ ^go[[:space:]]+build([[:space:]]|$) ]]; then
			[[ $os == @(\$TARGETOS|\$\{TARGETOS\}) && $arch == @(\$TARGETARCH|\$\{TARGETARCH\}) ]] ||
				add "$name" go-cross "go build needs the prefix GOOS=\$TARGETOS GOARCH=\$TARGETARCH"
		elif [[ -n $os$arch || $cmd =~ ^export[[:space:]].*GO(OS|ARCH) ]]; then
			add "$name" go-cross "GOOS or GOARCH set on a command that is not go build"
		fi
	done <<<"$line"
}

# check_dockerfile NAME TEXT
check_dockerfile() {
	local name=$1 text=$2 line all="" first_from="" last_from="" k builds=0 seen_from=0 env="" p_dl=-1 p_arg=-1 n=0 final_run=0
	local -A early=()
	while IFS= read -r line; do
		((n++))
		all+=$line$'\n'
		case $line in
		FROM\ *)
			seen_from=1
			[[ -n $first_from ]] || first_from=$line
			last_from=$line
			final_run=0
			;;
		ARG\ *)
			((seen_from)) || for k in ${line#ARG }; do early[${k%%=*}]=1; done
			[[ $line =~ (TAILSCALE_VERSION|GO_VERSION|GOLANG_SHA256|DISTROLESS_SHA256)= ]] &&
				add "$name" literal "ARG ${BASH_REMATCH[1]} must have no default: versions.env holds it"
			[[ $line == *TARGETARCH* ]] && ((p_arg < 0)) && p_arg=$n
			[[ $line =~ GO(OS|ARCH) ]] && add "$name" go-cross "no ARG may name GOOS or GOARCH"
			;;
		ENV\ *)
			env+=" ${line#ENV }"
			[[ $line =~ GO(OS|ARCH) ]] && add "$name" go-cross "no ENV may set GOOS or GOARCH: featuretags runs on the build platform"
			;;
		RUN\ *)
			check_go_env "$name" "$line"
			[[ $line == *'go build'* ]] && ((builds++))
			[[ $line == *'go mod download'* ]] && ((p_dl < 0)) && p_dl=$n
			final_run=1
			;;
		esac
	done < <(logical_lines "$text")

	[[ $all =~ [0-9a-f]{64} ]] && add "$name" literal "a literal digest; use \${GOLANG_SHA256} and \${DISTROLESS_SHA256}"
	[[ $all =~ [0-9]+\.[0-9]+\.[0-9]+ ]] && add "$name" literal "a literal version ${BASH_REMATCH[0]}; versions.env holds versions"
	for k in TAILSCALE_VERSION GO_VERSION GOLANG_SHA256 DISTROLESS_SHA256; do
		[[ -n ${early[$k]:-} ]] || add "$name" args "ARG $k must be declared before the first FROM"
	done
	[[ $first_from == *'--platform=$BUILDPLATFORM'* || $first_from == *'--platform=${BUILDPLATFORM}'* ]] ||
		add "$name" builder "the builder stage runs on --platform=\$BUILDPLATFORM"
	[[ $first_from == *'golang:${GO_VERSION}-alpine@sha256:${GOLANG_SHA256}'* ]] ||
		add "$name" builder "the builder is golang:\${GO_VERSION}-alpine@sha256:\${GOLANG_SHA256}"
	[[ $last_from == 'FROM gcr.io/distroless/static-debian13@sha256:${DISTROLESS_SHA256}'* ]] ||
		add "$name" final "the last stage is gcr.io/distroless/static-debian13@sha256:\${DISTROLESS_SHA256}"
	((final_run == 0)) || add "$name" final "the last stage is COPY only: a RUN there needs QEMU for arm64"
	for k in 'CGO_ENABLED=0' 'GOTOOLCHAIN=local' 'GOPROXY=https://proxy.golang.org' 'GOSUMDB=sum.golang.org'; do
		[[ " $env " == *" $k "* ]] || add "$name" go-env "ENV needs $k"
	done
	[[ $env =~ GOFLAGS=\"[^\"]*-mod=readonly && $env =~ GOFLAGS=\"[^\"]*-buildvcs=false ]] ||
		add "$name" go-env 'ENV needs GOFLAGS="-mod=readonly -buildvcs=false"'
	((p_dl >= 0 && p_arg > p_dl)) || add "$name" cache "go mod download must come before ARG TARGETOS TARGETARCH"
	((builds)) || add "$name" go-cross "no go build"
	for k in 'featuretags --list' 'features.txt' '--add=cli' '--remove=' '-tags' '-trimpath' '-s -w' 'CGO_ENABLED=0' \
		'tailscale.com/version.longStamp=' 'tailscale.com/version.shortStamp=' 'go version -m' '17000000' 'TAILSCALE_VERSION'; do
		[[ $all == *"$k"* ]] || add "$name" build-rule "missing: $k"
	done
	for k in 'TS_NO_LOGS_NO_SUPPORT=true' 'TS_DEBUG_FIREWALL_MODE=nftables' 'HOME=/tmp' 'XDG_CACHE_HOME=/tmp/.cache'; do
		[[ " $env " == *" $k "* ]] || add "$name" runtime-env "ENV needs $k"
	done
	[[ ${all,,} == *upx* ]] && add "$name" upx "UPX is not allowed (FR-002)"
}

# check_smoke NAME TEXT: one row per line of the plan's parity table and smoke paragraph.
check_smoke() {
	local name=$1 code row ts
	code=$(logical_lines "$2")
	ts='(^|[^A-Za-z0-9_-])(tailscale|ts)[[:space:]]+([^|;&]*[[:space:]])?'
	local -a rows=(
		"both command names|(^|[^A-Za-z0-9_-])tailscaled([^A-Za-z0-9_-]|$)"
		"the exact --version line|docker run --rm --network none --cap-drop ALL --read-only \"?\\$\\{?[A-Za-z_0-9]+\\}?\"? --version"
		"config file|--config[= ]"
		"config Version|(\"Version\"|Version:)"
		"config Locked|Locked"
		"config AuthKey|AuthKey"
		"config ServerURL|ServerURL"
		"config Hostname|Hostname"
		"config acceptDNS off|acceptDNS\"?[[:space:]]*:[[:space:]]*false"
		"config acceptRoutes off|acceptRoutes\"?[[:space:]]*:[[:space:]]*false"
		"config SSH off|RunSSHServer\"?[[:space:]]*:[[:space:]]*false"
		"get shows the settings|${ts}get([[:space:]]|$)"
		"resolv.conf unchanged|/etc/resolv\\.conf"
		"advertised routes|AdvertiseRoutes"
		"advertised exit node|AdvertiseExitNode"
		"second node uses the exit node|--exit-node"
		"second node accepts the route|--accept-routes([= ]|$)"
		"name lookup through the exit node|(nslookup|getent hosts|dig |dns query)"
		"--port|--port"
		"extra daemon args|TS_TAILSCALED_EXTRA_ARGS"
		"--statedir|--statedir"
		"--socket|--socket"
		"non-root set refused|(--user|-u )"
		"refused by the daemon, not by docker|access denied"
		"version|${ts}version"
		"ip -4|${ts}ip -4"
		"status|${ts}status"
		"status --json --peers=false|status --json --peers=false"
		"field BackendState|BackendState"
		"field Self.ID|Self\\.ID"
		"field Self.Tags|Self\\.Tags"
		"field Self.Online|Self\\.Online"
		"up prints a login URL|${ts}up([[:space:]]|$)"
		"login URL within 20 s|(^|[^0-9])20([^0-9]|$)"
		"get advertise-routes|get advertise-routes"
		"tailnet lock status (tailnetlock)|${ts}lock status"
		"netcheck|netcheck --help"
		"set accept-routes|set --accept-routes=false"
		"tailscale0 exists|tailscale0"
		"nftables ts- chains|ts-"
		"headscale pinned by digest|headscale[^[:space:]]*@sha256:[0-9a-f]{64}"
		"second node pinned by digest|tailscale/tailscale[^[:space:]]*@sha256:[0-9a-f]{64}"
		"embedded relay|derp"
		"no public relay|urls:[[:space:]]*\\[\\]"
		"private network|docker network create"
		"read-only root|--read-only"
		"tmpfs|--tmpfs /tmp:rw,noexec,nosuid,nodev,size=16m"
		"drop all capabilities|--cap-drop ALL"
		"NET_ADMIN|--cap-add NET_ADMIN"
		"NET_RAW, as on the Pi|--cap-add NET_RAW"
		"no-new-privileges|--security-opt no-new-privileges"
		"TUN device|--device /dev/net/tun"
		"memory limit|--memory 128m --memory-swap 128m"
		"GOMEMLIMIT|GOMEMLIMIT=96MiB"
		"pids limit|--pids-limit 64"
		"log caps|--log-opt max-size=1m --log-opt max-file=1"
		"unpacked size limit (AC-001)|22000000"
		"compressed size limit (AC-001)|9000000"
		"compressed size measured|gzip"
		"file listing (AC-006)|docker export"
		"idle for 60 s (AC-002)|sleep 60"
		"resident memory limit (AC-002)|(30MiB|(^|[^0-9])30([^0-9]|$)|30720|31457280)"
	)
	for row in "${rows[@]}"; do
		[[ $code =~ ${row#*|} ]] || add "$name" smoke "parity row not exercised: ${row%%|*}"
	done
}

# Every "tailscale <sub>" the Pi scripts run is exercised by the smoke test (FR-025).
check_script_subcommands() {
	local f line rest sub smoke=$1
	for f in scripts/opi/*.sh; do
		while IFS= read -r line; do
			rest=$line
			while [[ $rest =~ (^|[\'[:space:]\(])tailscale[[:space:]]+([a-z][a-z-]*) ]]; do
				sub=${BASH_REMATCH[2]}
				rest=${rest#*"${BASH_REMATCH[0]}"}
				# "docker exec tailscale tailscale": the first word is the container name
				[[ $sub == tailscale ]] && { rest=" tailscale$rest"; continue; }
				[[ $smoke =~ (^|[^A-Za-z0-9_-])(tailscale|ts)[[:space:]]+([^|\;\&]*[[:space:]])?$sub([^A-Za-z0-9_-]|$) ]] ||
					add "$dir/smoke.sh" subcommand "$f runs tailscale $sub, smoke.sh does not"
			done
		done < <(logical_lines "$(<"$f")")
	done
}

# --- the real folder -----------------------------------------------------------------------------------------
declare -A pin=()
if read_file "$dir/versions.env"; then
	while IFS== read -r k v; do [[ -n $k ]] && pin[$k]=$v; done <<<"$REPLY"
	((${#pin[@]} == 4)) || add "$dir/versions.env" keys "needs exactly four keys, found ${#pin[@]}"
	for k in TAILSCALE_VERSION GO_VERSION; do
		[[ ${pin[$k]:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || add "$dir/versions.env" keys "$k must be x.y.z"
	done
	for k in GOLANG_SHA256 DISTROLESS_SHA256; do
		[[ ${pin[$k]:-} =~ ^[0-9a-f]{64}$ ]] || add "$dir/versions.env" keys "$k must be 64 hex digits without sha256:"
	done
fi
ver=${pin[TAILSCALE_VERSION]:-}
if read_file "$dir/tags"; then
	[[ -n $ver && $REPLY == "$ver"$'\n' ]] || add "$dir/tags" version "tags must be the one line TAILSCALE_VERSION"
fi
if read_file "$dir/platforms"; then
	[[ $REPLY == $'linux/arm64\n' ]] || add "$dir/platforms" platforms "must be the one line linux/arm64"
fi
if read_file "$dir/go.mod"; then
	gomod=$(logical_lines "$REPLY")
	[[ $gomod =~ (^|$'\n')[[:space:]]*(replace|exclude)[[:space:]\(] ]] && add "$dir/go.mod" replace "no replace or exclude (FR-001)"
	[[ -n $ver && $gomod =~ (^|$'\n')(require)?[[:space:]]+tailscale\.com[[:space:]]+v${ver//./\\.}([[:space:]]|$'\n'|$) ]] ||
		add "$dir/go.mod" version "go.mod must require tailscale.com at TAILSCALE_VERSION"
fi
if read_file "$dir/go.sum"; then
	[[ -n $ver && $REPLY == *"tailscale.com v$ver h1:"* ]] || add "$dir/go.sum" version "go.sum holds no checksum for tailscale.com at TAILSCALE_VERSION"
fi
read_file "$dir/entrypoint/main.go" || true
read_file "$dir/README.md" || true

omit='ace acme androidbin androiddns appconnectors aws bird cachenetmap capture cliconndiag clientupdate colorable completion
completion_scripts conn25 dbus debug debugeventbus debugportmapper desktop_sessions dnsresolvecache doctor drive
favorites flashappliance gro identityfederation iptables kube logtail netlog netstack networkmanager outboundproxy portlist
posture qrcodes relayserver remoteconfig resolved serve serviceclientprefs ssh synology syslog syspolicy systray taildrop tap tpm wakeonlan webbrowser
webclient'
# parity table: features the Pi depends on
keep='cli advertiseroutes advertiseexitnode dns peerapiserver unixsocketidentity health ipnbus tailnetlock
udptransport nattraversal portmapper listenrawdisco osrouter useexitnode useroutes'
if read_file "$dir/features.txt"; then
	declare -A feat=() want=()
	while IFS= read -r line; do
		if [[ ! $line =~ ^(keep|omit)\ ([a-z0-9_]+)$ ]]; then
			add "$dir/features.txt" grammar "not a keep or omit line: $line"
			continue
		fi
		[[ -z ${feat[${BASH_REMATCH[2]}]:-} ]] || add "$dir/features.txt" grammar "listed twice: ${BASH_REMATCH[2]}"
		feat[${BASH_REMATCH[2]}]=${BASH_REMATCH[1]}
	done <<<"${REPLY%$'\n'}"
	for f in $omit; do
		want[$f]=1
		[[ ${feat[$f]:-} == omit ]] || add "$dir/features.txt" remove-list "the plan removes $f"
	done
	for f in "${!feat[@]}"; do
		[[ ${feat[$f]} != omit || -n ${want[$f]:-} ]] || add "$dir/features.txt" remove-list "$f is omitted and is not on the plan's list"
	done
	for f in $keep; do
		[[ ${feat[$f]:-} == keep ]] || add "$dir/features.txt" parity "$f must be kept"
	done
fi
if read_file "$dir/Dockerfile"; then check_dockerfile "$dir/Dockerfile" "$REPLY"; fi
if read_file "$dir/smoke.sh"; then
	check_smoke "$dir/smoke.sh" "$REPLY"
	check_script_subcommands "$(logical_lines "$REPLY")"
fi

# what the image workflow gets for this folder: the real script on the real files
if out=$("$BASH" scripts/ci/image-inputs.sh tailscale 2>&1); then
	want_out=""
	for k in TAILSCALE_VERSION GO_VERSION GOLANG_SHA256 DISTROLESS_SHA256; do
		[[ $'\n'$out$'\n' == *$'\n'"arg $k=${pin[$k]:-unset}"$'\n'* ]] || add image-inputs.sh args "no arg line for $k"
	done
	[[ $'\n'$out$'\n' == *$'\n'"tag ${ver:-unset}"$'\n'* ]] || add image-inputs.sh tag "no tag line with the version"
	[[ $'\n'$out$'\n' == *$'\n'"platform linux/arm64"$'\n'* ]] || add image-inputs.sh platform "no line: platform linux/arm64"
else
	add image-inputs.sh run "fails for the tailscale folder: $out"
fi

fail=0
if ((${#msgs[@]})); then
	printf '%s\n' "${msgs[@]}"
	fail=1
fi

# --- the limits, run: each comparison and file pattern is taken from the source and evaluated at its boundary ----
# The rows above only find the numbers as substrings: "-lt", or a limit with one more digit, would satisfy them.
# at_limit FILE VAR LIMIT TEXT: TEXT holds "((VAR <= LIMIT)) || fail", which passes at LIMIT and fails one over.
at_limit() {
	local file=$1 var=$2 limit=$3 re="\\(\\(($2 <= [0-9]+)\\)\\) \\|\\| fail "
	[[ $4 =~ $re ]] || { add "$file" limit "no ((${var} <= N)) || fail line"; return; }
	local expr=${BASH_REMATCH[1]}
	local "$var"
	printf -v "$var" %s "$limit"
	((expr)) || add "$file" limit "$var of exactly $limit must pass, the test is ($expr)"
	printf -v "$var" %s "$((limit + 1))"
	((expr)) && add "$file" limit "$var of $((limit + 1)) must fail, the test is ($expr)"
}
msgs=()
smoke="" dockerfile=""
read_file "$dir/smoke.sh" && smoke=$REPLY
read_file "$dir/Dockerfile" && dockerfile=$REPLY
at_limit "$dir/smoke.sh" unpacked 22000000 "$smoke"
at_limit "$dir/smoke.sh" packed 9000000 "$smoke"
at_limit "$dir/smoke.sh" rss 30720 "$smoke"
[[ $smoke == *'[[ -n $rss ]] && ((rss <= 30720)) || fail'* ]] || add "$dir/smoke.sh" limit "an empty rss must fail"
re='test "\$size" (-[a-z]+) ([0-9]+);'
if [[ $dockerfile =~ $re ]]; then
	op=${BASH_REMATCH[1]} n=${BASH_REMATCH[2]}
	test 17000000 "$op" "$n" || add "$dir/Dockerfile" limit "a binary of exactly 17000000 bytes must pass ($op $n)"
	test 17000001 "$op" "$n" && add "$dir/Dockerfile" limit "a binary of 17000001 bytes must fail ($op $n)"
else
	add "$dir/Dockerfile" limit 'no test "$size" <op> N line'
fi

# AC-006: smoke.sh's two patterns over the "docker export | tar -tv" listing
re="! grep -E '([^']*(busybox)[^']*)' \"\\\$tmp/list\""
shells="" suid=""
[[ $smoke =~ $re ]] && shells=${BASH_REMATCH[1]}
re="! grep -E '(\\^-[^']*)' \"\\\$tmp/list\""
[[ $smoke =~ $re ]] && suid=${BASH_REMATCH[1]}
if [[ -z $shells || -z $suid ]]; then
	add "$dir/smoke.sh" listing "the shell or setuid pattern was not found"
else
	row='0/0 100 2026-12-31 14:11'
	for f in bin/sh usr/bin/bash usr/bin/dash bin/ash usr/bin/zsh bin/busybox usr/bin/apt usr/bin/apt-get sbin/apk \
		usr/bin/dpkg usr/bin/rpm usr/bin/yum usr/bin/dnf 'bin/sh -> busybox' lib/libc.so usr/lib/libc.so.6 \
		lib/ld-musl-x86_64.so.1; do
		[[ "-rwxr-xr-x $row $f" =~ $shells ]] || add "$dir/smoke.sh" listing "not rejected: $f"
	done
	for f in usr/local/bin/tailscaled 'usr/local/bin/tailscale -> tailscaled' usr/local/bin/entrypoint etc/passwd \
		etc/ssl/certs/ca-certificates.crt usr/share/licenses/tailscale/LICENSE usr/share/zoneinfo/Asia/Jakarta; do
		[[ "-rwxr-xr-x $row $f" =~ $shells ]] && add "$dir/smoke.sh" listing "wrongly rejected: $f"
	done
	for f in -rwsr-xr-x -rwxr-sr-x -rwSr--r-- -rw-r-Sr--; do
		[[ "$f $row usr/bin/x" =~ $suid ]] || add "$dir/smoke.sh" listing "setuid or setgid not rejected: $f"
	done
	for f in -rwxr-xr-x drwxrwsr-x -rwxr-xr-t lrwxrwxrwx; do
		[[ "$f $row usr/bin/x" =~ $suid ]] && add "$dir/smoke.sh" listing "wrongly rejected as setuid: $f"
	done
fi
if ((${#msgs[@]})); then
	printf '%s\n' "${msgs[@]}"
	fail=1
fi

# --- fixtures: the Dockerfile rules pass a good file and name each violation --------------------------------
IFS= read -r -d '' good <<'DOCKER'
ARG TAILSCALE_VERSION
ARG GO_VERSION
ARG GOLANG_SHA256
ARG DISTROLESS_SHA256
FROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-alpine@sha256:${GOLANG_SHA256} AS build
ARG TAILSCALE_VERSION
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org \
    GOFLAGS="-mod=readonly -buildvcs=false"
COPY go.mod go.sum features.txt ./
RUN go mod download
ARG TARGETOS TARGETARCH
COPY entrypoint ./entrypoint
RUN set -eu; \
    go run tailscale.com/cmd/featuretags --list >/tmp/names; test -s features.txt; \
    tags=$(go run tailscale.com/cmd/featuretags --add=cli --remove="$omit"); \
    CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -tags "$tags" -trimpath \
        -ldflags "-s -w -X tailscale.com/version.longStamp=$TAILSCALE_VERSION -X tailscale.com/version.shortStamp=$TAILSCALE_VERSION" \
        -o /out/tailscaled tailscale.com/cmd/tailscaled; \
    CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath -o /out/entrypoint ./entrypoint; \
    go version -m /out/tailscaled | grep -q "GOARCH=$TARGETARCH"; \
    [ "$(wc -c </out/tailscaled)" -le 17000000 ]
FROM gcr.io/distroless/static-debian13@sha256:${DISTROLESS_SHA256}
COPY --from=build /out/ /usr/local/bin/
ENV TS_NO_LOGS_NO_SUPPORT=true TS_DEBUG_FIREWALL_MODE=nftables HOME=/tmp XDG_CACHE_HOME=/tmp/.cache
ENTRYPOINT ["/usr/local/bin/entrypoint"]
DOCKER

st_fail=0
msgs=()
check_dockerfile fixture "$good"
((${#msgs[@]} == 0)) || { echo "FAIL self-test: the good Dockerfile should pass, got: ${msgs[*]}"; st_fail=1; }
dmutate() { # tag old new
	local t=${good/"$2"/"$3"}
	[[ $t != "$good" ]] || { echo "FAIL self-test: mutation did not change the fixture: $2"; st_fail=1; return; }
	msgs=()
	check_dockerfile fixture "$t"
	[[ "${msgs[*]-}" == *"[$1]"* ]] || { echo "FAIL self-test: [$1] not reported for: $3 (got: ${msgs[*]-nothing})"; st_fail=1; }
}
dmutate go-cross 'GOSUMDB=sum.golang.org' 'GOSUMDB=sum.golang.org GOARCH=arm64'
dmutate go-cross 'ARG TARGETOS TARGETARCH' $'ARG TARGETOS TARGETARCH\nENV GOOS=$TARGETOS'
dmutate go-cross 'go run tailscale.com/cmd/featuretags --list' 'GOARCH=$TARGETARCH go run tailscale.com/cmd/featuretags --list'
dmutate go-cross 'GOOS=$TARGETOS GOARCH=$TARGETARCH go build' 'GOOS=$TARGETOS go build'
dmutate go-cross 'GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build' 'go build'
dmutate go-cross 'set -eu;' 'set -eu; export GOARCH=$TARGETARCH;'
dmutate go-env 'GOPROXY=https://proxy.golang.org' 'GOPROXY=direct'
dmutate go-env 'GOSUMDB=sum.golang.org' 'GOSUMDB=off'
dmutate go-env 'GOTOOLCHAIN=local' 'GOTOOLCHAIN=auto'
dmutate go-env '-mod=readonly ' ''
dmutate literal '${GOLANG_SHA256}' "$(printf 'a%.0s' {1..64})"
dmutate literal '${GO_VERSION}-alpine' '1.27.5-alpine'
dmutate literal 'ARG GO_VERSION' 'ARG GO_VERSION=1.27'
dmutate args $'ARG DISTROLESS_SHA256\n' ''
dmutate builder '--platform=$BUILDPLATFORM ' ''
dmutate final 'static-debian13' 'cc-debian13'
dmutate final 'COPY --from=build /out/ /usr/local/bin/' $'COPY --from=build /out/ /usr/local/bin/\nRUN ln -s tailscaled /usr/local/bin/tailscale'
dmutate cache 'RUN go mod download' 'RUN true'

((st_fail)) && fail=1
((fail)) || echo "ok tailscale-image"
exit "$fail"
