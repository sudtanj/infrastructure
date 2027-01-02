#!/usr/bin/bash
# Runs the run: blocks of .github/workflows/docker-images.yml (specs/022-opi-tailscale, step S2; ACs 001, 004,
# 007) as GitHub runs them (bash -e, publish stops at a failed step except if: always()), against the real
# docker-images/ folders and the real scripts/ci/image-inputs.sh. docker and git are functions that behave like
# the real programs; detect-images.sh and smoke.sh are answered by the test. The Docker Hub login step is not run.
#
# INTERFACE the engineer must provide in the two jobs
#   - run blocks use bash builtins and docker, git, df, mkdir, rm, wc -c, timeout, sleep (all faked here), and may
#     use jq. Without jq (dilu-runner) the publish rows are skipped if publish calls it, so prefer builtins.
#   - mkdir does nothing here: write into $RUNNER_TEMP or $RUNNER_TEMP/images only.
#   - build: tags <name>:smoke and <name>:smoke-arm64; the arm64 size is "docker create", then
#     "docker export <id> | wc -c"; the artifact holds <name>.tar, <name>.arm64.tar, ids.txt and arm64.txt.
#   - publish: the digest record is a file named in "path:" of the upload step whose artifact is tailscale-digest.
#   023 S1 (ACs 005, 006)
#   - jobs build and build-honeygain run on separate runners. build-honeygain writes under
#     $RUNNER_TEMP/images-honeygain (or images) and uploads it as images-honeygain, with the same file names as build.
#   - publish writes merged lists into $RUNNER_TEMP itself, not into a download folder: with one job skipped its
#     folder does not exist. A step env: may read needs.<job>.outputs.passed; if: may read that, steps.<id>.outputs,
#     github.ref, !cancelled() and always().
#   - publish: the Honeygain record is $RUNNER_TEMP/honeygain-digest, "<version> sha256:<manifest> <commit sha>".
#   023 S2a (ACs 005, 033; plan "Updates and the newest image", and the deferred S1 review findings)
#   - a step of job build before the loop runs "bash docker-images/<name>/upstream.sh" for each selected image that
#     has one, with GH_TOKEN: ${{ github.token }} on that step only; a failure counts the image in failed and nothing
#     of it is built. It may hand results to the loop through $RUNNER_TEMP, GITHUB_OUTPUT or GITHUB_ENV.
#   - both tailscale builds take --label io.github.sudtanj.upstream=<versions.env lines joined by one space>.
#   - publish creates the manifest with --annotation index:org.opencontainers.image.version=<x.y.z>; current is an
#     extra tag (from tags.txt) and goes the way the version tag goes.
#   - image-inputs.sh and upstream.sh read ${IMAGES_DIR:-docker-images}; the test points IMAGES_DIR at a copy.
#   - jobs build and build-honeygain expose "failed"; each maps one output to steps.<upload step id>.outputs.artifact-id
#     and publish downloads with artifact-ids: ${{ needs.<job>.outputs.<that> }}.
#   023 S2b (ACs 005, 033; security L2 of S2a)
#   - job build-honeygain runs "bash docker-images/honeygain/upstream.sh" before its first build, only when
#     honeygain is selected. A failure (exit 1 or 3) leaves passed=0 failed=1 and nothing is built. GH_TOKEN, if
#     given at all, stays on that step.
#   - the resolved version reaches publish through a job output of build-honeygain (any name, one line, read by
#     publish as ${{ needs.build-honeygain.outputs.<name> }} in an env:). The checkout holds no honeygain tags file
#     and the artifact is not trusted: publish tags x.y.z and current only for a value of that shape, and with any
#     other value moves neither and ends red.
#   - before it moves <name>:current, publish reads it with "docker buildx imagetools inspect --raw" (or
#     --format "{{json .Manifest}}", or "skopeo inspect --raw") and keeps it when its
#     org.opencontainers.image.version annotation is numerically newer. "not found" or no annotation: move it. Any
#     other read error: do not move it, end red. Builtins only, no jq, compared inline: tests/repo.sh
#     (image-publish-code) lets publish run no repository script besides the login and image-inputs.sh.
# Run: bash tests/image-workflow.sh
set -uo pipefail
shopt -s nullglob
cd "${0%/*}/.." || exit 1
unset GH_TOKEN # only a step env: may give it to a step

wf=.github/workflows/docker-images.yml
W=$PWD/tests/fixtures/image-workflow/work
fail=0
case_name=""
bad() {
	echo "FAIL $case_name: $*"
	fail=1
}

sha=$(printf '1%.0s' {1..40})
short=${sha::12}
hex() { local i s=""; for ((i = 0; i < 64; i++)); do s+=$1; done; REPLY=sha256:$s; }
hex a; id_amd=$REPLY
hex b; id_arm=$REPLY
hex c; id_other=$REPLY
hex 1; d_amd=$REPLY
hex 2; d_arm=$REPLY
hex 3; d_one=$REPLY
hex 4; d_list=$REPLY
hex d; id_hg_amd=$REPLY
hex e; id_hg_arm=$REPLY
hex 5; d_hg=$REPLY
hg=docker.io/sudtanj/honeygain
repo=docker.io/sudtanj/tailscale
# what the fake upstream.sh of tailscale resolves
ver=1.108.3
up_env=(TAILSCALE_VERSION=$ver GO_VERSION=1.27.9)
hex f; up_env+=(GOLANG_SHA256=${REPLY#sha256:})
hex 9; up_env+=(DISTROLESS_SHA256=${REPLY#sha256:})
up_label="${up_env[*]}"
hgver=1.2.3
hg_env=(HONEYGAIN_VERSION=$hgver)
hex 7; hg_env+=(HONEYGAIN_SHA256=${REPLY#sha256:})
hex 8; hg_env+=(CC_SHA256=${REPLY#sha256:})
hex 0; hg_env+=(STATIC_SHA256=${REPLY#sha256:})

# the images folders as the jobs read them, without the files the resolver writes; an emptied file parses as absent
images_dir=$W/src
copy_images() {
	local n f l
	for n in tailscale honeygain gh-runner feiyi; do
		for f in versions.env tags platforms max-unpacked; do
			[[ ! -f $images_dir/$n/$f ]] || : >"$images_dir/$n/$f"
			[[ ($n != tailscale && $n != honeygain) || ($f != versions.env && $f != tags) ]] || continue
			[[ -f docker-images/$n/$f ]] || continue
			while IFS= read -r l || [[ -n $l ]]; do printf '%s\n' "$l"; done <"docker-images/$n/$f" >"$images_dir/$n/$f"
		done
	done
}
fake_upstream() { # name
	log "upstream $1"
	[[ $1 != tailscale || ${GH_TOKEN-} == tok-sim ]] || log "upstream-without-token $1"
	[[ $SIM_UPSTREAM_FAIL != "$1" ]] || { echo "upstream: cannot resolve" >&2; return "$SIM_UPSTREAM_RC"; }
	if [[ $1 == honeygain ]]; then
		printf '%s\n' "${hg_env[@]}" >"${IMAGES_DIR:-docker-images}/honeygain/versions.env"
		printf '%s\ncurrent\n' "$hgver" >"${IMAGES_DIR:-docker-images}/honeygain/tags"
		return 0
	fi
	[[ $1 == tailscale ]] || return 0
	printf '%s\n' "${up_env[@]}" >"${IMAGES_DIR:-docker-images}/tailscale/versions.env"
	printf '%s\ncurrent\n' "$ver" >"${IMAGES_DIR:-docker-images}/tailscale/tags"
}

# --- the fakes -----------------------------------------------------------------------------------------------
log() { printf '%s\n' "$*" >>"$W/calls"; }
digest_of() { # ref: REPLY is the digest the fake registry holds, or fails
	local r d
	[[ $1 == *@sha256:* ]] && { REPLY=${1##*@}; return 0; }
	REPLY=""
	while read -r r d; do [[ $r == "$1" ]] && REPLY=$d; done <"$W/registry"
	[[ -n $REPLY ]]
}
raw_manifest() {
	if [[ $SIM_RAW == variant ]]; then
		printf '{"manifests":[{"digest":"%s","platform":{"architecture":"amd64","os":"linux"}},{"digest":"%s","platform":{"architecture":"arm64","os":"linux","variant":"v8"}}]}\n' "$d_amd" "$d_arm"
		return
	fi
	local -a archs=(amd64 arm64)
	local a d sep=""
	case $SIM_RAW in
	three) archs=(amd64 arm64 arm) ;;
	one) archs=(amd64) ;;
	twice) archs=(amd64 amd64) ;;
	foreign) archs=(amd64 riscv64) ;;
	esac
	printf '{\n  "schemaVersion": 2,\n  "mediaType": "application/vnd.oci.image.index.v1+json",\n  "manifests": ['
	for a in "${archs[@]}"; do
		d=$d_amd
		[[ $a == amd64 ]] || d=$d_arm
		printf '%s\n    {\n      "mediaType": "application/vnd.oci.image.manifest.v1+json",\n      "digest": "%s",\n      "size": 1234,\n      "platform": {\n        "architecture": "%s",\n        "os": "linux"\n      }\n    }' "$sep" "$d" "$a"
		sep=,
	done
	printf '\n  ]\n}\n'
}
# current_raw REF: the index of the current tag as the registry holds it
current_raw() {
	local name=${1%:current}
	name=${name##*/}
	[[ $SIM_CUR_FAIL != "$name" ]] || { echo "ERROR: $1: unexpected status 500 Internal Server Error" >&2; return 1; }
	case $name:$SIM_CUR_TS:$SIM_CUR_HG in
	tailscale::*) echo "ERROR: $1: not found" >&2; return 1 ;;
	honeygain:*:) echo "ERROR: $1: not found" >&2; return 1 ;;
	esac
	local v=$SIM_CUR_TS
	[[ $name != honeygain ]] || v=$SIM_CUR_HG
	local ann=$',\n  "annotations": {\n    "org.opencontainers.image.version": "'$v$'"\n  }'
	[[ $v != none ]] || ann=""
	printf '{\n  "schemaVersion": 2,\n  "mediaType": "application/vnd.oci.image.index.v1+json",\n  "manifests": []%s\n}\n' "$ann"
}
is_current_ref() { [[ $1 == *sudtanj/tailscale:current || $1 == *sudtanj/honeygain:current ]]; }
docker() {
	log "docker $*"
	[[ -z ${GH_TOKEN-} ]] || log "token-visible docker $1"
	if [[ $1 == tag && -n $SIM_TAG_FAIL && ${!#} == $SIM_TAG_FAIL ]]; then return 1; fi
	local a t="" platform="" ref="" raw=0 format="" file="" d out
	local -a tags=() srcs=()
	case "$1 ${2-}" in
	"buildx build")
		shift 2
		while (($#)); do
			case $1 in
			-t | --tag) t=$2; shift ;;
			esac
			shift
		done
		[[ $t != "$SIM_BUILD_FAIL" ]] || return 1
		;;
	"buildx imagetools")
		local verb=$3
		shift 3
		while (($#)); do
			case $1 in
			--raw) raw=1 ;;
			--format) format=$2; shift ;;
			-t | --tag) tags+=("$2"); shift ;;
			--annotation) shift ;;
			-*) ;;
			*) srcs+=("$1") ;;
			esac
			shift
		done
		if [[ $verb == create ]]; then
			d=$d_list
			[[ ${tags[0]-} != "$hg":* ]] || d=$d_hg
			# one source that is already a manifest is a retag, and keeps its digest
			((${#srcs[@]} == 1)) && { digest_of "${srcs[0]}" || return 1; d=$REPLY; }
			for a in "${srcs[@]}"; do digest_of "$a" || return 1; done
			for a in "${tags[@]}"; do [[ $a != "$SIM_CREATE_FAIL" ]] || return 1; done
			for a in "${tags[@]}"; do printf '%s %s\n' "$a" "$d" >>"$W/registry"; done
			return 0
		fi
		ref=${srcs[0]-}
		if is_current_ref "$ref" && { ((raw)) || [[ $format == *json* ]]; }; then
			log "read-current $ref"
			current_raw "$ref"
			return
		fi
		# a private repository: nothing can be read once logged out
		calls '^docker logout '  # not count: the workflow has its own function of that name
		((SIM_PRIVATE && ${#CALLS[@]})) && { echo "ERROR: $ref: unauthorized" >&2; return 1; }
		digest_of "$ref" || { echo "ERROR: $ref: not found" >&2; return 1; }
		if ((raw)); then raw_manifest; elif [[ -n $format ]]; then printf '%s\n' "$REPLY"; else echo "Name: $ref"; fi
		;;
	"image inspect")
		shift 2
		while (($#)); do
			case $1 in
			--format | -f) format=$2; shift ;;
			*) ref=$1 ;;
			esac
			shift
		done
		local id=$id_other arch=amd64
		case $ref in
		honeygain:smoke-arm64 | "$id_hg_arm") id=$id_hg_arm arch=arm64 ;;
		honeygain:smoke | "$id_hg_amd") id=$id_hg_amd ;;
		tailscale:smoke-arm64 | "$id_arm") id=$id_arm arch=arm64 ;;
		tailscale:smoke | "$id_amd") id=$id_amd ;;
		esac
		# a loaded tar decides what its tag points at, as docker load does
		if [[ $SIM_PHASE == publish ]]; then
			local lref lid
			while read -r lref lid; do [[ $lref != "$ref" || $lid == - ]] || id=$lid; done <"$W/loaded"
		fi
		[[ $SIM_PHASE == publish && $ref == "$SIM_WRONG_ID" ]] && id=$id_other
		out=${format:-ok}
		out=${out//'{{.Id}}'/$id}
		out=${out//'{{.Size}}'/1000}
		out=${out//'{{.Architecture}}'/$arch}
		out=${out//'{{.Os}}'/linux}
		printf '%s\n' "$out"
		;;
	save\ *)
		shift
		while (($#)); do
			case $1 in
			-o) file=$2; shift ;;
			*) ref=$1 ;;
			esac
			shift
		done
		printf '%s\n' "$ref" >"$file"
		;;
	load\ *)
		[[ $2 == -i && -s ${3-} ]] || return 1
		local lref="" lid=""
		read -r lref lid <"$3"
		echo "$lref ${lid:--}" >>"$W/loaded"
		;;
	create\ *)
		for a in "$@"; do [[ $a == *:smoke* ]] && ref=$a; done
		[[ -n $ref ]] || return 1
		echo "cid-$ref"
		;;
	export\ *)
		case ${!#} in
		*honeygain*-arm64) echo "$SIM_HG_BYTES" ;;
		*-arm64) echo "$SIM_ARM_BYTES" ;;
		*) echo 1000 ;;
		esac
		;;
	tag\ * | rm\ * | logout\ * | login\ *) ;;
	push\ *)
		ref=${!#}
		# shellcheck disable=SC2053
		[[ -z $SIM_PUSH_FAIL || $ref != $SIM_PUSH_FAIL ]] || { echo "denied"; return 1; }
		case $ref in
		*-amd64) d=$d_amd ;;
		*-arm64) d=$d_arm ;;
		*) d=$d_one ;;
		esac
		printf '%s %s\n' "$ref" "$d" >>"$W/registry"
		printf '%s: digest: %s size: 1234\n' "${ref##*:}" "$d"
		;;
	*)
		echo "sim: docker $* is not faked" >&2
		return 99
		;;
	esac
}
# the manifest rewrite leaves the fake registry's digests alone: --digestfile gets the digest of the source
skopeo() {
	log "skopeo $*"
	if [[ $1 == inspect ]]; then
		local r=${!#}
		is_current_ref "${r#docker://}" || return 1
		log "read-current ${r#docker://}"
		current_raw "${r#docker://}"
		return
	fi
	[[ -z $SIM_OCI_FAIL || ${!#} != $SIM_OCI_FAIL ]] || return 1
	local src=${@: -2:1} file=""
	while (($#)); do
		[[ $1 != --digestfile ]] || file=$2
		shift
	done
	printf '%s' "${SIM_OCI_DIGEST:-${src##*@}}" >"$file"
}
git() {
	log "git $*"
	[[ $1 == ls-remote ]] || return 99
	local head=${SIM_HEAD:-$GITHUB_SHA}
	calls '^git ls-remote '
	((${#CALLS[@]} < 2)) || head=${SIM_HEAD_LATER:-$head}
	printf '%s\trefs/heads/main\n' "$head"
}
bash() {
	case $1 in
	scripts/ci/detect-images.sh)
		((!SIM_DETECT_FAIL)) || return 1
		for a in $SIM_IMAGES; do echo "$a"; done
		;;
	docker-images/*/smoke.sh)
		log "smoke $*"
		[[ -z ${GH_TOKEN-} ]] || log "token-visible smoke"
		[[ $2 != "$SIM_SMOKE_FAIL" ]]
		;;
	docker-images/*/upstream.sh | */src/*/upstream.sh)
		a=${1%/upstream.sh}
		fake_upstream "${a##*/}"
		;;
	*) command "$BASH" "$@" ;;
	esac
}
timeout() {
	while [[ ${1-} == -* || ${1-} == [0-9]* ]]; do shift; done
	"$@"
}
wc() {
	local first="" l
	IFS= read -r first
	while IFS= read -r l; do :; done
	printf '%s\n' "$first"
}
df() { :; }
mkdir() { :; }
rm() { :; }
sleep() { :; }

# --- reading the workflow ------------------------------------------------------------------------------------
# steps_of JOB: S_RUN, S_IF and S_ENV hold one entry per step of the job that has a run:; JOB_ENV its env.
declare -a S_RUN=() S_IF=() S_ENV=() S_ID=()
JOB_ENV=""
record_path=""
steps_of() {
	local job=$1 line in_job=0 in_run=0 run="" cond="" env="" sid="" env_ind=0 ind t want_record=0
	S_RUN=() S_IF=() S_ENV=() S_ID=() JOB_ENV=""
	flush() {
		[[ -n $run ]] && { S_RUN+=("$run"); S_IF+=("$cond"); S_ENV+=("$env"); S_ID+=("$sid"); }
		run="" cond="" env="" sid="" in_run=0 env_ind=0 want_record=0
	}
	while IFS= read -r line || [[ -n $line ]]; do
		line=${line%$'\r'}
		if [[ $line =~ ^\ \ ([A-Za-z0-9_-]+):[[:space:]]*$ ]]; then
			flush
			in_job=0
			[[ ${BASH_REMATCH[1]} == "$job" ]] && in_job=1
			continue
		fi
		((in_job)) || continue
		t=${line#"${line%%[! ]*}"}
		ind=$((${#line} - ${#t}))
		if ((in_run)); then
			if [[ -z $t ]] || ((ind >= 10)); then
				run+=${line:10}$'\n'
				continue
			fi
			in_run=0
		fi
		if ((ind == 6)) && [[ $t == '- '* ]]; then
			flush
			t=${t#- }
		fi
		if ((env_ind)); then
			if ((ind > env_ind)) && [[ $t =~ ^([A-Z_][A-Z0-9_]*):[[:space:]]+(.*)$ ]]; then
				local k=${BASH_REMATCH[1]} v=${BASH_REMATCH[2]}
				v=${v//'${{ needs.build.outputs.passed }}'/$NP_BUILD}
				v=${v//'${{ needs.build-honeygain.outputs.passed }}'/$NP_HG}
				v=${v//'${{ github.token }}'/tok-sim}
				while [[ $v =~ \$\{\{\ needs\.build-honeygain\.outputs\.([A-Za-z0-9_-]+)\ \}\} ]]; do
					local m=${BASH_REMATCH[0]} k2=${BASH_REMATCH[1]}
					v=${v//"$m"/${HG_OUT[$k2]-}}
				done
				while [[ $v =~ \$\{\{\ steps\.[A-Za-z0-9_-]+\.outputs\.([A-Za-z0-9_-]+)\ \}\} ]]; do
					local m=${BASH_REMATCH[0]}
					out_value "${BASH_REMATCH[1]}"
					v=${v//"$m"/$REPLY}
				done
				v=${v#\"}
				v=${v%\"}
				if [[ $v != *'${{'* ]]; then
					if ((env_ind == 4)); then JOB_ENV+="$k=$v"$'\n'; else env+="$k=$v"$'\n'; fi
				fi
				continue
			fi
			env_ind=0
		fi
		case $t in
		env:) env_ind=$ind ;;
		'if: '*) cond=${t#if: } ;;
		'id: '*) ((ind != 8)) || sid=${t#id: } ;;
		'- id: '*) sid=${t#- id: } ;;
		'run: |'*) in_run=1 ;;
		'run: '*) run=${t#run: } ;;
		'name: tailscale-digest') want_record=1 ;;
		'path: '*)
			((want_record)) && record_path=${t#*'runner.temp }}/'}
			;;
		esac
	done <"$wf"
	flush
}

run_block() { # code env
	(
		while IFS= read -r kv; do [[ -n $kv ]] && export "$kv"; done <<<"$JOB_ENV"$'\n'"$2"
		while IFS= read -r kv; do [[ $kv != *=* ]] || export "$kv"; done <"$W/docker-env"
		set -e
		set +u
		eval "$1"
	) </dev/null >>"$W/log" 2>&1
}

out_value() { # key: REPLY is the last value written to GITHUB_OUTPUT
	local k v
	REPLY=""
	while IFS== read -r k v; do [[ $k == "$1" ]] && REPLY=$v; done <"$W/output"
}

reset() {
	local f
	for f in "$W"/* "$W"/images/*; do [[ -f $f ]] && : >"$f"; done
	: >"$W/calls"
	: >"$W/log"
	: >"$W/output"
	: >"$W/summary"
	: >"$W/registry"
	: >"$W/docker-env"
	for f in "$W"/*/* "$W"/*/*/*; do [[ ! -f $f ]] || : >"$f"; done
	: >"$W/loaded"
	copy_images
	SIM_UPSTREAM_FAIL="" SIM_UPSTREAM_RC=1 SIM_OCI_FAIL="" SIM_OCI_DIGEST="" SIM_HEAD_LATER="" SIM_TAG_FAIL="" SIM_DOWNLOAD_FAIL=""
	SIM_HG_BYTES=1000000 SIM_DETECT_FAIL=0 NP_BUILD="" NP_HG="" UPLOADED=" " RUNNER_TEMP=$W
	SIM_IMAGES=tailscale SIM_ARM_BYTES=20000000 SIM_BUILD_FAIL="" SIM_SMOKE_FAIL="" SIM_WRONG_ID="" SIM_PUSH_FAIL=""
	SIM_RAW=two SIM_HEAD="" SIM_PHASE=build SIM_CREATE_FAIL="" SIM_PRIVATE=0
	SIM_CUR_TS="" SIM_CUR_HG="" SIM_CUR_FAIL=""
	HG_OUT=()
}
NP_BUILD="" NP_HG=""
# HG_OUT: the outputs job build-honeygain handed to publish; HG_MAP: output name -> the step output it copies
declare -A HG_OUT=() HG_MAP=()
export RUNNER_TEMP=$W GITHUB_SHA=$sha GITHUB_REPOSITORY=sudtanj/infrastructure GITHUB_OUTPUT=$W/output \
	GITHUB_STEP_SUMMARY=$W/summary GITHUB_ENV=$W/docker-env DOCKER_CONFIG=$W/docker-cfg EVENT=push BASE="" INPUT_IMAGE="" IMAGES_DIR=$images_dir

build() {
	local i
	SIM_PHASE=build
	steps_of build
	for i in "${!S_RUN[@]}"; do
		case ${S_IF[i]} in
		*outputs.failed*) continue ;;
		*outputs.passed*) out_value passed; [[ $REPLY != 0 ]] || continue ;;
		esac
		run_block "${S_RUN[i]}" "${S_ENV[i]}" || bad "a build step failed: $(<"$W/log")"
	done
}
pub_rc=0
publish() {
	local i
	SIM_PHASE=publish
	pub_rc=0
	out_value passed
	NP_BUILD=$REPLY NP_HG=""
	steps_of publish
	for i in "${!S_RUN[@]}"; do
		[[ ${S_RUN[i]} != *dockerhub-login.sh* ]] || continue
		((pub_rc == 0)) || [[ ${S_IF[i]} == *'always()'* || ${S_IF[i]} == *'!cancelled()'* ]] || continue
		run_block "${S_RUN[i]}" "${S_ENV[i]}" || pub_rc=1
	done
}

# --- what was called -----------------------------------------------------------------------------------------
calls() { # regex: CALLS holds the logged lines that match
	local l
	CALLS=()
	while IFS= read -r l; do [[ $l =~ $1 ]] && CALLS+=("$l"); done <"$W/calls"
}
count() { calls "$1"; REPLY=${#CALLS[@]}; }
want_count() { # n regex what
	count "$2"
	((REPLY == $1)) || bad "$3: expected $1 call(s), got $REPLY: ${CALLS[*]-}"
}
record() {
	REPLY=""
	[[ -n $record_path && -f $W/$record_path ]] && REPLY=$(<"$W/$record_path")
}
built() { # failed passed
	out_value failed
	[[ $REPLY == "$1" ]] || bad "failed=$REPLY, want $1: $(<"$W/log")"
	out_value passed
	[[ $REPLY == "$2" ]] || bad "passed=$REPLY, want $2: $(<"$W/log")"
}
nothing_published() { # why
	want_count 0 "imagetools create .*$repo:current " "$1: the current tag"
	want_count 0 "imagetools create .*$repo:$ver " "$1: the version tag"
	want_count 0 "^docker push .*$repo:$ver\$" "$1: a pushed version tag"
	record
	[[ -z $REPLY ]] || bad "$1: a digest record was written: $REPLY"
	((pub_rc != 0)) || bad "$1: publish must end red"
}

# --- build ---------------------------------------------------------------------------------------------------
reset
case_name="022-AC-004 both platforms built, only amd64 smoke tested"
build
built 0 1
want_count 2 '^docker buildx build ' "builds"
want_count 1 '^docker buildx build .*-t tailscale:smoke ' "the amd64 build"
[[ ${CALLS[0]-} != *arm64* ]] || bad "the amd64 build names arm64: ${CALLS[0]}"
want_count 1 '^docker buildx build .*-t tailscale:smoke-arm64 ' "the arm64 build"
[[ ${CALLS[0]-} =~ --platform[\ =]linux/arm64 ]] || bad "the arm64 build needs --platform linux/arm64: ${CALLS[0]-}"
for a in --load --provenance=false "--build-arg TAILSCALE_VERSION=$ver" "--build-arg GIT_REVISION=$sha" \
	'--build-arg GO_VERSION=' '--build-arg GOLANG_SHA256=' '--build-arg DISTROLESS_SHA256='; do
	calls '^docker buildx build '
	for l in "${CALLS[@]}"; do [[ $l == *"$a"* ]] || bad "a build lacks $a: $l"; done
done
want_count 0 '^docker buildx build .*--push' "a build that pushes"
count "^docker buildx build .*--label io\.github\.sudtanj\.upstream=$up_label "
((REPLY == 2)) || bad "023-AC-033: both builds need the label io.github.sudtanj.upstream=$up_label"
want_count 1 '^upstream tailscale$' "023-AC-005: one resolve before the builds"
want_count 0 '^upstream-without-token' "the resolver runs without GH_TOKEN"
want_count 0 '^token-visible' "GH_TOKEN reaches a build or smoke step"
first=""
while IFS= read -r l; do
	[[ $l != "upstream tailscale" && $l != "docker buildx build "* ]] || { first=$l; break; }
done <"$W/calls"
[[ $first == "upstream tailscale" ]] || bad "the resolver must run before the first build, first was: $first"
want_count 1 '^smoke ' "smoke runs"
[[ ${CALLS[0]-} == 'smoke docker-images/tailscale/smoke.sh tailscale:smoke' ]] || bad "smoke.sh runs on the amd64 tag: ${CALLS[0]-}"
for f in ids.txt:tailscale=$id_amd arm64.txt:tailscale=$id_arm tailscale.tar:tailscale:smoke tailscale.arm64.tar:tailscale:smoke-arm64; do
	got=""
	[[ -f $W/images/${f%%:*} ]] && got=$(<"$W/images/${f%%:*}")
	[[ $got == "${f#*:}" ]] || bad "artifact ${f%%:*} holds '$got', want '${f#*:}'"
done

case_name="022-AC-001 arm64 image of exactly 22,000,000 bytes passes"
reset
SIM_ARM_BYTES=22000000
build
built 0 1
case_name="022-AC-001 arm64 image one byte over fails"
reset
SIM_ARM_BYTES=22000001
build
built 1 0
case_name="022-AC-007 arm64 build fails"
reset
SIM_BUILD_FAIL=tailscale:smoke-arm64
build
built 1 0
case_name="022-AC-007 amd64 build fails: the next image is still built"
reset
SIM_IMAGES="tailscale gh-runner" SIM_BUILD_FAIL=tailscale:smoke
build
built 1 1
want_count 1 '^docker buildx build .*-t gh-runner:smoke ' "gh-runner build"
case_name="022-AC-020 smoke fails: nothing passes"
reset
SIM_SMOKE_FAIL=tailscale:smoke
build
built 1 0

# --- publish -------------------------------------------------------------------------------------------------
pub_text=""
steps_of publish
for s in "${S_RUN[@]}"; do pub_text+=$s; done
if [[ $pub_text == *jq* ]] && ! command -v jq >/dev/null; then
	echo "skip image-workflow publish rows: publish calls jq and there is none here"
else
	reset
	case_name="022-AC-007 publish joins two platforms under the manifest tags"
	build
	publish
	((pub_rc == 0)) || bad "publish failed: $(<"$W/log")"
	want_count 2 '^docker push ' "pushes"
	want_count 1 "^docker push .*$repo:sha-$short-amd64\$" "the amd64 push"
	want_count 1 "^docker push .*$repo:sha-$short-arm64\$" "the arm64 push"
	want_count 1 "^docker tag $id_arm $repo:sha-$short-arm64\$" "the arm64 image is pushed by the verified ID"
	want_count 1 "imagetools create .*-t $repo:sha-$short " "the sha manifest"
	l=${CALLS[0]-}
	[[ $l == *"$repo@$d_amd"* && $l == *"$repo@$d_arm"* ]] || bad "the manifest must be joined from both digests: $l"
	want_count 1 "imagetools create .*-t $repo:$ver " "the version tag"
	[[ ${CALLS[0]-} == *"$repo@$d_list"* ]] || bad "the version tag must be created from the manifest digest: ${CALLS[0]-}"
	want_count 1 "imagetools create .*-t $repo:current " "023-AC-005: the current tag"
	[[ ${CALLS[0]-} == *"$repo@$d_list"* ]] || bad "current must be created from the manifest digest: ${CALLS[0]-}"
	count "imagetools create .*-t $repo:sha-$short "
	[[ " ${CALLS[0]-} " == *" --annotation index:org.opencontainers.image.version=$ver "* ]] ||
		bad "023-AC-005: the manifest lacks the version annotation: ${CALLS[0]-}"
	n=0 raw_at=0 cur_at=0
	while IFS= read -r l; do
		((++n))
		[[ $l != *"imagetools inspect"*--raw* ]] || raw_at=$n
		[[ $l != *"imagetools create"*"-t $repo:current "* ]] || cur_at=$n
	done <"$W/calls"
	((raw_at > 0 && cur_at > raw_at)) || bad "023-AC-005: current must go out only after both platforms were verified"
	for a in amd64:$d_amd arm64:$d_arm; do
		want_count 1 "^skopeo copy .*--format oci --digestfile .* docker://$repo@${a#*:} docker://$repo:sha-$short-${a%%:*}\$" \
			"023-AC-005: the ${a%%:*} manifest rewritten as OCI from the pushed digest"
	done
	count 'imagetools inspect .*--raw'
	((REPLY >= 1)) || bad "the manifest children were not read with --raw"
	record
	[[ $REPLY == "$ver $d_list $sha" ]] || bad "record is '$REPLY', want '$ver $d_list $sha' (path: ${record_path:-none})"
	[[ $(<"$W/summary") == *"$d_list"* ]] || bad "the step summary lacks the manifest digest"

	for row in "arm64 image ID differs:tailscale:smoke-arm64" "amd64 image ID differs:tailscale:smoke"; do
		reset
		case_name="022-AC-007 ${row%%:*}: nothing is pushed"
		build
		SIM_WRONG_ID=${row#*:}
		publish
		nothing_published "${row%%:*}"
		want_count 0 "^docker push .*$repo" "pushes of the rejected image"
	done

	for row in "amd64 push fails:*:sha-*-amd64" "arm64 push fails:*:sha-*-arm64"; do
		reset
		case_name="022-AC-007 ${row%%:*}: no manifest"
		build
		SIM_PUSH_FAIL=${row#*:}
		publish
		want_count 0 'imagetools create ' "manifests"
		nothing_published "${row%%:*}"
	done

	for row in three one twice foreign; do
		reset
		case_name="022-AC-007 manifest with wrong children ($row)"
		build
		SIM_RAW=$row
		publish
		nothing_published "$row"
	done

	# the registry itself fails: publish ends red and nothing claims more than was pushed
	reset
	case_name="022-AC-007 the sha manifest cannot be created: no version tag"
	build
	SIM_CREATE_FAIL="$repo:sha-$short"
	publish
	nothing_published "create failed"

	reset
	case_name="023-AC-005 current cannot be created: publish ends red, the record still holds x.y.z"
	build
	SIM_CREATE_FAIL="$repo:current"
	publish
	((pub_rc != 0)) || bad "publish must end red"
	[[ $(<"$W/summary") != *"$repo:current@"* ]] || bad "the summary lists a current tag that was not created"
	record
	[[ $REPLY == "$ver $d_list $sha" ]] || bad "record is '$REPLY'"

	reset
	case_name="023-AC-005 main moves after the version tag: current stays"
	build
	SIM_HEAD_LATER=$(printf '9%.0s' {1..40})
	publish
	((pub_rc == 0)) || bad "publish failed: $(<"$W/log")"
	want_count 1 "imagetools create .*-t $repo:$ver " "the version tag"
	want_count 0 "imagetools create .*-t $repo:current " "current after main moved"

	reset
	case_name="022-AC-007 the version tag cannot be created: publish ends red"
	build
	SIM_CREATE_FAIL="$repo:$ver"
	publish
	((pub_rc != 0)) || bad "publish must end red"
	[[ $(<"$W/summary") != *"$repo:$ver@"* ]] || bad "the summary lists a version tag that was not created"

	reset
	case_name="022-AC-007 not readable without login: red, no digest record"
	build
	SIM_PRIVATE=1
	publish
	((pub_rc != 0)) || bad "publish must end red"
	record
	[[ -z $REPLY ]] || bad "a digest record was written for an unreadable image: $REPLY"
	want_count 1 '^docker logout ' "logout before the anonymous read"

	reset
	case_name="022-AC-007 buildx JSON on one line with an arm64 variant is accepted"
	build
	SIM_RAW=variant
	publish
	((pub_rc == 0)) || bad "publish failed: $(<"$W/log")"
	want_count 1 "imagetools create .*-t $repo:$ver " "the version tag"

	reset
	case_name="022-AC-007 not the head of main: no version tag"
	build
	SIM_HEAD=$(printf '9%.0s' {1..40})
	publish
	((pub_rc == 0)) || bad "publish failed: $(<"$W/log")"
	want_count 0 "imagetools create .*-t $repo:$ver " "the version tag"
	want_count 0 "imagetools create .*-t $repo:current " "023-AC-005: current while main has moved"
	want_count 0 "^docker push .*$repo:$ver\$" "a pushed version tag"

	reset
	case_name="022 S2 gh-runner and feiyi publish as before"
	SIM_IMAGES="feiyi gh-runner"
	build
	built 0 2
	want_count 2 '^docker buildx build ' "one build each"
	want_count 0 '^docker (buildx build .*--platform|create|export) ' "arm64 work"
	publish
	((pub_rc == 0)) || bad "publish failed: $(<"$W/log")"
	for t in "gh-runner:sha-$short" "feiyi:sha-$short" feiyi:latest; do
		want_count 1 "^docker push .*docker.io/sudtanj/$t\$" "push of $t"
	done
	want_count 0 'imagetools create ' "manifests"
	record
	[[ -z $REPLY ]] || bad "a digest record was written without tailscale: $REPLY"

	reset
	case_name="022-AC-007 a rejected tailscale does not stop feiyi"
	SIM_IMAGES="feiyi tailscale"
	build
	SIM_WRONG_ID=tailscale:smoke-arm64
	publish
	want_count 1 "^docker push .*docker.io/sudtanj/feiyi:sha-$short\$" "feiyi push"
	nothing_published "rejected tailscale"
fi

# --- 023 S1: build, build-honeygain and publish as three runners ---------------------------------------------
cap=$(<docker-images/honeygain/max-unpacked)

# workflow_meta: the artifact steps (A_*), each job's passed output mapping, publish's job-level if:
declare -a A_JOB=() A_KIND=() A_NAME=() A_PATH=() A_IF=()
declare -a A_ID=() A_ART=() A_COE=()
declare -A OUT_MAP=() OUT_FAILED=() OUT_ID=() OUTCOME=()
PUB_IF=""
workflow_meta() {
	local line t ind job="" in_out=0 kind="" name="" path="" cond="" sid="" art="" coe=""
	flush_art() {
		[[ -z $kind ]] || { A_JOB+=("$job") A_KIND+=("$kind") A_NAME+=("$name") A_PATH+=("$path") A_IF+=("$cond")
			A_ID+=("$sid") A_ART+=("$art") A_COE+=("$coe"); }
		kind="" name="" path="" cond="" sid="" art="" coe=""
	}
	while IFS= read -r line || [[ -n $line ]]; do
		line=${line%$'\r'}
		t=${line#"${line%%[! ]*}"}
		ind=$((${#line} - ${#t}))
		[[ -n $t ]] || continue
		if ((ind == 2)) && [[ $t =~ ^([A-Za-z0-9_-]+):$ ]]; then
			flush_art
			job=${BASH_REMATCH[1]} in_out=0
			continue
		fi
		((ind != 4)) || { flush_art; in_out=0; [[ $t != outputs: ]] || in_out=1; }
		((ind == 4)) && [[ $job == publish && $t == 'if: '* ]] && PUB_IF=${t#if: }
		((in_out && ind == 6)) && [[ $job == build-honeygain && $t =~ ^([A-Za-z0-9_-]+):[[:space:]]+\$\{\{\ steps\.[A-Za-z0-9_-]+\.outputs\.([A-Za-z0-9_-]+)\ \}\}$ ]] &&
			[[ ${BASH_REMATCH[1]} != @(passed|failed) && ${BASH_REMATCH[2]} != artifact-id ]] && HG_MAP[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
		((in_out && ind == 6)) && [[ $t =~ ^passed:[[:space:]]+\$\{\{\ steps\.[A-Za-z0-9_-]+\.outputs\.passed\ \}\}$ ]] && OUT_MAP[$job]=1
		((in_out && ind == 6)) && [[ $t =~ ^failed:[[:space:]]+\$\{\{\ steps\.[A-Za-z0-9_-]+\.outputs\.failed\ \}\}$ ]] && OUT_FAILED[$job]=1
		((in_out && ind == 6)) && [[ $t =~ ^([A-Za-z0-9_-]+):[[:space:]]+\$\{\{\ steps\.([A-Za-z0-9_-]+)\.outputs\.artifact-id\ \}\}$ ]] &&
			OUT_ID[$job.${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
		if ((ind == 6)) && [[ $t == '- '* ]]; then
			flush_art
			t=${t#- }
			[[ $t != 'id: '* ]] || sid=${t#id: }
		fi
		case $t in
		'uses: actions/upload-artifact@'*) kind=up ;;
		'uses: actions/download-artifact@'*) kind=down ;;
		'if: '*) ((ind == 4)) || cond=${t#if: } ;;
		'id: '*) ((ind != 8)) || sid=${t#id: } ;;
		'artifact-ids: '*) ((ind != 10)) || art=${t#artifact-ids: } ;;
		'continue-on-error: '*) ((ind != 8)) || coe=${t#continue-on-error: } ;;
		'name: '*) ((ind != 10)) || name=${t#name: } ;;
		'path: '*) ((ind != 10)) || path=${t#path: } ;;
		esac
	done <"$wf"
	flush_art
}
workflow_meta

# expr_true EXPR: evaluates an if: as GitHub would on main, with the needs and step outputs of this case.
expr_true() {
	local e=$1 v
	[[ -n $e ]] || return 0
	e=${e#'${{ '}
	e=${e%' }}'}
	e=${e//'!cancelled()'/a == a}
	e=${e//'always()'/a == a}
	v="'refs/heads/main'"
	e=${e//github.ref/$v}
	v="''"
	[[ $UPLOADED != *" images-honeygain "* ]] || v="'1'"
	e=${e//needs.build-honeygain.outputs.artifact/$v}
	v="''"
	[[ $UPLOADED != *" images "* ]] || v="'1'"
	e=${e//needs.build.outputs.artifact/$v}
	v="'$NP_HG'"
	e=${e//needs.build-honeygain.outputs.passed/$v}
	v="'$NP_BUILD'"
	e=${e//needs.build.outputs.passed/$v}
	while [[ $e =~ steps\.[A-Za-z0-9_-]+\.outputs\.(passed|failed) ]]; do
		out_value "${BASH_REMATCH[1]}"
		v="'$REPLY'"
		e=${e//"${BASH_REMATCH[0]}"/$v}
	done
	while [[ $e =~ steps\.([A-Za-z0-9_-]+)\.outcome ]]; do
		v="'${OUTCOME[${BASH_REMATCH[1]}]-skipped}'"
		e=${e//"${BASH_REMATCH[0]}"/$v}
	done
	[[ ! $e =~ (needs|steps|github)\. ]] || { bad "cannot evaluate if: $1"; return 1; }
	eval "[[ $e ]]"
}

copy_dir() { # from to
	local f l
	for f in "$1"/*; do
		while IFS= read -r l || [[ -n $l ]]; do printf '%s\n' "$l"; done <"$f" >"$2/${f##*/}"
	done
}

# run_job JOB DIR: one build job on its own runner. JOB_RC is 1 when a step failed; uploads what its if: allows.
run_job() {
	local job=$1 i dir f some crashed=0
	RUNNER_TEMP=$W/$2
	copy_images
	: >"$W/output"
	SIM_PHASE=build
	JOB_RC=0
	steps_of "$job"
	((${#S_RUN[@]})) || bad "job $job has no run: step"
	for i in "${!S_RUN[@]}"; do
		expr_true "${S_IF[i]}" || continue
		run_block "${S_RUN[i]}" "${S_ENV[i]}" || {
			JOB_RC=1
			[[ ${S_IF[i]} == *outputs.failed* ]] || crashed=1
			break
		}
	done
	REPLY=""
	[[ -n ${OUT_FAILED[$job]-} ]] || bad "job $job must expose the output failed (reviewer NIT 3)"
	[[ -z ${OUT_MAP[$job]-} ]] || out_value passed
	if [[ $job == build ]]; then
		NP_BUILD=$REPLY
	else
		NP_HG=$REPLY
		local k
		for k in "${!HG_MAP[@]}"; do
			out_value "${HG_MAP[$k]}"
			HG_OUT[$k]=$REPLY
		done
	fi
	((!crashed)) || return 0
	for i in "${!A_JOB[@]}"; do
		[[ ${A_JOB[i]} == "$job" && ${A_KIND[i]} == up ]] || continue
		expr_true "${A_IF[i]}" || continue
		case ${A_NAME[i]} in
		images | images-honeygain) ;;
		*) bad "job $job uploads an unexpected artifact: ${A_NAME[i]}"; continue ;;
		esac
		dir=${A_PATH[i]/'${{ runner.temp }}'/$RUNNER_TEMP}
		some=0
		for f in "$dir"/*; do [[ ! -s $f ]] || some=1; done
		((some)) || bad "job $job uploads ${A_NAME[i]} from $dir, which holds nothing (if-no-files-found: error)"
		copy_dir "$dir" "$W/art/${A_NAME[i]}"
		UPLOADED+="${A_NAME[i]} "
	done
}

# build_jobs: both build jobs for SIM_IMAGES. BUILD_RC and HG_RC say whether each job turned red.
build_jobs() {
	run_job build .
	BUILD_RC=$JOB_RC
	run_job build-honeygain hg
	HG_RC=$JOB_RC
}

# art_name I: REPLY is the artifact that download step I takes by artifact-ids, empty (with a finding) when it
# does not name a build job output that holds an upload step id
art_name() {
	local i=$1 j job key sid
	REPLY=""
	[[ ${A_ART[i]} =~ ^\$\{\{\ needs\.([A-Za-z0-9_-]+)\.outputs\.([A-Za-z0-9_-]+)\ \}\}$ && -z ${A_NAME[i]} ]] ||
		{ bad "publish must download by artifact-ids from a build job output, not by name (security L1)"; REPLY=${A_NAME[i]}; return 0; }
	job=${BASH_REMATCH[1]} key=${BASH_REMATCH[2]}
	sid=${OUT_ID[$job.$key]-}
	for j in "${!A_JOB[@]}"; do
		[[ ${A_JOB[j]} == "$job" && ${A_KIND[j]} == up && -n $sid && ${A_ID[j]} == "$sid" ]] || continue
		REPLY=${A_NAME[j]}
	done
	[[ -n $REPLY ]] || bad "job $job output $key is not the artifact-id of one of its upload steps"
}

# run_publish: a fresh runner that holds only what the download steps bring. PUB_RAN, pub_rc, REC_TS, REC_HG.
run_publish() {
	local i dir sub=pub
	pub_rc=0 PUB_RAN=0 REC_TS="" REC_HG="" SIM_PHASE=publish
	expr_true "$PUB_IF" || return 0
	PUB_RAN=1
	[[ $UPLOADED == *" images "* ]] || sub=pub-hg
	[[ $UPLOADED == *" images-honeygain "* ]] || sub=pub-ts
	RUNNER_TEMP=$W/$sub
	copy_images
	local name
	for i in "${!A_JOB[@]}"; do
		[[ ${A_JOB[i]} == publish && ${A_KIND[i]} == down ]] || continue
		expr_true "${A_IF[i]}" || continue
		art_name "$i"
		name=$REPLY
		[[ -n $name ]] || continue
		if [[ $UPLOADED != *" $name "* || $SIM_DOWNLOAD_FAIL == "$name" ]]; then
			[[ $SIM_DOWNLOAD_FAIL == "$name" ]] || bad "publish downloads $name, which no job uploaded: the step fails"
			[[ ${A_COE[i]} == true ]] || pub_rc=1
			continue
		fi
		dir=${A_PATH[i]/'${{ runner.temp }}'/$RUNNER_TEMP}
		[[ -d $dir ]] || { bad "publish downloads $name into $dir, which the test does not expect"; continue; }
		copy_dir "$W/art/$name" "$dir"
	done
	steps_of publish
	OUTCOME=()
	for i in "${!S_RUN[@]}"; do
		[[ ${S_RUN[i]} != *dockerhub-login.sh* ]] || continue
		[[ -z ${S_ID[i]} ]] || OUTCOME[${S_ID[i]}]=skipped
		((pub_rc == 0)) || [[ ${S_IF[i]} == *"always()"* || ${S_IF[i]} == *"!cancelled()"* ]] || continue
		expr_true "${S_IF[i]}" || continue
		if run_block "${S_RUN[i]}" "${S_ENV[i]}"; then
			[[ -z ${S_ID[i]} ]] || OUTCOME[${S_ID[i]}]=success
		else
			pub_rc=1
			[[ -z ${S_ID[i]} ]] || OUTCOME[${S_ID[i]}]=failure
		fi
	done
	[[ ! -f $RUNNER_TEMP/tailscale-digest ]] || REC_TS=$(<"$RUNNER_TEMP/tailscale-digest")
	[[ ! -f $RUNNER_TEMP/honeygain-digest ]] || REC_HG=$(<"$RUNNER_TEMP/honeygain-digest")
}

published() { # repo version digest
	want_count 1 "^docker push .*$1:sha-$short-amd64\$" "$1: the amd64 push"
	want_count 1 "^docker push .*$1:sha-$short-arm64\$" "$1: the arm64 push"
	want_count 1 "imagetools create .*-t $1:sha-$short " "$1: the sha manifest"
	want_count 1 "imagetools create .*-t $1:$2 .*$1@$3" "$1: the version tag, from the manifest digest"
}
moved_current() { # repo digest
	want_count 1 "imagetools create .*-t $1:current .*$1@$2" "$1: current, from the manifest digest"
}
untouched() { # repo why
	want_count 0 "^docker (push|tag) .*$1[:@]" "$2: pushes of $1"
	want_count 0 "imagetools create .*$1[:@]" "$2: manifests of $1"
}
records() { # tailscale-record honeygain-record
	[[ $REC_TS == "$1" ]] || bad "tailscale record is '$REC_TS', want '$1'"
	[[ $REC_HG == "$2" ]] || bad "honeygain record is '$REC_HG', want '$2'"
}
ts_rec="$ver $d_list $sha"
hg_rec="$hgver $d_hg $sha"
source tests/fixtures/packetstream/workflow-cases.sh

reset
case_name="023-AC-005 the closed image is built only in build-honeygain, with its pins, for both platforms"
SIM_IMAGES="honeygain tailscale"
run_job build .
[[ $NP_BUILD == 1 ]] || bad "build passed=$NP_BUILD, want 1 (tailscale only)"
want_count 0 'honeygain' "job build touches honeygain"
: >"$W/calls"
run_job build-honeygain hg
((JOB_RC == 0)) || bad "build-honeygain failed: $(<"$W/log")"
[[ $NP_HG == 1 ]] || bad "build-honeygain passed=$NP_HG, want 1"
out_value failed
[[ $REPLY == 0 ]] || bad "build-honeygain failed=$REPLY, want 0"
want_count 0 'tailscale' "job build-honeygain touches another image"
want_count 2 '^docker buildx build ' "builds"
want_count 1 '^docker buildx build .*-t honeygain:smoke ' "the amd64 build"
want_count 1 '^docker buildx build .*--platform[ =]linux/arm64 .*-t honeygain:smoke-arm64 ' "the arm64 build"
for a in HONEYGAIN_VERSION= HONEYGAIN_SHA256= CC_SHA256= STATIC_SHA256= "GIT_REVISION=$sha"; do
	want_count 2 "^docker buildx build .*--build-arg $a" "builds with $a"
done
want_count 1 '^smoke docker-images/honeygain/smoke.sh honeygain:smoke$' "the smoke test"
want_count 0 '^docker (push|login)|--push' "a push from a build job"
[[ $UPLOADED == " images images-honeygain " ]] || bad "uploaded artifacts:$UPLOADED"

for imgs in tailscale ""; do
	reset
	case_name="023-AC-005 honeygain not selected ('$imgs'): build-honeygain does nothing and reports passed=0"
	SIM_IMAGES=$imgs
	run_job build-honeygain hg
	((JOB_RC == 0)) || bad "the job failed: $(<"$W/log")"
	[[ $NP_HG == 0 ]] || bad "passed=$NP_HG, want 0"
	want_count 0 '^(docker|smoke) ' "work for an unselected image"
	[[ $UPLOADED == " " ]] || bad "uploaded$UPLOADED"
done

reset
case_name="023-AC-005 nothing selected: publish does not run"
SIM_IMAGES=""
build_jobs
run_publish
((PUB_RAN == 0)) || bad "publish ran with nothing built"

reset
case_name="023-AC-005 publish: honeygain only"
SIM_IMAGES=honeygain
build_jobs
run_publish
((PUB_RAN && pub_rc == 0)) || bad "publish did not succeed (ran=$PUB_RAN): $(<"$W/log")"
published "$hg" "$hgver" "$d_hg"
want_count 1 "^docker tag $id_hg_amd $hg:sha-$short-amd64\$" "amd64 pushed by the verified ID"
want_count 1 "^docker tag $id_hg_arm $hg:sha-$short-arm64\$" "arm64 pushed by the verified ID"
want_count 2 '^docker push ' "pushes"
want_count 0 ':latest( |@|$)' "a latest tag"
records "" "$hg_rec"
[[ $(<"$W/summary") == *"$d_hg"* ]] || bad "the step summary lacks the manifest digest"

reset
case_name="023-AC-005 publish: tailscale only"
SIM_IMAGES=tailscale
build_jobs
run_publish
((PUB_RAN && pub_rc == 0)) || bad "publish did not succeed (ran=$PUB_RAN): $(<"$W/log")"
published "$repo" "$ver" "$d_list"
moved_current "$repo" "$d_list"
untouched "$hg" "not built"
records "$ts_rec" ""

reset
case_name="023-AC-005 publish: both, each with its own digest record"
SIM_IMAGES="honeygain tailscale"
build_jobs
run_publish
((PUB_RAN && pub_rc == 0)) || bad "publish did not succeed (ran=$PUB_RAN): $(<"$W/log")"
published "$hg" "$hgver" "$d_hg"
published "$repo" "$ver" "$d_list"
records "$ts_rec" "$hg_rec"

for row in "smoke fails:SIM_SMOKE_FAIL=honeygain:smoke" "arm64 build fails:SIM_BUILD_FAIL=honeygain:smoke-arm64" \
	"amd64 build fails:SIM_BUILD_FAIL=honeygain:smoke" "arm64 image over its cap:SIM_HG_BYTES=$((cap + 1))"; do
	reset
	case_name="023-AC-006 honeygain ${row%%:*}: its job is red, tailscale still publishes"
	SIM_IMAGES="honeygain tailscale"
	eval "${row#*:}"
	build_jobs
	((HG_RC == 1)) || bad "build-honeygain must turn red"
	((BUILD_RC == 0)) || bad "build must stay green: $(<"$W/log")"
	[[ $NP_HG == 0 ]] || bad "build-honeygain passed=$NP_HG, want 0"
	run_publish
	((PUB_RAN && pub_rc == 0)) || bad "publish did not succeed (ran=$PUB_RAN): $(<"$W/log")"
	published "$repo" "$ver" "$d_list"
	untouched "$hg" "failed"
	records "$ts_rec" ""
done

reset
case_name="023-AC-006 tailscale fails: honeygain still publishes"
SIM_IMAGES="honeygain tailscale" SIM_SMOKE_FAIL=tailscale:smoke
build_jobs
((BUILD_RC == 1 && HG_RC == 0)) || bad "only job build must turn red (build=$BUILD_RC honeygain=$HG_RC)"
run_publish
((PUB_RAN && pub_rc == 0)) || bad "publish did not succeed (ran=$PUB_RAN): $(<"$W/log")"
published "$hg" "$hgver" "$d_hg"
untouched "$repo" "failed"
records "" "$hg_rec"

reset
case_name="023-AC-006 build-honeygain cannot list the images: red, tailscale still publishes"
SIM_IMAGES=tailscale
run_job build .
SIM_DETECT_FAIL=1
run_job build-honeygain hg
((JOB_RC == 1)) || bad "build-honeygain must turn red"
run_publish
((PUB_RAN && pub_rc == 0)) || bad "publish did not succeed (ran=$PUB_RAN): $(<"$W/log")"
published "$repo" "$ver" "$d_list"
untouched "$hg" "no list"

reset
case_name="023-AC-006 build-honeygain died before it wrote an output (QEMU pull): tailscale still publishes"
SIM_IMAGES=tailscale
run_job build .
NP_HG=""
run_publish
((PUB_RAN && pub_rc == 0)) || bad "publish did not succeed (ran=$PUB_RAN): $(<"$W/log")"
published "$repo" "$ver" "$d_list"
records "$ts_rec" ""

for row in "arm64 push fails:SIM_PUSH_FAIL=*honeygain*-arm64" "amd64 push fails:SIM_PUSH_FAIL=*honeygain*-amd64" \
	"arm64 image ID differs:SIM_WRONG_ID=honeygain:smoke-arm64"; do
	reset
	case_name="023-AC-006 honeygain ${row%%:*}: no manifest, no record"
	SIM_IMAGES="honeygain tailscale"
	eval "${row#*:}"
	build_jobs
	run_publish
	((pub_rc != 0)) || bad "publish must end red"
	want_count 0 "imagetools create .*$hg[:@]" "honeygain manifests"
	want_count 1 "imagetools create .*-t $repo:sha-$short " "the tailscale sha manifest"
	want_count 1 "imagetools create .*-t $repo:$ver " "the tailscale version tag, although honeygain failed"
	moved_current "$repo" "$d_list"
	records "$ts_rec" ""
done

# a hostile build job adds the other image to its own artifact, under the name publish would trust
poison() { # artifact name
	local d=$W/art/$1 n=$2
	echo "$n=$id_other" >>"$d/ids.txt"
	echo "$n=$id_other" >>"$d/arm64.txt"
	echo "$n=evil" >>"$d/tags.txt"
	echo "$n:smoke $id_other" >"$d/$n.tar"
	echo "$n:smoke-arm64 $id_other" >"$d/$n.arm64.tar"
}
clean_of_poison() {
	want_count 0 "$id_other" "the planted image ID is used"
	want_count 0 ':evil( |@|$)' "the planted tag is used"
	want_count 0 '^docker load -i .*/images/honeygain\.' "honeygain loaded from the images artifact"
	want_count 0 '^docker load -i .*/images-honeygain/tailscale\.' "tailscale loaded from the honeygain artifact"
}

reset
case_name="023-AC-005 the images artifact claims honeygain, which its job did not build"
SIM_IMAGES=tailscale
build_jobs
poison images honeygain
run_publish
((PUB_RAN)) || bad "publish did not run"
clean_of_poison
untouched "$hg" "planted"
published "$repo" "$ver" "$d_list"
records "$ts_rec" ""

reset
case_name="023-AC-005 the honeygain artifact claims tailscale, which its job did not build"
SIM_IMAGES=honeygain
build_jobs
poison images-honeygain tailscale
run_publish
((PUB_RAN)) || bad "publish did not run"
clean_of_poison
untouched "$repo" "planted"
published "$hg" "$hgver" "$d_hg"
records "" "$hg_rec"

reset
case_name="023-AC-005 both built and each artifact claims the other image"
SIM_IMAGES="honeygain tailscale"
build_jobs
poison images honeygain
poison images-honeygain tailscale
run_publish
((PUB_RAN)) || bad "publish did not run"
clean_of_poison
published "$hg" "$hgver" "$d_hg"
published "$repo" "$ver" "$d_list"
records "$ts_rec" "$hg_rec"

reset
case_name="023-AC-006 honeygain arm64 image of exactly max-unpacked bytes passes"
SIM_IMAGES=honeygain SIM_HG_BYTES=$cap
run_job build-honeygain hg
[[ $NP_HG == 1 ]] || bad "passed=$NP_HG, want 1: $(<"$W/log")"

# --- 023 S2a: a failed resolve -------------------------------------------------------------------------------
for rc in 1 3; do
	reset
	case_name="023-AC-005 the tailscale resolver exits $rc: nothing of it is built or published, the others go on"
	SIM_IMAGES="tailscale gh-runner" SIM_UPSTREAM_FAIL=tailscale SIM_UPSTREAM_RC=$rc
	run_job build .
	((JOB_RC == 1)) || bad "job build must turn red"
	out_value failed
	[[ $REPLY == 1 ]] || bad "failed=$REPLY, want 1"
	out_value passed
	[[ $REPLY == 1 ]] || bad "passed=$REPLY, want 1 (gh-runner)"
	want_count 1 '^upstream tailscale$' "the resolve"
	want_count 0 '^docker buildx build .*tailscale' "a build of the unresolved image"
	NP_HG=0
	run_publish
	((PUB_RAN && pub_rc == 0)) || bad "publish did not succeed: $(<"$W/log")"
	untouched "$repo" "unresolved"
	want_count 1 "^docker push .*docker.io/sudtanj/gh-runner:sha-$short\$" "gh-runner push"
	records "" ""
done

reset
case_name="023-AC-005 an image without upstream.sh is built as before"
SIM_IMAGES=gh-runner
run_job build .
((JOB_RC == 0)) || bad "job build failed: $(<"$W/log")"
want_count 0 '^upstream ' "a resolve for an image without upstream.sh"

# --- 023 S2a: the deferred S1 review findings ----------------------------------------------------------------
reset
case_name="review SHOULD 1: a failed single-platform push keeps its extra tags back and no one else's"
SIM_IMAGES="feiyi tailscale"
run_job build .
NP_HG=0
SIM_PUSH_FAIL="*feiyi:sha-*"
run_publish
((pub_rc != 0)) || bad "publish must end red"
want_count 0 "^docker (tag|push) .*feiyi:latest" "an extra tag of the image whose push failed"
moved_current "$repo" "$d_list"

reset
case_name="review SHOULD 1: nothing tagged when main has moved, also after a failed push"
SIM_IMAGES="honeygain tailscale"
build_jobs
SIM_PUSH_FAIL="*honeygain*-arm64" SIM_HEAD=$(printf '9%.0s' {1..40})
run_publish
((pub_rc != 0)) || bad "publish must end red"
want_count 0 "imagetools create .*:($ver|$hgver|current) " "an extra tag while main has moved"

# put_art NAME FILE TEXT: a hostile build job rewrites one file of its own artifact
reset
case_name="review NIT 5: the honeygain download fails: tailscale still publishes"
SIM_IMAGES="honeygain tailscale"
build_jobs
SIM_DOWNLOAD_FAIL=images-honeygain
run_publish
published "$repo" "$ver" "$d_list"
moved_current "$repo" "$d_list"
untouched "$hg" "no artifact"
((pub_rc != 0)) || bad "a Honeygain that was built and not published must not look green"
[[ $(<"$W/log") == *"::error::honeygain was built but its artifact was not downloaded"* ]] || bad "no error annotation: $(<"$W/log")"

reset
case_name="023-AC-005 the rewrite reports no digest: no manifest"
build_jobs
SIM_OCI_DIGEST=nonsense
run_publish
((pub_rc != 0)) || bad "publish must end red"
want_count 0 "imagetools create .*$repo[:@]" "a manifest after a rewrite without a digest"

reset
case_name="023-AC-005 build passed and the images artifact is empty: the load step says so"
SIM_IMAGES=tailscale
build
: >"$W/images/ids.txt"
publish
((pub_rc != 0)) || bad "publish must end red"
[[ $(<"$W/log") == *"::error::images were built but their artifact was not downloaded"* ]] || bad "no error annotation: $(<"$W/log")"

reset
case_name="023-AC-005 the OCI rewrite fails: no manifest, no current, no record"
build_jobs
SIM_OCI_FAIL="docker://$repo:sha-$short-arm64"
run_publish
((pub_rc != 0)) || bad "publish must end red"
want_count 0 "imagetools create .*$repo[:@]" "a manifest or tag after a failed rewrite"
records "" ""

for bogus in "docker.io/sudtanj/dilu-runner:latest" "sha256:abc" "${id_hg_amd}0" "${id_hg_amd/sha256:/sha256:g}" "-a"; do
	reset
	case_name="security L2: a recorded image ID '$bogus' is refused although the load agrees with it"
	SIM_IMAGES="honeygain tailscale"
	build_jobs
	echo "honeygain=$bogus" >"$W/art/images-honeygain/ids.txt"
	echo "honeygain:smoke $bogus" >"$W/art/images-honeygain/honeygain.tar"
	run_publish
	((pub_rc != 0)) || bad "publish must end red"
	untouched "$hg" "bad ID"
	published "$repo" "$ver" "$d_list"

	reset
	case_name="security L2: a recorded arm64 ID '$bogus' is refused"
	SIM_IMAGES=honeygain
	build_jobs
	echo "honeygain=$bogus" >"$W/art/images-honeygain/arm64.txt"
	echo "honeygain:smoke-arm64 $bogus" >"$W/art/images-honeygain/honeygain.arm64.tar"
	run_publish
	((pub_rc != 0)) || bad "publish must end red"
	untouched "$hg" "bad arm64 ID"
done

reset
case_name="security L2: docker tag fails: nothing is pushed under that name"
SIM_IMAGES="honeygain tailscale"
build_jobs
SIM_TAG_FAIL="$hg:sha-$short-amd64"
run_publish
((pub_rc != 0)) || bad "publish must end red"
want_count 0 "^docker push .*$hg:" "a push after docker tag failed"
want_count 0 "imagetools create .*$hg[:@]" "a manifest after docker tag failed"
published "$repo" "$ver" "$d_list"

reset
case_name="security L5: honeygain's tags come from the resolved job output, not from its artifact"
SIM_IMAGES=honeygain
build_jobs
printf 'honeygain=evil\nhoneygain=latest\n' >"$W/art/images-honeygain/tags.txt"
run_publish
((PUB_RAN && pub_rc == 0)) || bad "publish did not succeed: $(<"$W/log")"
want_count 0 "$hg:(evil|latest)( |@|\$)" "a tag only the artifact names"
want_count 1 "imagetools create .*-t $hg:$hgver " "the version tag from the job output"
records "" "$hg_rec"

# --- 023 S2b: Honeygain resolves at build time ---------------------------------------------------------------
reset
case_name="023-AC-005 build-honeygain resolves before its first build and builds what was resolved"
SIM_IMAGES=honeygain
run_job build-honeygain hg
((JOB_RC == 0)) || bad "build-honeygain failed: $(<"$W/log")"
want_count 1 '^upstream honeygain$' "one resolve"
want_count 0 '^token-visible' "GH_TOKEN reaches a build or smoke step"
first=""
while IFS= read -r l; do
	[[ $l != "upstream honeygain" && $l != "docker buildx build "* ]] || { first=$l; break; }
done <"$W/calls"
[[ $first == "upstream honeygain" ]] || bad "the resolver must run before the first build, first was: $first"
for a in "${hg_env[@]}"; do
	want_count 2 "^docker buildx build .*--build-arg $a " "builds with $a"
done
count "^docker buildx build .*--label io\.github\.sudtanj\.upstream=${hg_env[*]} "
((REPLY == 2)) || bad "023-AC-033: both honeygain builds need the label io.github.sudtanj.upstream=${hg_env[*]}"
[[ " ${HG_OUT[*]-} " == *"$hgver"* ]] || bad "no job output of build-honeygain holds the version $hgver: ${HG_OUT[*]-none}"

reset
case_name="023-AC-005 job build never resolves or builds honeygain"
SIM_IMAGES="honeygain tailscale"
run_job build .
want_count 0 'honeygain' "job build touches honeygain"

reset
case_name="023-AC-005 honeygain not selected: no resolve"
SIM_IMAGES=tailscale
run_job build-honeygain hg
want_count 0 '^upstream ' "a resolve for an unselected image"

for rc in 1 3; do
	reset
	case_name="023-AC-035 the honeygain resolver exits $rc: nothing of it is built or published, tailscale goes on"
	SIM_IMAGES="honeygain tailscale" SIM_UPSTREAM_FAIL=honeygain SIM_UPSTREAM_RC=$rc
	build_jobs
	((HG_RC == 1 && BUILD_RC == 0)) || bad "only build-honeygain must turn red (build=$BUILD_RC honeygain=$HG_RC)"
	[[ $NP_HG == 0 ]] || bad "build-honeygain passed=$NP_HG, want 0"
	want_count 1 '^upstream honeygain$' "the resolve"
	want_count 0 '^docker buildx build .*honeygain' "a build of the unresolved image"
	run_publish
	((PUB_RAN && pub_rc == 0)) || bad "publish did not succeed (ran=$PUB_RAN): $(<"$W/log")"
	untouched "$hg" "unresolved"
	published "$repo" "$ver" "$d_list"
	records "$ts_rec" ""
done

reset
case_name="023-AC-005 publish tags the version and current from the job output, on a checkout without a tags file"
SIM_IMAGES=honeygain
build_jobs
run_publish
((PUB_RAN && pub_rc == 0)) || bad "publish did not succeed (ran=$PUB_RAN): $(<"$W/log")"
want_count 1 "imagetools create .*-t $hg:$hgver .*$hg@$d_hg" "the version tag"
moved_current "$hg" "$d_hg"
count "imagetools create .*-t $hg:sha-$short "
[[ " ${CALLS[0]-} " == *" --annotation index:org.opencontainers.image.version=$hgver "* ]] ||
	bad "the honeygain manifest lacks the version annotation: ${CALLS[0]-}"
records "" "$hg_rec"

for row in "empty:" "latest:latest" "two words:$hgver latest" "a shell word:$hgver;id" "an expansion:\$(id)" "a tag:evil"; do
	reset
	case_name="023-AC-005 the job output of build-honeygain is ${row%%:*}: no version tag, no current, red"
	SIM_IMAGES="honeygain tailscale"
	build_jobs
	((${#HG_OUT[@]})) || bad "build-honeygain hands no output to publish"
	for k in "${!HG_OUT[@]}"; do HG_OUT[$k]=${row#*:}; done
	run_publish
	((pub_rc != 0)) || bad "publish must end red"
	want_count 0 "imagetools create .*-t $hg:(latest|current|evil|$hgver)( |;|\\$|\$)" "a honeygain tag"
	want_count 0 "^docker push .*$hg:(latest|current|evil|$hgver)\$" "a pushed honeygain tag"
	[[ -z $REC_HG ]] || bad "a honeygain record was written: $REC_HG"
	moved_current "$repo" "$d_list"
done

# --- 023 S2b: current never goes backwards (security L2 of S2a) ----------------------------------------------
# name | version of current before | moves (y or n); tailscale builds 1.108.3, honeygain 1.2.3
while IFS='|' read -r name have moves; do
	reset
	case_name="023-L2 $name:current holds $have: $([[ $moves == y ]] && echo moves || echo stays)"
	SIM_IMAGES=$name
	if [[ $name == tailscale ]]; then SIM_CUR_TS=$have r=$repo v=$ver d=$d_list; else SIM_CUR_HG=$have r=$hg v=$hgver d=$d_hg; fi
	build_jobs
	run_publish
	((PUB_RAN && pub_rc == 0)) || bad "publish did not succeed (ran=$PUB_RAN): $(<"$W/log")"
	want_count 1 "imagetools create .*-t $r:$v " "the version tag goes out either way"
	if [[ $moves == y ]]; then
		moved_current "$r" "$d"
		[[ -z $have ]] || { count "^read-current .*sudtanj/$name:current"; ((REPLY > 0)) || bad "current was moved without being read"; }
	else
		want_count 0 "imagetools create .*-t $r:current " "current over a newer version"
		[[ $(<"$W/summary")$(<"$W/log") == *current*skipped* ]] || bad "nothing says current was skipped"
	fi
done <<'EOF2'
tailscale||y
tailscale|1.108.3|y
tailscale|1.108.2|y
tailscale|1.99.9|y
tailscale|1.9.0|y
tailscale|0.999.999|y
tailscale|none|y
tailscale|1.108.4|n
tailscale|1.108.10|n
tailscale|1.110.0|n
tailscale|2.0.0|n
honeygain||y
honeygain|1.2.3|y
honeygain|0.9.0|y
honeygain|none|y
honeygain|1.2.4|n
honeygain|1.10.0|n
honeygain|2.0.0|n
EOF2

reset
case_name="023-L2 a newer current of tailscale does not hold back honeygain"
SIM_IMAGES="honeygain tailscale" SIM_CUR_TS=9.0.0
build_jobs
run_publish
((pub_rc == 0)) || bad "publish failed: $(<"$W/log")"
want_count 0 "imagetools create .*-t $repo:current " "tailscale current"
moved_current "$hg" "$d_hg"

for name in tailscale honeygain; do
	reset
	case_name="023-L2 $name:current cannot be read: it stays, publish ends red"
	SIM_IMAGES=$name SIM_CUR_FAIL=$name
	build_jobs
	run_publish
	((pub_rc != 0)) || bad "publish must end red"
	want_count 0 "imagetools create .*sudtanj/$name:current " "current after a failed read"
done

# --- static: what the harness cannot execute -----------------------------------------------------------------
text=$(<"$wf")
case_name="review SHOULD 1: the tag step's condition"
ids=""
while IFS= read -r l; do
	[[ ! $l =~ if:[[:space:]]+\$\{\{\ !cancelled\(\)\ \&\&\ steps\.([A-Za-z0-9_-]+)\.outcome\ !=\ \'skipped\'\ \}\} ]] || ids=${BASH_REMATCH[1]}
done <<<"$text"
[[ -n $ids && $text == *"id: $ids"$'\n'* ]] ||
	bad "the extra-tags step needs: if: \${{ !cancelled() && steps.<push step id>.outcome != 'skipped' }}"

packetstream_cases

((fail)) || echo "ok image-workflow"
exit "$fail"
