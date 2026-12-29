#!/bin/bash
# Smoke test of the built runner image, run by the image workflow before anything is published:
#   smoke.sh <image>
# Every container runs with --network none and, where the runner runs, the production layout: read-only
# root, tmpfs for /tmp and _diag, a work tmpfs for HOME, the state volume mounted read-only. It proves
# the tree and its permissions, the fail-closed run mode, the refusal paths, registration with the
# production capability set (twice with a fake listener, once failing, once real), and both hooks against a
# fake workspace and a stray process.
set -euo pipefail
img=${1:?usage: smoke.sh <image>}
# A Dependabot base-image bump may need these ceilings raised.
max_unpacked=$((651 * 1000 * 1000))
max_packed=$((225 * 1000 * 1000))
tmp=$(mktemp -d)
state_vol=gh-smoke-state-$$
reg_vol=gh-smoke-reg-$$
work_vol=gh-smoke-work-$$
cleanup() {
	docker volume rm -f "$state_vol" "$reg_vol" "$work_vol" >/dev/null 2>&1 || true
	rm -rf "$tmp"
}
trap cleanup EXIT
run=(docker run --rm --network none)
layout=(--read-only --tmpfs /tmp --tmpfs /home/runner/_diag:uid=10001 --tmpfs /home/runner/_work:uid=10001
	-e HOME=/home/runner/_work/_home)
layout_ro=(--read-only --tmpfs /tmp --tmpfs /home/runner/_diag:uid=10001 -e HOME=/home/runner/_work/_home)
fail() { echo "smoke: $*" >&2; exit 1; }

# Setuid files, searched as root so that no directory is unreadable and a find error cannot hide a hit.
suid=$("${run[@]}" --user 0 --entrypoint find "$img" / -xdev -perm /6000 -type f) || fail "find for setuid files failed"
[[ -z $suid ]] || fail "setuid files remain: $suid"

# A fake registration in a volume: the listener reads its credential files even for --version.
docker volume create "$state_vol" >/dev/null
"${run[@]}" --user 0 -v "$state_vol:/state" --entrypoint bash "$img" -c '
	printf "{}" >/state/.runner
	printf "{\"scheme\":\"OAuth\",\"data\":{}}" >/state/.credentials
	printf "{}" >/state/.credentials_rsaparams
	for f in .runner .credentials .credentials_rsaparams; do chown 10001:10001 /state/$f; chmod 0400 /state/$f; done
' || fail "fake state volume"

"${run[@]}" "${layout[@]}" -v "$state_vol:/state:ro" --entrypoint bash "$img" -c '
	set -e
	[[ $(id -u) == 10001 ]] || { echo "not uid 10001"; exit 1; }
	{ ! command -v sudo && ! command -v docker; } >/dev/null || { echo "sudo or docker present"; exit 1; }
	[[ ! -e /home/runner/.env && ! -e /home/runner/.path ]] || { echo ".env or .path present"; exit 1; }
	for f in .runner .credentials .credentials_rsaparams; do
		[[ -L /home/runner/$f && $(readlink /home/runner/$f) == /state/$f ]] || { echo "symlink $f missing"; exit 1; }
	done
	writable=$(find /home/runner /opt/gh-runner -xdev -writable -not -path "/home/runner/_work*" -not -path "/home/runner/_diag*") || { echo "find failed"; exit 1; }
	[[ -z $writable ]] || { echo "install tree writable: $writable"; exit 1; }
	[[ ! -w /home/runner && ! -w /home/runner/externals ]] || { echo "/home/runner or externals writable"; exit 1; }
	/home/runner/bin/Runner.Listener --version
	git --version
' || fail "tree, files and the listener under the read-only layout"

rc=0
"${run[@]}" "$img" run >/dev/null 2>&1 || rc=$?
((rc == 1)) || fail "run mode must fail closed with exit 1 and no egress, got $rc"
rc=0
out=$(printf 'QQQ QQQ\nQQQ\n' | "${run[@]}" -i "$img" register 2>&1) || rc=$?
((rc == 2)) || fail "register with a bad token must exit 2, got $rc"
[[ $out != *QQQ* ]] || fail "register echoed the bad token"
rc=0
"${run[@]}" "$img" bogus >/dev/null 2>&1 || rc=$?
((rc == 2)) || fail "an unknown mode must exit 2, got $rc"

# Run mode start-up wipes the work volume: stale actions (with their .completed marker), tools and a
# workspace planted before a restart are gone, _temp stays and _home is back. The probe and the listener
# are stubbed; everything else is the entrypoint of the image.
docker volume create "$work_vol" >/dev/null
printf 'probe() { return 0; }\n' >"$tmp/probe.sh"
printf '#!/bin/bash\n[[ $1 == run ]]\n' >"$tmp/listener"
chmod 755 "$tmp/probe.sh" "$tmp/listener"
"${run[@]}" -v "$work_vol:/home/runner/_work" --entrypoint bash "$img" -c '
	w=/home/runner/_work
	mkdir -p $w/_actions/x/y $w/_tool/x $w/job1 $w/_temp $w/_home
	: >$w/_actions/x/y/z.completed
	: >$w/job1/file
' || fail "planting the stale work volume"
"${run[@]}" "${layout_ro[@]}" -v "$work_vol:/home/runner/_work" -v "$state_vol:/state:ro" \
	-v "$tmp/probe.sh:/opt/gh-runner/probe.sh:ro" -v "$tmp/listener:/home/runner/bin/Runner.Listener:ro" "$img" run ||
	fail "run mode start-up with a stubbed probe and listener"
"${run[@]}" -v "$work_vol:/home/runner/_work" --entrypoint bash "$img" -c '
	w=/home/runner/_work
	[[ ! -e $w/_actions && ! -e $w/_tool && ! -e $w/job1 ]] || { echo "stale actions, tools or workspace survived the start-up wipe"; exit 1; }
	[[ -d $w/_temp && -d $w/_home ]] || { echo "_temp or _home missing after the start-up wipe"; exit 1; }
' || fail "start-up wipe"

# Registration as production runs it: root with only CAP_CHOWN, twice into the same volume.
printf '#!/bin/bash\nfor f in .runner .credentials .credentials_rsaparams; do printf "{}" >"$f"; done\n' >"$tmp/listener"
reg=("${run[@]}" -i --user 0 -e RUNNER_ALLOW_RUNASROOT=1 --cap-drop ALL --cap-add CHOWN --security-opt no-new-privileges
	--memory 256m --pids-limit 128)
input='FAKEREGTOKEN0123456789\nexample-owner/example-repo\n'
docker volume create "$reg_vol" >/dev/null
for n in 1 2; do
	printf "$input" |
		"${reg[@]}" -v "$reg_vol:/state" -v "$tmp/listener:/home/runner/bin/Runner.Listener:ro" "$img" register >/dev/null ||
		fail "registration run $n"
	"${run[@]}" -v "$reg_vol:/state:ro" --entrypoint bash "$img" -c '
		for f in .runner .credentials .credentials_rsaparams; do
			[[ $(stat -c "%a %u" /state/$f) == "400 10001" ]] || { echo "$f is not 0400 owned by 10001"; exit 1; }
		done
		[[ $(ls -A /state | wc -l) == 3 ]] || { echo "unexpected files in /state"; exit 1; }
	' || fail "registration run $n left wrong files"
done

# The real listener starts under those limits and, with no network, fails naming the host it could not reach.
rc=0
out=$(printf "$input" | "${reg[@]}" "$img" register 2>&1) || rc=$?
((rc == 1)) && [[ $out == *api.github.com* ]] || fail "real registration without network gave $rc: $out"

# A failure shows the listener's message without the token, the repository, URLs or opaque strings.
printf '#!/bin/bash\necho "cause: $ACTIONS_RUNNER_INPUT_TOKEN $ACTIONS_RUNNER_INPUT_URL"\necho "at https://x.example/y id QQQQQQQQQQQQQQQQQQQQ" >&2\nexit 1\n' >"$tmp/listener"
rc=0
out=$(printf "$input" | "${reg[@]}" -v "$tmp/listener:/home/runner/bin/Runner.Listener:ro" "$img" register 2>&1) || rc=$?
((rc == 1)) && [[ $out == *cause:* ]] || fail "a failed registration must exit 1 and show the cause, got $rc: $out"
[[ $out != *FAKEREGTOKEN* && $out != *example-owner* && $out != *https:* && $out != *QQQQ* ]] || fail "registration diagnostics leaked: $out"

"${run[@]}" --tmpfs /home/runner/_work:uid=10001,size=3g --entrypoint bash "$img" -c '
	w=/home/runner/_work
	mkdir -p $w/job1 $w/_tool/x $w/_actions/y $w/_other $w/_temp $w/_home/go/pkg
	: >$w/job1/file
	: >$w/_home/go/pkg/mod
	chmod -R a-w $w/_home/go
	# job-started leaves the job'\''s own workspace and actions alone, empties HOME (read-only tree included)
	/opt/gh-runner/clean.sh start
	[[ -d $w/job1 && -d $w/_actions/y && -d $w/_temp ]] || { echo "clean start removed the workspace, _actions or _temp"; exit 1; }
	[[ ! -e $w/_tool ]] || { echo "clean start left _tool"; exit 1; }
	[[ -d $w/_home && -z $(ls -A $w/_home) ]] || { echo "clean start did not empty _home"; exit 1; }
	# a process that respawns its child, and one stray
	bash -c "while :; do sleep 300; done" &
	loop=$!
	sleep 300 &
	pid=$!
	/opt/gh-runner/hooks/job-completed.sh
	rc=0
	wait $pid || rc=$?
	((rc == 137)) || { echo "stray process survived (wait gave $rc)"; exit 1; }
	rc=0
	wait $loop || rc=$?
	((rc == 137)) || { echo "respawning process survived (wait gave $rc)"; exit 1; }
	[[ ! -e $w/job1 && ! -e $w/_actions && ! -e $w/_tool && ! -e $w/_other ]] || { echo "job-completed left the workspace or an underscore directory"; exit 1; }
	[[ -d $w/_temp ]] || { echo "job-completed removed _temp"; exit 1; }
	# job-started fails closed without egress, before it touches anything
	mkdir -p $w/_actions/y $w/job2
	rc=0
	/opt/gh-runner/hooks/job-started.sh 2>/dev/null || rc=$?
	((rc == 1)) || { echo "job-started must fail closed without egress, got $rc"; exit 1; }
	[[ -d $w/_actions/y && -d $w/job2 ]] || { echo "job-started removed the job'\''s actions or workspace"; exit 1; }
' || fail "hooks"

unpacked=$(docker image inspect --format '{{.Size}}' "$img")
packed=$(docker save "$img" | gzip -c | wc -c)
echo "smoke: unpacked $unpacked bytes, compressed about $packed bytes"
((unpacked <= max_unpacked)) || fail "unpacked size over $max_unpacked"
((packed <= max_packed)) || fail "compressed size over $max_packed"
