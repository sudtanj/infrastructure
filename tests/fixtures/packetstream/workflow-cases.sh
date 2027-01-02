# shellcheck shell=bash disable=SC2154,SC2034
# PacketStream in the image workflow (specs/024-opi-packetstream, step P1; ACs 009, 010, 047, invariant 8).
# tests/image-workflow.sh sources it after its harness, whose fakes this extends for every later case, and calls
# packetstream_cases at the end; a file of its own so that the
# 024 rows stay apart from the other images' rows.
#
# INTERFACE the engineer must provide in .github/workflows/docker-images.yml
#   - job build-packetstream, shaped like build-honeygain: outputs passed, failed and artifact (the upload step's
#     artifact-id); when selected it runs, in this order, "bash docker-images/packetstream/test.sh", then
#     upstream.sh, fetch.sh (both with bash), the two builds tagged packetstream:smoke and :smoke-arm64 with
#     --label io.github.sudtanj.upstream=<versions.env on one line>, the arm64 size check and smoke.sh. Exit 3 of
#     upstream.sh leaves passed=0 failed=0. It writes under $RUNNER_TEMP/images-packetstream and uploads that.
#   - publish needs the three jobs, downloads images-packetstream by artifact-ids into
#     $RUNNER_TEMP/images-packetstream (continue-on-error), and runs "bash docker-images/packetstream/upstream.sh"
#     before the login step, only when job build-packetstream passed something.
#   - publish reads the binary with "docker create" and "docker cp <cid>:/usr/local/bin/psclient <file>" and
#     hashes the file with sha256sum. <file> is directly under $RUNNER_TEMP (mkdir and rm do nothing here and
#     there is no mktemp). It reads the configuration with "docker image inspect --format".
#   - the expected ENV is PS_IS_DOCKER=true, HOME=/var/lib/packetstream, GOMEMLIMIT=64MiB and the base's PATH
#     and SSL_CERT_FILE; any other variable fails.
#   - the digest record is $RUNNER_TEMP/packetstream-digest, "<version> sha256:<manifest> <commit sha>", uploaded
#     as the artifact packetstream-digest.
#   - publish uses builtins, no jq; it reads "current" with "docker buildx imagetools inspect" or "skopeo inspect".
#   Findings of the P1 reviews
#   - publish runs "timeout 180 bash docker-images/packetstream/upstream.sh"; exit 124 takes the same path as any
#     other failed resolve.
#   - verify_ps also requires {{json .Config.Healthcheck}} null, {{json .Config.Volumes}} null or {},
#     {{.Config.WorkingDir}} /home/nonroot, and {{json .RootFS.Layers}} equal to the layers of the base plus
#     exactly one. The base is read per platform: "docker pull --platform linux/<arch>
#     gcr.io/distroless/static-debian13:nonroot@sha256:<STATIC_SHA256 of publish own resolve>", then "docker image
#     inspect --format" of that reference, then "docker rmi" of it before the other platform is pulled: the
#     classic image store refuses a second pull under the same digest ("cannot overwrite digest").
#   - a non-empty ids.txt of a closed artifact without its image line adds that image to rejected.txt.

ps=docker.io/sudtanj/packetstream
psver=2.5.2
h64() { hex "$1"; REPLY=${REPLY#sha256:}; }
h64 a; h_amd=$REPLY
h64 b; h_arm=$REPLY
h64 c; h_evil=$REPLY
h64 5; h_static=$REPLY
hex 6; id_ps_amd=$REPLY
hex 8; id_ps_arm=$REPLY
hex 9; d_ps=$REPLY
# the layers of the base per platform (the real one has 13), and the one the build adds
h64 d; l_amd1=$REPLY
h64 e; l_amd2=$REPLY
h64 f; l_arm1=$REPLY
h64 7; l_arm2=$REPLY
h64 8; l_add=$REPLY
h64 0; l_evil=$REPLY
ps_base=gcr.io/distroless/static-debian13
ps_env=(PS_VERSION=$psver PS_SEQUENCE=3 PS_TRUST_GENERATION=1 "PS_SHA256_AMD64=$h_amd" PS_SIZE_AMD64=16623492
	"PS_SHA256_ARM64=$h_arm" PS_SIZE_ARM64=15329673 "STATIC_SHA256=$h_static")
ps_label="${ps_env[*]}"
ps_cap=21000000
[[ ! -f docker-images/packetstream/max-unpacked ]] || ps_cap=$(<docker-images/packetstream/max-unpacked)
wf_text=$(<"$wf")
ps_job=0
[[ $wf_text != *$'\n  build-packetstream:'* ]] || ps_job=1

eval "ps_base_$(declare -f docker)"
eval "ps_base_$(declare -f skopeo)"
eval "ps_base_$(declare -f bash)"
eval "ps_base_$(declare -f fake_upstream)"
eval "ps_base_$(declare -f copy_images)"
eval "ps_base_$(declare -f reset)"
eval "ps_base_$(declare -f steps_of)"
eval "ps_base_$(declare -f expr_true)"
eval "ps_base_$(declare -f timeout)"

# ps_layers base|image ARCH: REPLY is the JSON of .RootFS.Layers
ps_layers() {
	local one=$l_amd1 two=$l_amd2 fault="" l sep=""
	[[ $2 == amd64 ]] || one=$l_arm1 two=$l_arm2
	local -a all=("$one" "$two")
	if [[ $1 == image ]]; then
		[[ $SIM_PS_CFG != "$2":* ]] || fault=${SIM_PS_CFG#*:}
		case $fault in
		layer-extra) all+=("$l_add" "$l_evil") ;;
		layer-replaced) all=("$one" "$l_evil" "$l_add") ;;
		layer-none) ;;
		*) all+=("$l_add") ;;
		esac
	fi
	REPLY="["
	for l in "${all[@]}"; do REPLY+="$sep\"sha256:$l\""; sep=,; done
	REPLY+="]"
}
# the fields of .RootFS.Layers in a format
ps_layer_fields() { # format kind arch: REPLY
	local out=$1 json lines n
	ps_layers "$2" "$3"
	json=$REPLY
	lines=${json//[\[\]\"]/}
	n=${lines//[!,]/}
	n=$((${#n} + 1))
	printf -v lines "%s\n" ${lines//,/ }
	out=${out//"{{json .RootFS.Layers}}"/$json}
	out=${out//"{{len .RootFS.Layers}}"/$n}
	out=${out//"{{range .RootFS.Layers}}{{println .}}{{end}}"/$lines}
	REPLY=$out
}
timeout() {
	if [[ $* == *docker-images/packetstream/upstream.sh ]]; then
		log "ps-timeout $SIM_PHASE $*"
		[[ $SIM_PHASE != publish ]] || ((!SIM_PS_HANG)) || return 124
	fi
	ps_base_timeout "$@"
}

copy_images() {
	ps_base_copy_images
	local f l
	for f in versions.env tags platforms max-unpacked; do
		[[ ! -f $images_dir/packetstream/$f ]] || : >"$images_dir/packetstream/$f"
		[[ $f != versions.env && $f != tags && -f docker-images/packetstream/$f ]] || continue
		while IFS= read -r l || [[ -n $l ]]; do printf '%s\n' "$l"; done <"docker-images/packetstream/$f" >"$images_dir/packetstream/$f"
	done
}
reset() {
	ps_base_reset
	SIM_PS_TEST_FAIL=0 SIM_PS_FETCH_FAIL=0 SIM_PS_BUILD_RC=0 SIM_PS_PUB_RC=0 SIM_PS_MOVED=0 SIM_PS_BIN="" SIM_PS_CP_FAIL=""
	SIM_PS_CFG="" SIM_PS_BYTES=1000000 SIM_PS_CUR="" SIM_PS_CUR_VER=$psver SIM_PS_CUR_FAIL=0 SIM_PS_CUR_LABEL=""
	SIM_PS_HANG=0 SIM_PS_PULL_FAIL="" SIM_PS_RMI_FAIL=""
	: >"$W/ps-pulled"
	NP_PS=""
}
fake_upstream() { # name
	[[ $1 == packetstream ]] || { ps_base_fake_upstream "$1"; return; }
	log "upstream packetstream $SIM_PHASE"
	local rc=$SIM_PS_BUILD_RC
	[[ $SIM_PHASE != publish ]] || rc=$SIM_PS_PUB_RC
	((rc == 0)) || { echo "upstream: cannot resolve" >&2; return "$rc"; }
	local -a e=("${ps_env[@]}")
	[[ $SIM_PHASE != publish ]] || ((!SIM_PS_MOVED)) || e=(PS_VERSION=2.5.3 PS_SEQUENCE=4 "${ps_env[@]:2:1}" "PS_SHA256_AMD64=$h_evil" "${ps_env[@]:4}")
	printf '%s\n' "${e[@]}" >"${IMAGES_DIR:-docker-images}/packetstream/versions.env"
	printf '%s\ncurrent\n' "${e[0]#*=}" >"${IMAGES_DIR:-docker-images}/packetstream/tags"
}
bash() {
	case $1 in
	docker-images/packetstream/test.sh)
		log "ps-test"
		((!SIM_PS_TEST_FAIL))
		;;
	docker-images/packetstream/fetch.sh | */src/packetstream/fetch.sh)
		log "ps-fetch"
		((!SIM_PS_FETCH_FAIL)) || return 1
		echo psclient-amd64 >"${IMAGES_DIR:-docker-images}/packetstream/client-amd64"
		echo psclient-arm64 >"${IMAGES_DIR:-docker-images}/packetstream/client-arm64"
		;;
	*) ps_base_bash "$@" ;;
	esac
}
# sha256sum of the fake binaries, as FILE arguments, stdin or -c
ps_hash() {
	case $1 in
	psclient-amd64) REPLY=$h_amd ;;
	psclient-arm64) REPLY=$h_arm ;;
	*) REPLY=$h_evil ;;
	esac
}
sha256sum() {
	local a check=0 f line sum rc=0
	local -a files=()
	for a; do
		case $a in
		-c | --check) check=1 ;;
		-) ;;
		-*) ;;
		*) files+=("$a") ;;
		esac
	done
	if ((check)); then
		while read -r sum f; do
			[[ -f $f ]] && ps_hash "$(<"$f")" && [[ $REPLY == "$sum" ]] || rc=1
		done < <(if ((${#files[@]})); then printf '%s\n' "$(<"${files[0]}")"; else while IFS= read -r line; do printf '%s\n' "$line"; done; fi)
		return "$rc"
	fi
	if ((${#files[@]} == 0)); then
		IFS= read -r line
		ps_hash "$line"
		printf '%s  -\n' "$REPLY"
		return
	fi
	for f in "${files[@]}"; do
		[[ -f $f ]] || return 1
		ps_hash "$(<"$f")"
		printf '%s  %s\n' "$REPLY" "$f"
	done
}

# the configuration of one loaded PacketStream image, with the fault SIM_PS_CFG="<arch>:<what>"
ps_config() { # arch format: REPLY
	local fault="" out=$2 user=65532:65532 ep=/usr/local/bin/psclient cmd="" vlabel=$psver ulabel=$ps_label e j sep
	[[ $SIM_PS_CFG != "$1":* ]] || fault=${SIM_PS_CFG#*:}
	local -a env=(PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
		PS_IS_DOCKER=true HOME=/var/lib/packetstream GOMEMLIMIT=64MiB)
	case $fault in
	user) user=0:0 ;;
	entrypoint) ep=/bin/sh ;;
	cmd) cmd=--extra ;;
	env-missing) env=("${env[@]:0:2}" "${env[@]:3}") ;;
	env-changed) env[4]=GOMEMLIMIT=1GiB ;;
	env-extra) env+=(HTTPS_PROXY=http://example.com:8080) ;;
	version-label) vlabel=2.5.1 ;;
	upstream-label) ulabel=${ulabel/PS_SEQUENCE=3/PS_SEQUENCE=2} ;;
	esac
	local health=null volumes=null nvol=0 workdir=/home/nonroot
	case $fault in
	healthcheck) health="{\"Test\":[\"CMD\",\"/usr/local/bin/psclient\"]}" ;;
	healthcheck-none) health="{\"Test\":[\"NONE\"]}" ;;
	volumes) volumes="{\"/var/lib/packetstream\":{}}" nvol=1 ;;
	volumes-empty) volumes="{}" ;;
	workdir) workdir=/var/lib/packetstream ;;
	workdir-empty) workdir="" ;;
	esac
	out=${out//"{{json .Config.Healthcheck}}"/$health}
	out=${out//"{{json .Config.Volumes}}"/$volumes}
	out=${out//"{{len .Config.Volumes}}"/$nvol}
	out=${out//"{{json .Config.WorkingDir}}"/\"$workdir\"}
	out=${out//"{{.Config.WorkingDir}}"/$workdir}
	ps_layer_fields "$out" image "$1"
	out=$REPLY
	j="" sep=""
	for e in "${env[@]}"; do j+="$sep\"$e\""; sep=,; done
	out=${out//'{{.Config.User}}'/$user}
	out=${out//'{{json .Config.User}}'/\"$user\"}
	out=${out//'{{json .Config.Entrypoint}}'/[\"$ep\"]}
	out=${out//'{{.Config.Entrypoint}}'/[$ep]}
	if [[ -n $cmd ]]; then
		out=${out//'{{json .Config.Cmd}}'/[\"$cmd\"]}
		out=${out//'{{.Config.Cmd}}'/[$cmd]}
	else
		out=${out//'{{json .Config.Cmd}}'/null}
		out=${out//'{{.Config.Cmd}}'/[]}
	fi
	out=${out//'{{json .Config.Env}}'/[$j]}
	out=${out//'{{.Config.Env}}'/[${env[*]}]}
	printf -v e '%s\n' "${env[@]}"
	out=${out//'{{range .Config.Env}}{{println .}}{{end}}'/$e}
	out=${out//'{{index .Config.Labels "org.opencontainers.image.version"}}'/$vlabel}
	out=${out//'{{index .Config.Labels "io.github.sudtanj.upstream"}}'/$ulabel}
	[[ $out != *'{{json .Config'* && $out != *'{{.Config'* && $out != *'{{index .Config'* && $out != *'{{range'* && $out != *.RootFS* ]] ||
		log "unfaked-format $2"
	REPLY=$out
}
ps_ref_arch() { # ref: REPLY is amd64 or arm64, or fails for another image
	case $1 in
	packetstream:smoke | "$id_ps_amd" | cid-ps-amd64*) REPLY=amd64 ;;
	packetstream:smoke-arm64 | "$id_ps_arm" | cid-ps-arm64*) REPLY=arm64 ;;
	*) return 1 ;;
	esac
}
# what "current" of packetstream answers to KIND (raw, image or label)
ps_current() {
	((!SIM_PS_CUR_FAIL)) || { echo "ERROR: $ps:current: unexpected status 500 Internal Server Error" >&2; return 1; }
	[[ -n $SIM_PS_CUR ]] || { echo "ERROR: $ps:current: not found" >&2; return 1; }
	local label=${ps_label/PS_SEQUENCE=3/PS_SEQUENCE=$SIM_PS_CUR}
	label=${label/PS_VERSION=$psver/PS_VERSION=$SIM_PS_CUR_VER}
	[[ -z $SIM_PS_CUR_LABEL ]] || label=$SIM_PS_CUR_LABEL
	[[ $label != none ]] || label=""
	local l="{}"
	[[ -z $label ]] || l="{\"io.github.sudtanj.upstream\":\"$label\"}"
	case $1 in
	raw) printf '{"schemaVersion":2,"manifests":[],"annotations":{"org.opencontainers.image.version":"%s"}}\n' "$SIM_PS_CUR_VER" ;;
	image) printf '{"linux/amd64":{"config":{"Labels":%s}},"linux/arm64":{"config":{"Labels":%s}}}\n' "$l" "$l" ;;
	label) printf '%s\n' "$label" ;;
	config) printf '{"config":{"Labels":%s},"Labels":%s}\n' "$l" "$l" ;;
	esac
}
docker() {
	local a ref="" format="" kind="" arch
	case "$1 ${2-}" in
	pull\ *)
		for ((a = 2; a <= $#; a++)); do
			case ${!a} in
			--platform) ((a++)); kind=${!a} ;;
			--platform=*) kind=${!a#*=} ;;
			-*) ;;
			*) ref=${!a} ;;
			esac
		done
		if [[ $ref == "$ps_base"*"@sha256:$h_static" ]]; then
			log "docker $*"
			arch=${kind#linux/}
			[[ $arch == @(amd64|arm64) && $SIM_PS_PULL_FAIL != "$arch" ]] || return 1
			# the classic image store keeps one image per digest reference
			[[ ! -s $W/ps-pulled ]] || { echo "cannot overwrite digest sha256:$h_static" >&2; return 1; }
			echo "$arch" >"$W/ps-pulled"
			return 0
		fi
		;;
	rmi\ *)
		if [[ $2 == "$ps_base"*"@sha256:$h_static" && -s $W/ps-pulled ]]; then
			log "docker $*"
			[[ $SIM_PS_RMI_FAIL != "$(<"$W/ps-pulled")" ]] || return 1
			: >"$W/ps-pulled"
			return 0
		fi
		;;
	"image inspect")
		for ((a = 3; a <= $#; a++)); do
			case ${!a} in
			--format | -f) ((a++)); format=${!a} ;;
			--platform) ((a++)); kind=${!a#linux/} ;;
			*) ref=${!a} ;;
			esac
		done
		if [[ $ref == "$ps_base"* ]]; then
			log "docker $*"
			arch=$(<"$W/ps-pulled")
			[[ $ref == *"@sha256:$h_static" && -n $arch ]] || return 1
			ps_layer_fields "$format" base "${kind:-$arch}"
			printf "%s\n" "$REPLY"
			return
		fi
		if ps_ref_arch "$ref"; then
			arch=$REPLY
			log "docker $*"
			local id=$id_ps_amd lref lid
			[[ $arch == amd64 ]] || id=$id_ps_arm
			if [[ $SIM_PHASE == publish ]]; then
				while read -r lref lid; do [[ $lref != "$ref" || $lid == - ]] || id=$lid; done <"$W/loaded"
				[[ $ref != "$SIM_WRONG_ID" ]] || id=$id_other
			fi
			local out=${format:-ok}
			out=${out//'{{.Id}}'/$id}
			out=${out//'{{.Size}}'/1000}
			out=${out//'{{.Architecture}}'/$arch}
			out=${out//'{{.Os}}'/linux}
			ps_config "$arch" "$out"
			printf '%s\n' "$REPLY"
			return
		fi
		;;
	create\ *)
		for a in "$@"; do
			if ps_ref_arch "$a"; then
				log "docker $*"
				echo "cid-ps-$REPLY"
				return 0
			fi
		done
		;;
	cp\ *)
		log "docker $*"
		local src=${@: -2:1} dst=${!#}
		ps_ref_arch "${src%%:*}" && [[ ${src#*:} == /usr/local/bin/psclient && $dst != - ]] || return 1
		arch=$REPLY
		[[ $SIM_PS_CP_FAIL != "$arch" ]] || return 1
		[[ ! -d $dst ]] || dst=$dst/psclient
		if [[ $SIM_PS_BIN == "$arch" ]]; then echo psclient-evil >"$dst"; else echo "psclient-$arch" >"$dst"; fi
		return 0
		;;
	export\ *)
		[[ ${!#} != cid-ps-* ]] || { log "docker $*"; echo "$SIM_PS_BYTES"; return 0; }
		;;
	"buildx imagetools")
		if [[ ${3-} == inspect ]]; then
			for ((a = 4; a <= $#; a++)); do
				case ${!a} in
				--raw) kind=raw ;;
				--format)
					((a++))
					case ${!a} in
					*json*.Image* | *json*Labels*) kind=image ;;
					*io.github.sudtanj.upstream*) kind=label ;;
					*json*) kind=raw ;;
					esac
					;;
				-*) ;;
				*) ref=${!a} ;;
				esac
			done
			if [[ $ref == *sudtanj/packetstream:current && -n $kind ]]; then
				log "docker $*"
				log "read-current $ref"
				ps_current "$kind"
				return
			fi
		elif [[ $* == *sudtanj/packetstream[:@]* ]]; then
			local d_list=$d_ps
			ps_base_docker "$@"
			return
		fi
		;;
	esac
	ps_base_docker "$@"
}
skopeo() {
	if [[ $1 == inspect && ${!#} == *sudtanj/packetstream:current ]]; then
		log "skopeo $*"
		log "read-current ${!#}"
		case $* in
		*--raw*) ps_current raw ;;
		*) ps_current config ;;
		esac
		return
	fi
	ps_base_skopeo "$@"
}
steps_of() {
	local text=$wf_text k
	for k in passed:$NP_PS failed: artifact:; do
		text=${text//"\${{ needs.build-packetstream.outputs.${k%%:*} }}"/\"${k#*:}\"}
	done
	printf '%s\n' "$text" >"$W/ps/wf.yml"
	local wf=$W/ps/wf.yml
	ps_base_steps_of "$1"
}
expr_true() {
	local e=$1 v="''"
	[[ $UPLOADED != *" images-packetstream "* ]] || v="'1'"
	e=${e//needs.build-packetstream.outputs.artifact/$v}
	v="'$NP_PS'"
	e=${e//needs.build-packetstream.outputs.passed/$v}
	ps_base_expr_true "$e"
}
run_job() { # job dir
	local job=$1 i dir f some crashed=0 k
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
	[[ -n ${OUT_FAILED[$job]-} ]] || bad "job $job must expose the output failed"
	[[ -z ${OUT_MAP[$job]-} ]] || out_value passed
	case $job in
	build) NP_BUILD=$REPLY ;;
	build-packetstream) NP_PS=$REPLY ;;
	*)
		NP_HG=$REPLY
		for k in "${!HG_MAP[@]}"; do
			out_value "${HG_MAP[$k]}"
			HG_OUT[$k]=$REPLY
		done
		;;
	esac
	((!crashed)) || return 0
	for i in "${!A_JOB[@]}"; do
		[[ ${A_JOB[i]} == "$job" && ${A_KIND[i]} == up ]] || continue
		expr_true "${A_IF[i]}" || continue
		case ${A_NAME[i]} in
		images | images-honeygain | images-packetstream) ;;
		*) bad "job $job uploads an unexpected artifact: ${A_NAME[i]}"; continue ;;
		esac
		dir=${A_PATH[i]/'${{ runner.temp }}'/$RUNNER_TEMP}
		some=0
		for f in "$dir"/*; do [[ ! -s $f ]] || some=1; done
		((some)) || bad "job $job uploads ${A_NAME[i]} from $dir, which holds nothing"
		copy_dir "$dir" "$W/art/${A_NAME[i]}"
		UPLOADED+="${A_NAME[i]} "
	done
}
build_jobs() {
	run_job build .
	BUILD_RC=$JOB_RC
	run_job build-honeygain hg
	HG_RC=$JOB_RC
	PS_RC=0 NP_PS=""
	((ps_job)) || [[ " $SIM_IMAGES " == *" packetstream "* ]] || return 0
	run_job build-packetstream ps
	PS_RC=$JOB_RC
}
run_publish() {
	local i dir name sub=pub
	pub_rc=0 PUB_RAN=0 REC_TS="" REC_HG="" REC_PS="" SIM_PHASE=publish
	expr_true "$PUB_IF" || return 0
	PUB_RAN=1
	[[ $UPLOADED == *" images "* ]] || sub=pub-hg
	[[ $UPLOADED == *" images-honeygain "* ]] || sub=pub-ts
	[[ $UPLOADED != *" images-packetstream "* ]] || sub=pub-ps
	RUNNER_TEMP=$W/$sub
	copy_images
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
		[[ -z ${S_ID[i]} ]] || OUTCOME[${S_ID[i]}]=skipped
		((pub_rc == 0)) || [[ ${S_IF[i]} == *"always()"* || ${S_IF[i]} == *"!cancelled()"* ]] || continue
		expr_true "${S_IF[i]}" || continue
		[[ ${S_RUN[i]} != *dockerhub-login.sh* ]] || { log login; continue; }
		if run_block "${S_RUN[i]}" "${S_ENV[i]}"; then
			[[ -z ${S_ID[i]} ]] || OUTCOME[${S_ID[i]}]=success
		else
			pub_rc=1
			[[ -z ${S_ID[i]} ]] || OUTCOME[${S_ID[i]}]=failure
		fi
	done
	[[ ! -f $RUNNER_TEMP/tailscale-digest ]] || REC_TS=$(<"$RUNNER_TEMP/tailscale-digest")
	[[ ! -f $RUNNER_TEMP/honeygain-digest ]] || REC_HG=$(<"$RUNNER_TEMP/honeygain-digest")
	[[ ! -f $RUNNER_TEMP/packetstream-digest ]] || REC_PS=$(<"$RUNNER_TEMP/packetstream-digest")
	want_count 0 '^unfaked-format ' "an image inspect format this test does not know"
	want_count 0 '^docker (run|start|exec) .*(packetstream|cid-ps|sha256:(6666|8888))' "publish runs the closed binary"
}
ps_rec="$psver $d_ps $sha"

# ps_ok: the packetstream-only publish of a good build
ps_build() { # [images]
	SIM_IMAGES=${1:-packetstream}
	build_jobs
}
ps_publish_ran() { # exit: 0 or 1
	((PUB_RAN)) || bad "publish did not run"
	(((pub_rc != 0) == $1)) || bad "publish exit $pub_rc, want $1: $(<"$W/log")"
}
# ps_held_back WHY: nothing of packetstream left the runner, and tailscale still published
ps_held_back() {
	untouched "$ps" "$1"
	[[ -z $REC_PS ]] || bad "$1: a packetstream digest record was written: $REC_PS"
	published "$repo" "$ver" "$d_list"
	moved_current "$repo" "$d_list"
}

# the five Low findings of the P1 reviews that live in publish (1, 2 and 4)
packetstream_review_cases() {
local row set art
reset
case_name="024-P1-low1 publish gives its own resolve 180 seconds"
ps_build
run_publish
ps_publish_ran 0
want_count 1 "^ps-timeout publish (-[^ ]+ )*180 bash docker-images/packetstream/upstream.sh\$" "the time limit"

reset
case_name="024-P1-low1 the resolve in publish hangs: packetstream rejected, tailscale published"
ps_build "packetstream tailscale"
SIM_PS_HANG=1
run_publish
ps_publish_ran 1
ps_held_back "hung resolve"
[[ $(<"$W/log") == *"could not be resolved again"* ]] || bad "not the failed-resolve path: $(<"$W/log")"

reset
case_name="024-P1-low2 the base is read per platform at the digest publish resolved"
ps_build
run_publish
ps_publish_ran 0
published "$ps" "$psver" "$d_ps"
for row in amd64 arm64; do
	want_count 1 "^docker pull .*linux/$row .*$ps_base(:nonroot)?@sha256:$h_static\$" "the $row base"
done

reset
case_name="024-P1-low2 an empty Volumes object is none"
ps_build
SIM_PS_CFG=arm64:volumes-empty
run_publish
ps_publish_ran 0
published "$ps" "$psver" "$d_ps"

while IFS="|" read -r row set; do
	reset
	case_name="024-P1-low2 $row: nothing of packetstream is published, tailscale is, publish is red"
	ps_build "packetstream tailscale"
	eval "$set"
	run_publish
	ps_publish_ran 1
	ps_held_back "$row"
done <<"EOF2"
the amd64 image has a healthcheck|SIM_PS_CFG=amd64:healthcheck
the arm64 image has a healthcheck|SIM_PS_CFG=arm64:healthcheck
the arm64 image disables a healthcheck|SIM_PS_CFG=arm64:healthcheck-none
the amd64 image declares a volume|SIM_PS_CFG=amd64:volumes
the arm64 image declares a volume|SIM_PS_CFG=arm64:volumes
the amd64 working directory differs|SIM_PS_CFG=amd64:workdir
the arm64 working directory is empty|SIM_PS_CFG=arm64:workdir-empty
the amd64 image has a layer too many|SIM_PS_CFG=amd64:layer-extra
the arm64 image has a layer too many|SIM_PS_CFG=arm64:layer-extra
the amd64 image replaces a base layer|SIM_PS_CFG=amd64:layer-replaced
the arm64 image replaces a base layer|SIM_PS_CFG=arm64:layer-replaced
the arm64 image adds no layer|SIM_PS_CFG=arm64:layer-none
the amd64 base cannot be pulled|SIM_PS_PULL_FAIL=amd64
the arm64 base cannot be pulled|SIM_PS_PULL_FAIL=arm64
the amd64 base cannot be removed|SIM_PS_RMI_FAIL=amd64
the arm64 base cannot be removed|SIM_PS_RMI_FAIL=arm64
EOF2

# name of the image | its artifact | what its ids.txt holds instead of its own line
for art in packetstream honeygain; do
	for row in "$art""x=$id_ps_amd" "tailscale=$id_other" "junk"; do
		reset
		case_name="024-P1-low4 images-$art/ids.txt holds only '${row%%=*}': $art rejected, publish red"
		ps_build "$art tailscale"
		printf "%s\n" "$row" >"$W/art/images-$art/ids.txt"
		run_publish
		ps_publish_ran 1
		untouched "docker.io/sudtanj/$art" "no line of its own"
		[[ $'\n'$(<"$RUNNER_TEMP/rejected.txt")$'\n' == *$'\n'"$art"$'\n'* ]] || bad "rejected.txt lacks $art"
		published "$repo" "$ver" "$d_list"
		moved_current "$repo" "$d_list"
	done
done
}

packetstream_cases() {
# --- build-packetstream --------------------------------------------------------------------------------------
reset
case_name="024-AC-001 the real-tool tests run, then resolve, fetch and both builds"
ps_build
((PS_RC == 0)) || bad "build-packetstream failed: $(<"$W/log")"
[[ $NP_PS == 1 ]] || bad "build-packetstream passed=$NP_PS, want 1"
order=""
while IFS= read -r l; do
	case $l in
	ps-test) order+="test " ;;
	"upstream packetstream build") order+="resolve " ;;
	ps-fetch) order+="fetch " ;;
	"docker buildx build "*) order+="build " ;;
	"smoke docker-images/packetstream/"*) order+="smoke " ;;
	esac
done <"$W/calls"
[[ $order == "test resolve fetch build build smoke " ]] || bad "order was: $order"
for a in "${ps_env[@]}"; do
	want_count 2 "^docker buildx build .*--build-arg $a " "builds with $a"
done
count "^docker buildx build .*--label io\.github\.sudtanj\.upstream=$ps_label "
((REPLY == 2)) || bad "both builds need the label io.github.sudtanj.upstream=$ps_label"
want_count 1 '^docker buildx build .*--platform[ =]linux/arm64 .*-t packetstream:smoke-arm64 ' "the arm64 build"
want_count 1 '^smoke docker-images/packetstream/smoke.sh packetstream:smoke$' "the smoke test"
want_count 0 '^token-visible' "GH_TOKEN reaches a build or smoke step"
want_count 0 '^docker (push|login)|--push' "a push from a build job"
[[ $UPLOADED == *" images-packetstream "* ]] || bad "uploaded artifacts:$UPLOADED"

reset
case_name="024-AC-010 jobs build and build-honeygain never touch packetstream"
SIM_IMAGES="honeygain packetstream tailscale"
run_job build .
run_job build-honeygain hg
want_count 0 'packetstream' "another job builds, resolves or runs packetstream"

reset
case_name="024-AC-009 packetstream not selected: nothing happens"
SIM_IMAGES=tailscale
run_job build-packetstream ps
((JOB_RC == 0)) || bad "the job failed: $(<"$W/log")"
[[ $NP_PS == 0 ]] || bad "passed=$NP_PS, want 0"
want_count 0 '^(docker|smoke|upstream|ps-fetch)' "work for an unselected image"

# name | settings | job red (1) or green (0) | what must not have happened
while IFS='|' read -r row set red never; do
	reset
	case_name="024-AC-001 build-packetstream: $row"
	eval "$set"
	ps_build
	((PS_RC == red)) || bad "job exit $PS_RC, want $red: $(<"$W/log")"
	[[ $NP_PS == 0 ]] || bad "passed=$NP_PS, want 0"
	out_value failed
	[[ $REPLY == "$red" ]] || bad "failed=$REPLY, want $red"
	[[ $UPLOADED != *" images-packetstream "* ]] || bad "an artifact was uploaded"
	[[ -z $never ]] || want_count 0 "$never" "work after the failure"
done <<'EOF2'
the real-tool tests fail|SIM_PS_TEST_FAIL=1|1|^(upstream packetstream|ps-fetch|docker buildx build .*packetstream)
the resolve fails|SIM_PS_BUILD_RC=1|1|^(ps-fetch|docker buildx build .*packetstream)
a held release is green and builds nothing|SIM_PS_BUILD_RC=3|0|^(ps-fetch|docker buildx build .*packetstream)
the fetch fails|SIM_PS_FETCH_FAIL=1|1|^docker buildx build .*packetstream
the amd64 build fails|SIM_BUILD_FAIL=packetstream:smoke|1|
the arm64 build fails|SIM_BUILD_FAIL=packetstream:smoke-arm64|1|
the smoke test fails|SIM_SMOKE_FAIL=packetstream:smoke|1|
the arm64 image is one byte over max-unpacked|SIM_PS_BYTES=$((ps_cap + 1))|1|
EOF2
reset
case_name="024-AC-005 an arm64 image of exactly max-unpacked bytes passes"
SIM_PS_BYTES=$ps_cap
ps_build
[[ $NP_PS == 1 ]] || bad "passed=$NP_PS, want 1: $(<"$W/log")"

# --- publish -------------------------------------------------------------------------------------------------
reset
case_name="024-AC-009 publish: packetstream only"
ps_build
run_publish
ps_publish_ran 0
published "$ps" "$psver" "$d_ps"
moved_current "$ps" "$d_ps"
count "imagetools create .*-t $ps:sha-$short "
[[ " ${CALLS[0]-} " == *" --annotation index:org.opencontainers.image.version=$psver "* ]] || bad "no version annotation: ${CALLS[0]-}"
want_count 1 "^docker tag $id_ps_amd $ps:sha-$short-amd64\$" "amd64 pushed by the verified ID"
want_count 1 "^docker tag $id_ps_arm $ps:sha-$short-arm64\$" "arm64 pushed by the verified ID"
want_count 2 '^docker push ' "pushes"
want_count 0 ':latest( |@|$)' "a latest tag"
[[ $REC_PS == "$ps_rec" ]] || bad "packetstream-digest is '$REC_PS', want '$ps_rec'"
[[ $(<"$W/summary") == *"$d_ps"* ]] || bad "the step summary lacks the manifest digest"
[[ $wf_text == *"name: packetstream-digest"* ]] || bad "no upload of the artifact packetstream-digest"

case_name="024-AC-047 publish resolves itself, before the login, and reads the binary of both images"
want_count 1 '^upstream packetstream publish$' "one resolve in publish"
order=""
while IFS= read -r l; do
	case $l in
	"upstream packetstream publish") order+="resolve " ;;
	"docker cp "*) order+="cp " ;;
	login) order+="login " ;;
	"docker push "*) order+="push " ;;
	esac
done <"$W/calls"
[[ $order == "resolve "*"login push "* && $order != *"login "*resolve* ]] || bad "order was: $order"
[[ $order != *"push "*"cp "* ]] || bad "a binary is read after a push: $order"
want_count 2 '^docker cp [^ ]+:/usr/local/bin/psclient ' "the binary of both images"

# all eight combinations of the three build jobs
for combo in tailscale honeygain packetstream "tailscale honeygain" "tailscale packetstream" "honeygain packetstream" \
	"tailscale honeygain packetstream"; do
	reset
	case_name="024-AC-009 publish with: $combo"
	ps_build "$combo"
	run_publish
	ps_publish_ran 0
	for row in "tailscale $repo $ver $d_list" "honeygain $hg $hgver $d_hg" "packetstream $ps $psver $d_ps"; do
		read -r n r v d <<<"$row"
		if [[ " $combo " == *" $n "* ]]; then published "$r" "$v" "$d"; else untouched "$r" "not built"; fi
	done
	[[ " $combo " == *" packetstream "* ]] || want_count 0 '^upstream packetstream publish$' "a resolve for an image that was not built"
done
reset
case_name="024-AC-009 nothing selected: publish does not run"
SIM_IMAGES=""
build_jobs
run_publish
((PUB_RAN == 0)) || bad "publish ran with nothing built"

for row in "the smoke test fails:SIM_SMOKE_FAIL=packetstream:smoke" "the release is held:SIM_PS_BUILD_RC=3"; do
	reset
	case_name="024-AC-010 build-packetstream: ${row%%:*}: the others publish, publish does not resolve"
	eval "${row#*:}"
	ps_build "packetstream tailscale"
	run_publish
	ps_publish_ran 0
	ps_held_back "not built"
	want_count 0 '^upstream packetstream publish$' "a resolve although nothing passed"
done

reset
case_name="024-AC-010 build-packetstream died before any output: the others publish"
SIM_IMAGES=tailscale
run_job build .
NP_HG=0 NP_PS=""
run_publish
ps_publish_ran 0
ps_held_back "no output"
want_count 0 '^upstream packetstream' "a resolve"

# --- publish trusts only itself (AC-047) ---------------------------------------------------------------------
# name | settings for publish
while IFS='|' read -r row set; do
	reset
	case_name="024-AC-047 $row: nothing of packetstream is published, tailscale is, publish is red"
	ps_build "packetstream tailscale"
	eval "$set"
	run_publish
	ps_publish_ran 1
	ps_held_back "$row"
done <<'EOF2'
the amd64 binary is not the released one|SIM_PS_BIN=amd64
the arm64 binary is not the released one|SIM_PS_BIN=arm64
the amd64 binary cannot be copied out|SIM_PS_CP_FAIL=amd64
the arm64 binary cannot be copied out|SIM_PS_CP_FAIL=arm64
the amd64 image runs as root|SIM_PS_CFG=amd64:user
the arm64 image runs as root|SIM_PS_CFG=arm64:user
the amd64 entrypoint differs|SIM_PS_CFG=amd64:entrypoint
the arm64 entrypoint differs|SIM_PS_CFG=arm64:entrypoint
the arm64 image has a Cmd|SIM_PS_CFG=arm64:cmd
the arm64 image lacks PS_IS_DOCKER|SIM_PS_CFG=arm64:env-missing
the amd64 image has another GOMEMLIMIT|SIM_PS_CFG=amd64:env-changed
the arm64 image has one variable more|SIM_PS_CFG=arm64:env-extra
the amd64 version label differs|SIM_PS_CFG=amd64:version-label
the arm64 upstream label differs|SIM_PS_CFG=arm64:upstream-label
upstream moved between the jobs|SIM_PS_MOVED=1
the resolve fails in publish|SIM_PS_PUB_RC=1
the amd64 image ID differs|SIM_WRONG_ID=packetstream:smoke
the arm64 image ID differs|SIM_WRONG_ID=packetstream:smoke-arm64
the artifact download fails|SIM_DOWNLOAD_FAIL=images-packetstream
EOF2

reset
case_name="024-AC-047 the release is held by the time publish resolves: skipped, green"
ps_build "packetstream tailscale"
SIM_PS_PUB_RC=3
run_publish
ps_publish_ran 0
ps_held_back "held"

for arch in amd64 arm64; do
	reset
	case_name="024-AC-010 the $arch push fails: no packetstream manifest, current unmoved"
	ps_build "packetstream tailscale"
	SIM_PUSH_FAIL="*packetstream*-$arch"
	run_publish
	ps_publish_ran 1
	want_count 0 "imagetools create .*$ps[:@]" "a packetstream manifest or tag"
	[[ -z $REC_PS ]] || bad "a digest record was written: $REC_PS"
	published "$repo" "$ver" "$d_list"
	moved_current "$repo" "$d_list"
done

reset
case_name="024-AC-047 the tags of the artifact are ignored"
ps_build
printf 'packetstream=9.9.9\npacketstream=latest\npacketstream=evil\n' >"$W/art/images-packetstream/tags.txt"
run_publish
ps_publish_ran 0
want_count 0 "$ps:(9\.9\.9|latest|evil)( |@|\$)" "a tag only the artifact names"
published "$ps" "$psver" "$d_ps"
moved_current "$ps" "$d_ps"

# a hostile build job adds another image to its own artifact
for row in "images packetstream tailscale" "images-honeygain packetstream honeygain" \
	"images-packetstream tailscale packetstream" "images-packetstream honeygain packetstream"; do
	reset
	read -r art planted built_one <<<"$row"
	case_name="024-AC-047 the $art artifact claims $planted, which its job did not build"
	ps_build "$built_one"
	poison "$art" "$planted"
	run_publish
	((PUB_RAN)) || bad "publish did not run"
	want_count 0 "$id_other" "the planted image ID is used"
	want_count 0 ':evil( |@|$)' "the planted tag is used"
	untouched "docker.io/sudtanj/$planted" "planted"
done

# --- current never goes back (invariant 8) -------------------------------------------------------------------
# sequence of current | its version | moves (y or n); this build is sequence 3, version 2.5.2
while IFS='|' read -r seq v moves; do
	reset
	case_name="024-INV-8 current at sequence '$seq' version $v: $([[ $moves == y ]] && echo moves || echo stays)"
	ps_build
	SIM_PS_CUR=$seq SIM_PS_CUR_VER=$v
	run_publish
	ps_publish_ran 0
	want_count 1 "imagetools create .*-t $ps:$psver " "the version tag goes out either way"
	if [[ $moves == y ]]; then
		moved_current "$ps" "$d_ps"
	else
		want_count 0 "imagetools create .*-t $ps:current " "current over a newer release"
		[[ $(<"$W/summary")$(<"$W/log") == *current*skipped* ]] || bad "nothing says current was skipped"
	fi
done <<'EOF2'
|2.5.2|y
3|2.5.2|y
2|2.5.0|y
4|2.5.2|n
10|2.5.2|n
999999999|2.5.2|n
2|2.5.3|n
EOF2

for row in "cannot be read:SIM_PS_CUR=1 SIM_PS_CUR_FAIL=1" "has no label:SIM_PS_CUR=1 SIM_PS_CUR_LABEL=none" \
	"has a command in PS_SEQUENCE:SIM_PS_CUR=1 SIM_PS_CUR_LABEL='PS_VERSION=2.5.2 PS_SEQUENCE=a[\$(log pwned)] PS_TRUST_GENERATION=1'"; do
	reset
	case_name="024-INV-8 current ${row%%:*}: it stays, publish is red"
	ps_build
	eval "${row#*:}"
	run_publish
	ps_publish_ran 1
	want_count 0 "imagetools create .*-t $ps:current " "current"
	want_count 0 '^pwned' "the label was executed"
done
packetstream_review_cases
}
