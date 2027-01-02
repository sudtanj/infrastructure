#!/usr/bin/bash
# The PacketStream image folder and the size gate of its smoke test (specs/024-opi-packetstream, step P1; ACs 002
# to 006). Text and function checks only: no docker. The resolve and fetch cases need openssl and jq and live in
# docker-images/packetstream/test.sh; smoke.sh inspects and runs the built image in the image workflow.
#
# INTERFACE the engineer must provide in docker-images/packetstream/smoke.sh
#   - sourcing it defines size_ok and max_compressed and does nothing else (guard with
#     [[ ${BASH_SOURCE[0]} == "$0" ]]); source returns 0.
#   - size_ok BYTES LIMIT: exit 0 when BYTES <= LIMIT, non-zero otherwise, also when BYTES is not a number.
#   - max_compressed: the compressed gate, at most 25000000, lowered to the measured size plus 5%.
# Run: bash tests/packetstream-image.sh
set -uo pipefail
cd "${0%/*}/.." || exit 1

dir=docker-images/packetstream
fail=0
bad() { # AC what
	echo "FAIL 024-$1: $2"
	fail=1
}

for f in Dockerfile upstream.sh fetch.sh test.sh catalog-key platforms max-unpacked smoke.sh README.md; do
	[[ -f $dir/$f ]] || bad AC-003 "$dir/$f does not exist"
done
((fail)) && exit 1

read_file() { IFS= read -r -d '' REPLY <"$1"; }

# the key PacketStream signed with at gate G1 (plan.md, "G1 results")
read_file "$dir/catalog-key"
[[ $REPLY == $'gy3pvP6GBwjjNtNenItbki+cqhHnafN7cyzGAioOOu4=\n' ]] || bad AC-001 "catalog-key is not the one line G1 verified"
read_file "$dir/platforms"
[[ $REPLY == $'linux/arm64\n' ]] || bad AC-003 "platforms must be linux/arm64"
read_file "$dir/max-unpacked"
[[ $REPLY =~ ^[1-9][0-9]{0,8}$'\n'$ ]] && ((${REPLY%$'\n'} <= 25000000)) || bad AC-005 "max-unpacked must be a number up to 25000000"

read_file .gitignore
ignored=$'\n'$REPLY
for f in versions.env tags client-amd64 client-arm64; do
	[[ $ignored == *$'\n'"$dir/$f"$'\n'* ]] || bad AC-003 ".gitignore lacks $dir/$f"
	[[ ! -e $dir/$f ]] || bad AC-003 "$dir/$f is committed or left over"
done

# --- no bootstrap or installer (AC-002), no committed hash -----------------------------------------------------
for f in "$dir/Dockerfile" "$dir/upstream.sh" "$dir/fetch.sh" "$dir/smoke.sh" .github/workflows/docker-images.yml; do
	text=$(<"$f")
	for w in linux-v1/bootstrap linux-v1/installers install.sh psbootstrap psclient:latest; do
		[[ $text != *"$w"* ]] || bad AC-002 "$f names $w"
	done
done
for f in "$dir/Dockerfile" "$dir/upstream.sh" "$dir/fetch.sh" "$dir/smoke.sh"; do
	[[ $(<"$f") =~ [0-9a-f]{64} ]] && bad AC-003 "$f holds a committed hash; versions are resolved at build time"
done

# --- the Dockerfile ------------------------------------------------------------------------------------------
declare -a lines=()
cur=""
while IFS= read -r l || [[ -n $l ]]; do
	[[ $l =~ ^[[:space:]]*# ]] && continue
	if [[ $l == *'\' ]]; then
		cur+="${l%\\} "
		continue
	fi
	cur+=$l
	[[ -z ${cur//[[:space:]]/} ]] || lines+=("$cur")
	cur=""
done <"$dir/Dockerfile"
has() { # AC regex what: some instruction matches
	local l
	for l in "${lines[@]}"; do [[ $l =~ $2 ]] && return 0; done
	bad "$1" "Dockerfile: $3"
}
has AC-003 '^ARG[[:space:]]+STATIC_SHA256[[:space:]]*$' "ARG STATIC_SHA256 without a default"
has AC-004 '^FROM[[:space:]]+gcr\.io/distroless/static-debian13:nonroot@sha256:\$\{STATIC_SHA256\}[[:space:]]*$' "distroless static nonroot by digest"
has AC-003 '^ARG[[:space:]]+TARGETARCH[[:space:]]*$' "ARG TARGETARCH"
has AC-003 '^COPY[[:space:]]+--chmod=0555[[:space:]]+client-\$\{TARGETARCH\}[[:space:]]+/usr/local/bin/psclient[[:space:]]*$' "COPY of the client, mode 0555"
for e in PS_IS_DOCKER=true HOME=/var/lib/packetstream GOMEMLIMIT=64MiB; do
	has AC-004 "^ENV[[:space:]](.*[[:space:]])?$e([[:space:]]|\$)" "ENV $e"
done
has AC-004 '^USER[[:space:]]+65532:65532[[:space:]]*$' "USER 65532:65532"
has AC-006 '^ENTRYPOINT[[:space:]]+\["/usr/local/bin/psclient"\][[:space:]]*$' 'ENTRYPOINT ["/usr/local/bin/psclient"]'
has AC-003 'org\.opencontainers\.image\.version="?\$\{?PS_VERSION\}?' "the version label"
n_from=0
for l in "${lines[@]}"; do
	[[ $l =~ ^FROM[[:space:]] ]] && ((n_from++))
	[[ $l =~ ^(RUN|CMD|ADD|VOLUME|EXPOSE)[[:space:]] ]] && bad AC-004 "Dockerfile: the build only copies files, found: $l"
done
((n_from == 1)) || bad AC-003 "Dockerfile: one stage, found $n_from"

# --- the smoke test ------------------------------------------------------------------------------------------
smoke=$(<"$dir/smoke.sh")
for w in '--network none' '--read-only' '--cap-drop ALL' 'no-new-privileges' '--memory 128m' '--memory-swap 128m' \
	'/tmp:rw,noexec,nosuid,nodev,size=8m' '/var/lib/packetstream:rw,noexec,nosuid,nodev,size=16m,uid=65532' \
	'docker export' 'docker save' 'gzip' '-arm64' 'PS_IS_DOCKER=true' 'io.github.sudtanj.upstream' 'sha256sum' '/proc/'; do
	[[ $smoke == *"$w"* ]] || bad AC-006 "smoke.sh lacks: $w"
done
[[ $smoke == *'--network host'* || $smoke == *'--privileged'* ]] && bad AC-006 "smoke.sh gives the closed client a network or privileges"

# sourcing an unguarded script would run docker, so the guard is read before it is sourced
if [[ $smoke != *'BASH_SOURCE[0]} == "$0"'* ]]; then
	bad AC-005 "smoke.sh has no source guard, so its size gate cannot be tested"
else
	# shellcheck source=/dev/null
	source "$dir/smoke.sh"
	set +eu
	if ! declare -F size_ok >/dev/null; then
		bad AC-005 "smoke.sh does not define size_ok"
	else
		size_ok 25000000 25000000 || bad AC-005 "25000000 of 25000000 bytes must pass"
		size_ok 25000001 25000000 && bad AC-005 "25000001 of 25000000 bytes must fail"
		size_ok "" 25000000 2>/dev/null && bad AC-005 "an empty size (a failed docker save) must fail"
		size_ok x 25000000 2>/dev/null && bad AC-005 "a size that is no number must fail"
		[[ ${max_compressed-} =~ ^[1-9][0-9]*$ ]] && ((max_compressed <= 25000000)) ||
			bad AC-005 "max_compressed must be set and at most 25000000, got '${max_compressed-}'"
	fi
fi

# finding 5 of the P1 reviews: what the closed client logs must not run as workflow commands. The real main runs
# from a copy beside a fixture versions.env, with docker and every other program a function.
work=tests/fixtures/packetstream/smoke
[[ -d $work ]] || { bad P1-low5 "$work is missing"; exit 1; }
printf '%s\n' "$smoke" >"$work/smoke.sh"
hostile=$'::error::from the client\n::stop-commands::guess\n::guess::\n::add-mask::from the client'

# smoke_run RUNNING: rc and out
smoke_run() {
	out=$(
		# shellcheck source=/dev/null
		source "$work/smoke.sh"
		sum=$(printf '%064d' 1)
		env=() label=""
		while IFS== read -r k v; do label+="${label:+ }$k=$v"; done <"$work/versions.env"
		docker() {
			local f="" a
			case "$1 ${2-}" in
			"image inspect")
				for ((a = 3; a < $#; a++)); do [[ ${!a} != --format ]] || { ((a++)); f=${!a}; }; done
				f=${f//'{{.Config.User}}'/65532:65532}
				f=${f//'{{json .Config.Entrypoint}}'/'["/usr/local/bin/psclient"]'}
				f=${f//'{{json .Config.Cmd}}'/null}
				f=${f//'{{json .Config.Healthcheck}}'/null}
				f=${f//'{{json .Config.Volumes}}'/null}
				f=${f//'{{.Config.WorkingDir}}'/\/home\/nonroot}
				f=${f//'{{index .Config.Labels "org.opencontainers.image.version"}}'/2.5.2}
				f=${f//'{{index .Config.Labels "io.github.sudtanj.upstream"}}'/$label}
				f=${f//'{{range .Config.Env}}{{println .}}{{end}}'/$'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\nSSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt\nPS_IS_DOCKER=true\nHOME=/var/lib/packetstream\nGOMEMLIMIT=64MiB\n'}
				printf '%s\n' "$f"
				;;
			create\ * | run\ *) echo cid-smoke ;;
			logs\ *) printf '%s\n' "$hostile" ;;
			"inspect --format") [[ $3 == *Running* ]] && echo "$running" || echo 123 ;;
			esac
		}
		running=$1
		mktemp() { printf '%s\n' "$PWD/$work"; }
		sha256sum() { printf '%s  -\n' "$sum"; }
		sudo() { printf '%s  x\n' "$sum"; }
		wc() { while IFS= read -r _; do :; done; echo 1000; }
		gzip() { while IFS= read -r _; do :; done; }
		tar() { :; }
		grep() { return 1; }
		timeout() { shift; "$@"; }
		sleep() { :; }
		rm() { :; }
		set -euo pipefail
		main packetstream:smoke 2>&1
	)
	rc=$?
}
# wrapped WHAT: every client line sits between ::stop-commands::T and ::T::; tokens holds each T
wrapped() {
	local l open="" inside=0
	tokens=()
	while IFS= read -r l; do
		if [[ -z $open && $l == ::stop-commands::* && $l != ::stop-commands::guess ]]; then
			open=${l#::stop-commands::}
			tokens+=("$open")
		elif [[ -n $open && $l == "::$open::" ]]; then
			open=""
		elif [[ $l == *"from the client"* || $l == ::guess:: || $l == ::stop-commands::guess ]]; then
			[[ -n $open ]] && ((++inside)) || bad P1-low5 "$1: a client line runs as a workflow command: $l"
		elif [[ $l == smoke:* && -n $open ]]; then
			bad P1-low5 "$1: the failure message is printed while commands are stopped: $l"
		fi
	done <<<"$out"
	[[ -z $open ]] || bad P1-low5 "$1: workflow commands are never resumed"
	((inside > 0)) || bad P1-low5 "$1: the client log is not printed: $out"
	local t
	for t in "${tokens[@]}"; do
		[[ $t =~ ^[A-Za-z0-9_-]{16,}$ ]] || bad P1-low5 "$1: a token that can be guessed: '$t'"
	done
}

smoke_run true
((rc == 0)) || bad P1-low5 "the smoke run with good fakes failed ($rc): $out"
wrapped "a good run"
((${#tokens[@]} == 2)) || bad P1-low5 "both platforms' logs need the wrap, found ${#tokens[@]}"
first=${tokens[0]-}
smoke_run true
wrapped "a second run"
[[ -n $first && ${tokens[0]-} != "$first" ]] || bad P1-low5 "the token is the same in two runs"
smoke_run false
((rc != 0)) || bad P1-low5 "a client that stopped must fail the smoke test"
wrapped "a stopped client"
printf '' >"$work/smoke.sh"

((fail)) || echo "ok packetstream-image"
exit "$fail"
