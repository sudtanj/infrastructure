#!/bin/bash
# Smoke test of the built runner image, run by the image workflow before anything is published:
#   smoke.sh <image>
# Every container runs with --network none. It proves the tree, the read-only layout, the fail-closed
# run mode, the refusal paths and both hooks against a fake workspace and a stray process.
set -euo pipefail
img=${1:?usage: smoke.sh <image>}
max_unpacked=$((700 * 1000 * 1000))
max_packed=$((260 * 1000 * 1000))
run=(docker run --rm --network none)
fail() { echo "smoke: $*" >&2; exit 1; }

"${run[@]}" --entrypoint bash "$img" -c '
	[[ $(id -u) == 10001 ]] || { echo "not uid 10001"; exit 1; }
	{ ! command -v sudo && ! command -v docker; } >/dev/null || { echo "sudo or docker present"; exit 1; }
	[[ -z $(find / -xdev -perm /6000 -type f) ]] || { echo "setuid files remain"; exit 1; }
	[[ ! -w /home/runner/bin ]] || { echo "install tree writable"; exit 1; }
	[[ ! -e /home/runner/.env && ! -e /home/runner/.path ]] || { echo ".env or .path present"; exit 1; }
	for f in .runner .credentials .credentials_rsaparams; do
		[[ -L /home/runner/$f && $(readlink /home/runner/$f) == /state/$f ]] || { echo "symlink $f missing"; exit 1; }
	done
	/home/runner/bin/Runner.Listener --version
	/home/runner/config.sh --help >/dev/null
	git --version
' || fail "tree and files"

"${run[@]}" --read-only --tmpfs /tmp --tmpfs /home/runner/_diag:uid=10001 --tmpfs /home/runner/_work:uid=10001 \
	-e HOME=/home/runner/_work/_home --entrypoint /home/runner/bin/Runner.Listener "$img" --version ||
	fail "listener under the read-only layout"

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

"${run[@]}" --tmpfs /home/runner/_work:uid=10001 --entrypoint bash "$img" -c '
	w=/home/runner/_work
	mkdir -p $w/job1 $w/_tool/x $w/_actions/y $w/_home
	: >$w/job1/file
	: >$w/_home/cache
	sleep 300 &
	pid=$!
	/opt/gh-runner/clean.sh
	[[ ! -e $w/job1 ]] || { echo "workspace survived"; exit 1; }
	[[ -d $w/_tool/x && -d $w/_actions/y ]] || { echo "_tool or _actions removed"; exit 1; }
	[[ -d $w/_home && -z $(ls -A $w/_home) ]] || { echo "_home not emptied"; exit 1; }
	kill -0 $pid
	/opt/gh-runner/hooks/job-completed.sh
	rc=0
	wait $pid || rc=$?
	((rc == 137)) || { echo "stray process survived (wait gave $rc)"; exit 1; }
' || fail "hooks"

unpacked=$(docker image inspect --format '{{.Size}}' "$img")
packed=$(docker save "$img" | gzip -c | wc -c)
echo "smoke: unpacked $unpacked bytes, compressed about $packed bytes"
((unpacked <= max_unpacked)) || fail "unpacked size over $max_unpacked"
((packed <= max_packed)) || fail "compressed size over $max_packed"
