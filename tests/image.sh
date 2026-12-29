#!/usr/bin/bash
# Checks the runner image's Dockerfile and .github/dependabot.yml (specs/002-vm-gh-runner, ACs 015 and
# 029, invariant I12). Three text rules on the Dockerfile (both FROM lines pinned by digest, the runner
# tarball ADD pinned by --checksum, the final USER numeric and not 0), the one line the CI helper reads
# (ARG RUNNER_VERSION), and the Dependabot file. Everything else about the image (tree, files, hooks,
# read-only layout, sizes) is proven by the image workflow's smoke step, not by text. The entrypoint's
# refusal paths (unknown mode, invalid token or repository on stdin) are run here because they exit
# before any change.
# ponytail: line-based reading with continuation lines joined; a form it cannot read fails closed.
set -uo pipefail
cd "${0%/*}/.." || exit 1

dockerfile=docker-images/gh-runner/Dockerfile
entrypoint=docker-images/gh-runner/entrypoint.sh
dependabot=.github/dependabot.yml

declare -a msgs=()
add() { msgs+=("FAIL $1: [$2] $3"); }

hex64='[0-9a-f]{64}'
re_from_pin="@sha256:$hex64([[:space:]]|\$)"
re_checksum="--checksum=sha256:$hex64([[:space:]]|\$)"
re_user_ok='^[1-9][0-9]*(:[0-9]+)?$'
re_version='^ARG[[:space:]]+RUNNER_VERSION=([0-9]+(\.[0-9]+)+)[[:space:]]*$'

# logical_lines TEXT: prints the instructions of a Dockerfile, one per line, continuation lines joined
# and comments dropped.
logical_lines() {
	local line cur="" t
	while IFS= read -r line || [[ -n $line ]]; do
		line=${line%$'\r'}
		t=${line#"${line%%[![:space:]]*}"}
		[[ $t == '#'* && -z $cur ]] && continue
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

# check_dockerfile NAME TEXT: appends one message per broken rule (AC-015, I12).
check_dockerfile() {
	local name=$1 text=$2 line n_from=0 n_add=0 last_user="" has_user=0 versions=0 u
	while IFS= read -r line; do
		if [[ $line =~ ^[Ff][Rr][Oo][Mm][[:space:]] ]]; then
			((n_from++))
			[[ $line =~ $re_from_pin ]] || add "$name" from "FROM line $n_from is not pinned by @sha256: and 64 lowercase hex digits"
		fi
		if [[ $line =~ ^[Aa][Dd][Dd][[:space:]] && $line == *http* ]]; then
			((n_add++))
			[[ $line =~ $re_checksum ]] || add "$name" add "the tarball ADD needs --checksum=sha256:<64 hex>"
		fi
		if [[ $line =~ ^[Uu][Ss][Ee][Rr][[:space:]]+(.*)$ ]]; then
			has_user=1
			last_user=${BASH_REMATCH[1]}
			last_user=${last_user%"${last_user##*[![:space:]]}"}
		fi
		if [[ $line =~ ^[Aa][Rr][Gg][[:space:]]+RUNNER_VERSION= ]]; then
			((versions++))
			[[ $line =~ $re_version ]] || add "$name" runner-version "ARG RUNNER_VERSION must be digits and dots only; the CI helper reads it"
		fi
	done < <(logical_lines "$text")
	((n_from == 2)) || add "$name" from-count "the Dockerfile needs exactly two FROM lines (fetch stage and final stage), found $n_from"
	((n_add >= 1)) || add "$name" add "no ADD of the runner tarball found"
	((n_add <= 1)) || add "$name" add "more than one downloading ADD; pin each one and keep a single tarball"
	((versions == 1)) || add "$name" runner-version "need exactly one ARG RUNNER_VERSION= line, found $versions"
	if ((!has_user)); then
		add "$name" user "no USER line"
	else
		u=$last_user
		[[ $u =~ $re_user_ok ]] || add "$name" user "the final USER must be numeric and not 0, got '$u'"
	fi
}

# check_dependabot NAME TEXT: two update entries, github-actions at / and docker at /docker-images/gh-runner,
# each with a schedule interval (AC-029). The base digest still moves by hand with the runner version;
# the docker entry only proposes the base image.
check_dependabot() {
	local name=$1 text=$2 line t entry="" version_ok=0 e eco dir n_actions=0 n_docker=0
	local -a entries=()
	local re_dir='director(y|ies):[[:space:]]*(\[[[:space:]]*)?["'\'']?(/[A-Za-z0-9/._*-]*)'
	while IFS= read -r line || [[ -n $line ]]; do
		line=${line%$'\r'}
		t=${line#"${line%%[![:space:]]*}"}
		[[ -z $t || $t == '#'* ]] && continue
		[[ $t =~ ^version:[[:space:]]*2[[:space:]]*(#.*)?$ ]] && version_ok=1
		if [[ $t == '- '* ]]; then
			[[ -n $entry ]] && entries+=("$entry")
			entry=$t
		elif [[ -n $entry && $line == [[:space:]]* ]]; then
			entry+=" $t"
		elif [[ $t != version:* && $t != updates:* ]]; then
			add "$name" yaml "a line this check cannot read: $t"
		fi
	done <<<"$text"
	[[ -n $entry ]] && entries+=("$entry")
	((version_ok)) || add "$name" version "needs version: 2"
	((${#entries[@]} == 2)) || add "$name" ecosystems "need exactly two update entries (github-actions and docker), found ${#entries[@]}"
	for e in "${entries[@]}"; do
		eco="" dir=""
		[[ $e =~ package-ecosystem:[[:space:]]*[\"\']?([A-Za-z-]+) ]] && eco=${BASH_REMATCH[1]}
		[[ $e =~ $re_dir ]] && dir=${BASH_REMATCH[3]}
		case $eco in
		github-actions)
			((n_actions++))
			[[ $dir == / ]] || add "$name" directory "the github-actions entry must name directory: /"
			;;
		docker)
			((n_docker++))
			[[ $dir == /docker-images/gh-runner || $dir == "/docker-images/*" ]] || add "$name" directory "the docker entry must name directory: /docker-images/gh-runner or directories: ['/docker-images/*']"
			;;
		*) add "$name" ecosystems "ecosystem '$eco' is not allowed; only github-actions and docker for the runner image" ;;
		esac
		[[ $e == *interval:* ]] || add "$name" schedule "the entry needs a schedule interval"
	done
	((n_actions == 1 && n_docker == 1)) || add "$name" ecosystems "need one github-actions and one docker entry, found $n_actions and $n_docker"
}

# --- run on the real files ------------------------------------------------------------------------

if [[ -f $dockerfile ]]; then
	check_dockerfile "$dockerfile" "$(<"$dockerfile")"
else
	add "$dockerfile" missing "the Dockerfile does not exist yet (plan S2, task T009)"
fi
if [[ -f $dependabot ]]; then
	check_dependabot "$dependabot" "$(<"$dependabot")"
else
	add "$dependabot" missing "the Dependabot file does not exist yet (plan S3, task T011)"
fi

# The entrypoint exits 2 before any change on an unknown mode and on a value that fails its class.
# The test never passes a value that could be a real token and checks that the invalid value is not echoed.
run_entry() { # args...; stdin from the variable entry_in
	entry_out=$(PATH=/nonexistent "$BASH" "$entrypoint" "$@" 2>&1 <<<"$entry_in")
	entry_rc=$?
}
if [[ -f $entrypoint ]]; then
	"$BASH" -n "$entrypoint" 2>/dev/null || add "$entrypoint" syntax "bash -n rejects the entrypoint"
	entry_in=""
	run_entry bogus
	((entry_rc == 2)) || add "$entrypoint" mode "an unknown mode must exit 2, got $entry_rc"
	run_entry register-extra
	((entry_rc == 2)) || add "$entrypoint" mode "a mode that only starts like register must exit 2, got $entry_rc"
	entry_in=$'NOT A TOKEN QQQ\nexample-owner/example-runner-repo'
	run_entry register
	((entry_rc == 2)) || add "$entrypoint" register "register with an invalid token must exit 2, got $entry_rc"
	[[ $entry_out != *QQQ* && $entry_out != *'NOT A TOKEN'* ]] || add "$entrypoint" register "the invalid token was echoed"
	entry_in=$'FAKEREGTOKEN0123456789\nexample-owner/QQQ bad name'
	run_entry register
	((entry_rc == 2)) || add "$entrypoint" register "register with an invalid repository must exit 2, got $entry_rc"
	[[ $entry_out != *QQQ* ]] || add "$entrypoint" register "the invalid repository was echoed"
	entry_in=$'FAKEREGTOKEN0123456789\nexample-owner/../QQQ'
	run_entry register
	((entry_rc == 2)) || add "$entrypoint" register "register with a .. repository segment must exit 2, got $entry_rc"
	entry_in=""
	run_entry register
	((entry_rc == 2)) || add "$entrypoint" register "register with an empty stdin must exit 2, got $entry_rc"
else
	add "$entrypoint" missing "the entrypoint does not exist yet (plan S2, task T009)"
fi


# clean.sh and job-completed.sh run against scratch paths and a fake process tree. They need rm, df
# and mkdir, which dilu-runner lacks, so this runs only where those exist; the image smoke step covers
# the rest (and the kill against a real process).
if [[ -f docker-images/gh-runner/clean.sh ]] && command -v rm >/dev/null && command -v df >/dev/null && command -v mkdir >/dev/null; then
	cl=${TMPDIR:-/tmp}
	[[ -d $cl && -w $cl ]] || cl=$PWD
	export cl=$cl/image-clean.$$
	mkdir -p "$cl/work/job1" "$cl/work/_tool" "$cl/work/_actions" "$cl/work/_other" "$cl/work/_temp" "$cl/tmp" "$cl/proc"
	: >"$cl/work/job1/f" && : >"$cl/work/.hidden" && : >"$cl/tmp/t" && : >"$cl/work/_actions/a"
	mkdir -p "$cl/work/_home/go/pkg" && : >"$cl/work/_home/go/pkg/mod" && chmod -R a-w "$cl/work/_home/go"
	export GH_CLEAN_WORK=$cl/work GH_CLEAN_TMP=$cl/tmp
	"$BASH" docker-images/gh-runner/clean.sh start || add clean.sh run "clean.sh start failed on a scratch tree"
	[[ -d $cl/work/job1 && -d $cl/work/_actions && -e $cl/work/_actions/a && -d $cl/work/_temp && -e $cl/work/.hidden ]] ||
		add clean.sh start "start mode removed the workspace, _actions or _temp"
	[[ ! -e $cl/work/_tool ]] || add clean.sh start "start mode left _tool"
	[[ ! -e $cl/tmp/t && -d $cl/work/_home && -z $(ls -A "$cl/work/_home") ]] || add clean.sh start "start mode did not empty /tmp and _home (a read-only tree included)"
	mkdir -p "$cl/work/_tool" "$cl/outside" && chmod 500 "$cl/outside" && ln -s "$cl/outside" "$cl/work/link"
	"$BASH" docker-images/gh-runner/clean.sh || add clean.sh run "clean.sh failed on a scratch tree"
	[[ ! -e $cl/work/job1 && ! -e $cl/work/.hidden && ! -e $cl/work/_tool && ! -e $cl/work/_actions && ! -e $cl/work/_other ]] ||
		add clean.sh wipe "the workspace or an underscore directory survived the completed wipe"
	[[ -d $cl/work/_temp && -d $cl/work/_home ]] || add clean.sh wipe "_temp was removed or _home was not recreated"
	[[ ! -L $cl/work/link && $(stat -c %a "$cl/outside") == 500 ]] || add clean.sh symlink "a symlink was followed by the chmod or left behind"
	if ((UID != 0)); then
		mkdir -p "$cl/work/job2" && chmod a-w "$cl/work"
		rc=0
		err=$("$BASH" docker-images/gh-runner/clean.sh 2>&1 >/dev/null) || rc=$?
		chmod u+w "$cl/work"
		((rc == 2)) && [[ $err == *'clean: cannot remove'* ]] || add clean.sh failure "a removal failure must be logged and exit 2 (rc $rc, stderr: $err)"
		"$BASH" docker-images/gh-runner/clean.sh >/dev/null 2>&1
	fi

	# reap.sh and the hooks, against a fake process tree. The stub kill removes a process on -9, unless
	# STUB_KEEP is set (it survives), and makes a new process appear on every -STOP when STUB_SPAWN is set.
	fake() { # pid name ppid uid
		mkdir -p "$cl/proc/$1"
		printf 'Name:\t%s\nPPid:\t%s\nUid:\t%s\t%s\n' "$2" "$3" "$4" "$4" >"$cl/proc/$1/status"
	}
	reset_proc() { rm -rf "$cl/proc" "$cl/kills" && mkdir -p "$cl/proc"; }
	kill() {
		printf '%s\n' "$*" >>"$cl/kills"
		if [[ $1 == -STOP && -n ${STUB_SPAWN:-} ]]; then
			mkdir -p "$cl/proc/$(($2 + 1))"
			printf 'Name:\tx\nPPid:\t1\nUid:\t%s\t%s\n' "$UID" "$UID" >"$cl/proc/$(($2 + 1))/status"
		fi
		[[ $1 == -9 && -z ${STUB_KEEP:-} ]] && rm -rf "$cl/proc/$2"
		return 0
	}
	export -f kill
	export GH_PROC_DIR=$cl/proc

	reset_proc
	fake 900001 x 1 "$UID" && fake 900002 x 1 "$((UID + 1))"
	"$BASH" docker-images/gh-runner/hooks/job-completed.sh || add job-completed.sh exit "the hook must exit 0"
	[[ $(<"$cl/kills") == $'-STOP 900001\n-9 900001' ]] || add job-completed.sh kill "want only the stray process of this uid stopped, then killed, got: $(<"$cl/kills")"

	reset_proc
	fake 800010 hook 800011 "$UID" && fake 800011 Runner.Listener 1 "$UID" && fake 900001 x 1 "$UID"
	rc=0
	STUB_KEEP=1 GH_REAP_SELF=800010 "$BASH" docker-images/gh-runner/reap.sh kill-listener 2>/dev/null || rc=$?
	((rc != 0)) || add reap.sh survivor "a process that survives the kill must make reap.sh fail"
	[[ $(<"$cl/kills") == *'-9 800011'* ]] || add reap.sh survivor "kill-listener did not kill the listener: $(<"$cl/kills")"
	[[ $(<"$cl/kills") != *'-9 800010'* ]] || add reap.sh survivor "the hook itself was killed"
	rm -f "$cl/kills"
	STUB_KEEP=1 GH_REAP_SELF=800010 "$BASH" docker-images/gh-runner/hooks/job-completed.sh 2>/dev/null || add job-completed.sh exit "the hook must still exit 0 when reap.sh fails"
	STUB_KEEP=1 GH_REAP_SELF=800010 "$BASH" docker-images/gh-runner/reap.sh 2>/dev/null
	[[ $? != 0 ]] || add reap.sh survivor "without kill-listener it must still fail"

	reset_proc
	fake 900001 x 1 "$UID"
	rc=0
	err=$(STUB_SPAWN=1 STUB_KEEP=1 "$BASH" docker-images/gh-runner/reap.sh 2>&1 >/dev/null) || rc=$?
	((rc != 0)) && [[ $err == *'still appearing after 10 passes'* ]] || add reap.sh passes "a process that keeps respawning must fail reap.sh after 10 passes (rc $rc: $err)"
	[[ $(grep -c -F -- '-STOP' "$cl/kills") -le 12 ]] || add reap.sh passes "reap.sh did not stop after 10 passes"

	reset_proc
	rc=0
	"$BASH" docker-images/gh-runner/reap.sh 2>/dev/null || rc=$?
	((rc != 0)) || add reap.sh scan "an empty process list must fail closed"
	unset GH_PROC_DIR
	unset -f kill
	unset GH_CLEAN_WORK GH_CLEAN_TMP
	rm -rf "$cl"
fi

# --- reap.sh, clean.sh and the hooks with builtins and stubs only -----------------------------------------
# dilu-runner has no rm, mkdir, df, chmod, cp or ls, so the block above is skipped there. This one runs
# everywhere: the fake process and work trees are committed under tests/fixtures/gh-runner (dilu-runner
# cannot create directories), the status files are written with redirections, and rm, chmod, mkdir, df
# and kill are exported stubs that log their argv to $BL_LOG ("a process is gone" means its fake status
# file is emptied). It proves which paths each mode wipes, the exit codes, the fail-closed paths and
# the hooks' wiring. Real deletion, real kills and the read-only trees are proven by smoke.sh.
fx=$PWD/tests/fixtures/gh-runner
if [[ ! -d $fx/proc || ! -d $fx/work || ! -d $fx/hooks-copy ]]; then
	add "$fx" fixtures "the builtin-only fixtures are missing"
elif [[ -f docker-images/gh-runner/reap.sh && -f docker-images/gh-runner/clean.sh ]]; then
	px=$fx/proc
	wk=$fx/work
	hc=$fx/hooks-copy
	bl_dir=${TMPDIR:-/tmp}
	[[ -d $bl_dir && -w $bl_dir ]] || bl_dir=$PWD
	export BL_LOG=$bl_dir/image-builtin.$$
	: >"$BL_LOG"

	bl_set() { # pid name ppid uid [state]
		printf 'Name:\t%s\nState:\t%s\nPPid:\t%s\nUid:\t%s\t%s\n' "$2" "${5:-S (sleeping)}" "$3" "$4" "$4" >"$px/$1/status"
	}
	bl_reset() {
		local d
		for d in "$px"/[0-9]*; do : >"$d/status"; done
		: >"$BL_LOG"
	}
	bl_run() { # script args...: sets bl_rc, bl_err (stderr only) and bl_calls
		: >"$BL_LOG"
		bl_rc=0
		bl_err=$("$BASH" "$@" 2>&1 >/dev/null) || bl_rc=$?
		bl_calls=$(<"$BL_LOG")
	}
	bl_tree() { # the listener, its hook and one stray
		bl_reset
		bl_set 800010 hook 800011 "$UID"
		bl_set 800011 Runner.Listener 1 "$UID"
		bl_set 900001 x 1 "$UID"
	}
	bl_count() { # needle: lines of bl_calls containing it
		local n=0 l
		while IFS= read -r l; do [[ $l == *"$1"* ]] && ((n++)); done <<<"$bl_calls"
		echo "$n"
	}
	kill() {
		printf 'kill %s\n' "$*" >>"$BL_LOG"
		if [[ $1 == -STOP && -n ${STUB_SPAWN:-} && -d $GH_PROC_DIR/$(($2 + 1)) ]]; then
			printf 'Name:\tx\nPPid:\t1\nUid:\t%s\t%s\n' "$UID" "$UID" >"$GH_PROC_DIR/$(($2 + 1))/status"
		fi
		[[ $1 == -9 && -z ${STUB_KEEP:-} ]] && : >"$GH_PROC_DIR/$2/status"
		return 0
	}
	rm() { printf 'rm %s\n' "$*" >>"$BL_LOG"; [[ -z ${STUB_RM_FAIL:-} ]]; }
	chmod() { printf 'chmod %s\n' "$*" >>"$BL_LOG"; [[ -z ${STUB_CHMOD_FAIL:-} ]]; }
	mkdir() { printf 'mkdir %s\n' "$*" >>"$BL_LOG"; [[ -z ${STUB_MKDIR_FAIL:-} ]]; }
	df() {
		printf 'df %s\n' "$*" >>"$BL_LOG"
		printf 'Filesystem 1024-blocks Used Available Capacity Mounted\nx 9 9 %s 1%% /\n' "${STUB_AVAIL:-9000000}"
	}
	export -f kill rm chmod mkdir df
	export GH_PROC_DIR=$px GH_CLEAN_WORK=$wk GH_CLEAN_TMP=$fx/tmpd

	# reap.sh (AC-019, AC-027: strays are killed, and failure is closed)
	bl_reset
	bl_set 900001 x 1 "$UID"
	bl_set 900002 x 1 "$((UID + 1))"
	bl_set 900003 x 1 "$UID" "Z (zombie)"
	bl_run docker-images/gh-runner/reap.sh
	((bl_rc == 0)) || add reap.sh builtin "a stray of this uid must be reaped with exit 0, got $bl_rc: $bl_err"
	[[ $bl_calls == $'kill -STOP 900001\nkill -9 900001' ]] ||
		add reap.sh builtin "want only the live stray of this uid stopped then killed (not another uid, not a zombie), got: $bl_calls"

	bl_reset
	bl_run docker-images/gh-runner/reap.sh
	((bl_rc == 0)) && [[ -z $bl_calls ]] || add reap.sh builtin "no process of this uid: want exit 0 and no kill, got $bl_rc and: $bl_calls"

	bl_reset
	bl_set 800010 hook 800011 "$UID"
	bl_set 800011 Runner.Listener 1 "$UID"
	bl_set 900001 x 1 "$UID"
	GH_REAP_SELF=800010 bl_run docker-images/gh-runner/reap.sh
	((bl_rc == 0)) && [[ $bl_calls == $'kill -STOP 900001\nkill -9 900001' ]] ||
		add reap.sh builtin "the hook and the listener (its ancestors) must be kept, got $bl_rc and: $bl_calls"

	bl_tree
	STUB_KEEP=1 GH_REAP_SELF=800010 bl_run docker-images/gh-runner/reap.sh kill-listener
	((bl_rc == 1)) && [[ $bl_err == *'processes survived the kill: 900001'* ]] ||
		add reap.sh builtin "a survivor must fail with exit 1 naming it, got $bl_rc: $bl_err"
	[[ $bl_calls == *'kill -9 800011'* && $bl_calls != *'kill -9 800010'* ]] ||
		add reap.sh builtin "kill-listener must kill the listener and never the hook: $bl_calls"
	bl_tree
	STUB_KEEP=1 GH_REAP_SELF=800010 bl_run docker-images/gh-runner/reap.sh
	((bl_rc == 1)) && [[ $bl_calls != *'kill -9 800011'* ]] ||
		add reap.sh builtin "without kill-listener a survivor must fail and leave the listener alone, got $bl_rc: $bl_calls"
	bl_tree
	STUB_KEEP=1 GH_REAP_SELF=800010 bl_run docker-images/gh-runner/reap.sh bogus-arg
	((bl_rc == 1)) && [[ $bl_calls != *'kill -9 800011'* ]] || add reap.sh builtin "an unknown argument must not kill the listener"

	bl_reset
	bl_set 900101 x 1 "$UID"
	STUB_SPAWN=1 STUB_KEEP=1 bl_run docker-images/gh-runner/reap.sh
	((bl_rc == 1)) && [[ $bl_err == *'still appearing after 10 passes'* ]] ||
		add reap.sh builtin "a process that respawns forever must fail reap.sh after 10 passes, got $bl_rc: $bl_err"
	(($(bl_count 'kill -STOP') <= 11)) && [[ $bl_calls != *'kill -9'* ]] ||
		add reap.sh builtin "reap.sh must stop freezing after 10 passes and kill nothing when it gives up: $bl_calls"
	bl_reset
	bl_set 900101 x 1 "$UID"
	STUB_SPAWN=1 bl_run docker-images/gh-runner/reap.sh
	((bl_rc == 1)) || add reap.sh builtin "respawn: a chain longer than 10 passes must fail even when the kill works, got $bl_rc"

	GH_PROC_DIR=$fx/proc-empty bl_run docker-images/gh-runner/reap.sh
	((bl_rc == 1)) && [[ $bl_err == *'cannot list'* ]] || add reap.sh builtin "a process list with no pid must fail closed, got $bl_rc: $bl_err"
	GH_PROC_DIR=$fx/no-such-dir bl_run docker-images/gh-runner/reap.sh
	((bl_rc == 1)) || add reap.sh builtin "a missing process directory must fail closed, got $bl_rc"

	# clean.sh (AC-019: which paths each mode wipes, the exit codes, the logged failures)
	w=$wk
	bl_run docker-images/gh-runner/clean.sh start
	want="chmod -R u+rwX -- $w/_tool"$'\n'"rm -rf -- $w/_tool"$'\n'"chmod -R u+rwX -- $fx/tmpd/t"$'\n'"rm -rf -- $fx/tmpd/t"
	want+=$'\n'"chmod -R u+rwX -- $w/_home"$'\n'"rm -rf -- $w/_home"$'\n'"mkdir -p -m 700 $w/_home"$'\n'"df -Pk $w"
	((bl_rc == 0)) && [[ $bl_calls == "$want" ]] ||
		add clean.sh builtin "start mode must wipe only _tool, /tmp contents and _home, then check space (rc $bl_rc), got: $bl_calls"
	STUB_AVAIL=1000 bl_run docker-images/gh-runner/clean.sh start
	((bl_rc == 1)) && [[ $bl_err == *'disk low'* ]] || add clean.sh builtin "start mode under 2 GiB free must exit 1 with 'disk low', got $bl_rc: $bl_err"
	STUB_AVAIL=2097151 bl_run docker-images/gh-runner/clean.sh start
	((bl_rc == 1)) || add clean.sh builtin "start mode one KiB under 2 GiB must fail, got $bl_rc"
	STUB_AVAIL=2097152 bl_run docker-images/gh-runner/clean.sh start
	((bl_rc == 0)) || add clean.sh builtin "start mode with exactly 2 GiB free must pass, got $bl_rc"

	bl_run docker-images/gh-runner/clean.sh
	((bl_rc == 0)) || add clean.sh builtin "the full wipe must exit 0 when every removal works, got $bl_rc: $bl_err"
	for e in job1 _tool _actions _other .hidden link; do
		[[ $bl_calls == *"rm -rf -- $w/$e"* ]] || add clean.sh builtin "the full wipe did not remove $w/$e: $bl_calls"
	done
	[[ $bl_calls != *"-- $w/_temp"* ]] || add clean.sh builtin "the full wipe touched _temp"
	[[ $bl_calls == *"rm -rf -- $fx/tmpd/t"* && $bl_calls == *"mkdir -p -m 700 $w/_home"* ]] ||
		add clean.sh builtin "the full wipe must empty /tmp and recreate _home 0700"
	[[ $bl_calls != *"chmod -R u+rwX -- $w/link"* && $bl_calls == *"chmod -R u+rwX -- $w/job1"* ]] ||
		add clean.sh builtin "chmod must skip a symlink (never follow it) and cover a real directory"
	[[ $bl_calls != *'df '* ]] || add clean.sh builtin "the full wipe must not check disk space"

	STUB_RM_FAIL=1 bl_run docker-images/gh-runner/clean.sh
	((bl_rc == 2)) && [[ $bl_err == *"clean: cannot remove $w/job1"* ]] || add clean.sh builtin "a failed removal must be logged and exit 2, got $bl_rc: $bl_err"
	[[ $bl_calls == *"mkdir -p -m 700 $w/_home"* ]] || add clean.sh builtin "a failed removal must not stop the rest of the wipe"
	STUB_CHMOD_FAIL=1 bl_run docker-images/gh-runner/clean.sh
	((bl_rc == 2)) && [[ $bl_err == *"clean: chmod failed under $w/job1"* && $bl_calls == *"rm -rf -- $w/job1"* ]] ||
		add clean.sh builtin "a failed chmod must be logged, exit 2 and still try the removal, got $bl_rc: $bl_err"
	STUB_MKDIR_FAIL=1 bl_run docker-images/gh-runner/clean.sh
	((bl_rc == 2)) || add clean.sh builtin "a failed _home mkdir must exit 2, got $bl_rc"
	STUB_RM_FAIL=1 STUB_AVAIL=1000 bl_run docker-images/gh-runner/clean.sh start
	((bl_rc == 1)) || add clean.sh builtin "start mode with a removal failure and low disk reports the disk (exit 1), got $bl_rc"
	GH_CLEAN_WORK=relative/path bl_run docker-images/gh-runner/clean.sh
	((bl_rc == 1)) && [[ -z $bl_calls ]] || add clean.sh builtin "a relative work path must exit 1 before any removal, got $bl_rc: $bl_calls"
	GH_CLEAN_TMP=tmp bl_run docker-images/gh-runner/clean.sh
	((bl_rc == 1)) && [[ -z $bl_calls ]] || add clean.sh builtin "a relative tmp path must exit 1 before any removal, got $bl_rc: $bl_calls"

	# the hooks, run from copies whose shebangs name this bash (a copy needs the exec bit, which the
	# committed placeholders carry, and dilu-runner has no /bin/bash).
	bl_install() { # src dst
		local s
		s=$(<"$1")
		printf '#!%s\n%s\n' "$BASH" "${s#*$'\n'}" >"$2"
	}
	bl_install docker-images/gh-runner/reap.sh "$hc/reap.sh"
	bl_install docker-images/gh-runner/clean.sh "$hc/clean.sh"
	bl_install docker-images/gh-runner/hooks/job-started.sh "$hc/hooks/job-started.sh"
	bl_install docker-images/gh-runner/hooks/job-completed.sh "$hc/hooks/job-completed.sh"
	printf '#!%s\nprobe() { return "${STUB_PROBE_RC:-0}"; }\n' "$BASH" >"$hc/probe.sh"

	bl_reset
	bl_set 900001 x 1 "$UID"
	bl_run "$hc/hooks/job-completed.sh"
	((bl_rc == 0)) && [[ $bl_calls == *'kill -9 900001'* && $bl_calls == *"rm -rf -- $w/job1"* ]] ||
		add job-completed.sh builtin "the hook must reap the stray, then wipe the workspace, exit 0 (rc $bl_rc): $bl_calls"
	[[ ${bl_calls%%kill -9*} != *'rm -rf'* ]] || add job-completed.sh builtin "the wipe ran before the reap"

	bl_reset
	bl_set 800010 hook 800011 "$UID"
	bl_set 800011 Runner.Listener 1 "$UID"
	bl_set 900001 x 1 "$UID"
	STUB_KEEP=1 GH_REAP_SELF=800010 bl_run "$hc/hooks/job-completed.sh"
	((bl_rc == 0)) && [[ $bl_calls == *'kill -9 800011'* && $bl_calls == *"rm -rf -- $w/job1"* ]] ||
		add job-completed.sh builtin "an unreapable stray must kill the listener, still wipe, and the hook must exit 0 (rc $bl_rc): $bl_calls"
	STUB_KEEP=1 STUB_RM_FAIL=1 GH_REAP_SELF=800010 bl_run "$hc/hooks/job-completed.sh"
	((bl_rc == 0)) || add job-completed.sh builtin "the hook must exit 0 even when the reap and the wipe both fail, got $bl_rc"

	bl_reset
	bl_set 900001 x 1 "$UID"
	bl_run "$hc/hooks/job-started.sh"
	((bl_rc == 0)) && [[ $bl_calls == *'kill -9 900001'* && $bl_calls == *"rm -rf -- $w/_tool"* && $bl_calls == *"df -Pk"* ]] ||
		add job-started.sh builtin "the happy path must reap, wipe _tool and HOME, check space and exit 0 (rc $bl_rc): $bl_calls"
	[[ $bl_calls != *"-- $w/job1"* && $bl_calls != *"-- $w/_actions"* && $bl_calls != *"-- $w/_temp"* ]] ||
		add job-started.sh builtin "job-started removed the job's workspace, actions or _temp: $bl_calls"
	STUB_PROBE_RC=1 bl_run "$hc/hooks/job-started.sh"
	((bl_rc == 1)) && [[ -z $bl_calls ]] || add job-started.sh builtin "a failed probe must fail the job before any kill or removal, got $bl_rc: $bl_calls"
	bl_reset
	bl_set 800010 hook 800011 "$UID"
	bl_set 800011 Runner.Listener 1 "$UID"
	bl_set 900001 x 1 "$UID"
	STUB_KEEP=1 GH_REAP_SELF=800010 bl_run "$hc/hooks/job-started.sh"
	((bl_rc == 1)) && [[ $bl_calls != *'rm -rf'* && $bl_calls != *'kill -9 800011'* ]] ||
		add job-started.sh builtin "a stray that cannot be killed must fail the job, before any wipe, without killing the listener (rc $bl_rc): $bl_calls"
	bl_reset
	STUB_RM_FAIL=1 bl_run "$hc/hooks/job-started.sh"
	((bl_rc == 0)) && [[ $bl_err == *'clean: cannot remove'* ]] || add job-started.sh builtin "a removal failure is logged and must not fail the job, got $bl_rc: $bl_err"
	STUB_AVAIL=1000 bl_run "$hc/hooks/job-started.sh"
	((bl_rc == 1)) || add job-started.sh builtin "low disk must fail the job, got $bl_rc"

	# probe.sh (AC-010): getent, sleep and timeout are stubs, the connect result is the stub's status.
	probe_run() { # sets probe_rc, probe_calls; STUB_DNS_AFTER = failures before getent answers
		: >"$BL_LOG"
		probe_rc=0
		(
			. docker-images/gh-runner/probe.sh
			n=0
			getent() { ((++n > ${STUB_DNS_AFTER:-0})); }
			sleep() { printf 'sleep\n' >>"$BL_LOG"; }
			timeout() { printf 'connect %s\n' "$4" >>"$BL_LOG"; return "${STUB_CONNECT_RC:-1}"; }
			probe 2>>"$BL_LOG"
		) || probe_rc=$?
		probe_calls=$(<"$BL_LOG")
		bl_calls=$probe_calls
	}
	probe_run
	((probe_rc == 0)) && [[ $probe_calls == *169.254.169.254* && $probe_calls == *fd20:ce::254* ]] ||
		add probe.sh builtin "all targets refused must pass and check both the IPv4 and the IPv6 metadata address (rc $probe_rc): $probe_calls"
	STUB_CONNECT_RC=0 probe_run
	((probe_rc == 1)) || add probe.sh builtin "a metadata connect that succeeds must fail the probe, got $probe_rc"
	[[ $probe_calls == *'probe failed: metadata4 0'* ]] || add probe.sh builtin "a connect that succeeds must be named: $probe_calls"
	STUB_CONNECT_RC=124 probe_run
	((probe_rc == 1)) || add probe.sh builtin "a hanging connect (timeout) must fail the probe, got $probe_rc"
	[[ $probe_calls == *'probe failed: metadata4 124'* && $probe_calls != *'failed: metadata4 124'*169.254* ]] ||
		add probe.sh builtin "a hang must be named, without the address: $probe_calls"
	STUB_DNS_AFTER=2 probe_run
	((probe_rc == 0 && $(bl_count sleep) == 2)) || add probe.sh builtin "DNS answering on the third try must pass after two sleeps (rc $probe_rc, $(bl_count sleep) sleeps)"
	STUB_DNS_AFTER=1000 probe_run
	((probe_rc == 1 && $(bl_count sleep) == 30)) || add probe.sh builtin "no egress must fail after exactly 30 one-second tries (rc $probe_rc, $(bl_count sleep) sleeps)"
	[[ $probe_calls != *connect* ]] || add probe.sh builtin "no connect may be tried before egress is up: $probe_calls"
	[[ $probe_calls == *'probe failed: dns'* ]] || add probe.sh builtin "a DNS failure must be named: $probe_calls"

	# put the committed placeholders back so a local run leaves the tree clean
	ph=$'#!/bin/bash\n# placeholder: tests/image.sh writes the real script here at run time, because dilu-runner has no cp\nexit 99'
	for e in reap.sh clean.sh probe.sh hooks/job-started.sh hooks/job-completed.sh; do printf '%s\n' "$ph" >"$hc/$e"; done
	bl_reset
	unset -f kill rm chmod mkdir df bl_set bl_reset bl_tree bl_run bl_count bl_install probe_run
	unset GH_PROC_DIR GH_CLEAN_WORK GH_CLEAN_TMP BL_LOG
	[[ -d $bl_dir ]] && command -v rm >/dev/null && rm -f "$bl_dir/image-builtin.$$"
fi
if ((${#msgs[@]})); then
	printf '%s\n' "${msgs[@]}"
	real_fail=1
else
	real_fail=0
fi

# --- self-test: fixtures for every rule ---------------------------------------------------------------

st_fail=0
st() {
	echo "FAIL self-test: $1"
	st_fail=1
}
d1=$(printf 'a%.0s' {1..64})
d2=$(printf 'b%.0s' {1..64})
d3=$(printf '3%.0s' {1..64})

IFS= read -r -d '' good_df <<EOF
# syntax=docker/dockerfile:1
FROM debian:bookworm-slim@sha256:$d1 AS fetch
ARG RUNNER_VERSION=2.339.1
ADD --checksum=sha256:$d3 https://example.test/runner-linux-x64-\${RUNNER_VERSION}.tar.gz /runner.tgz
RUN tar -xzf /runner.tgz -C /runner

FROM debian:bookworm-slim@sha256:$d1
RUN apt-get install -y --no-install-recommends ca-certificates git
COPY --from=fetch /runner /home/runner
USER 10001
WORKDIR /home/runner
ENTRYPOINT ["/opt/gh-runner/entrypoint.sh"]
EOF
good_df=${good_df%$'\n'}

df_ok() {
	msgs=()
	check_dockerfile fixture "$2"
	((${#msgs[@]})) && st "$1 should pass but got: ${msgs[*]}"
}
df_bad() { # name tag old new
	local t=${good_df/"$3"/"$4"}
	if [[ $t == "$good_df" ]]; then
		st "$1: mutation did not change the fixture (bad test)"
		return
	fi
	msgs=()
	check_dockerfile fixture "$t"
	[[ "${msgs[*]:-}" == *"[$2]"* ]] || st "$1 should fail with [$2], got: ${msgs[*]:-nothing}"
}

# AC-015, I12
df_ok "good Dockerfile" "$good_df"
df_ok "good Dockerfile, CRLF" "${good_df//$'\n'/$'\r\n'}"
df_ok "good Dockerfile, lowercase from" "${good_df//FROM/from}"
df_ok "FROM with a platform flag" "${good_df/'FROM debian:bookworm-slim@sha256:'$d1' AS fetch'/'FROM --platform=linux/amd64 debian:bookworm-slim@sha256:'$d1' AS fetch'}"
df_ok "ADD on several lines" "${good_df/'ADD --checksum=sha256:'$d3' https://example.test/runner-linux-x64-${RUNNER_VERSION}.tar.gz /runner.tgz'/$'ADD \\\n  --checksum=sha256:'$d3$' \\\n  https://example.test/runner-linux-x64-${RUNNER_VERSION}.tar.gz /runner.tgz'}"
df_ok "USER with a group" "${good_df/'USER 10001'/'USER 10001:10001'}"
df_ok "a comment that says USER 0 is ignored" "${good_df/'WORKDIR /home/runner'/$'# USER 0 would be wrong\nWORKDIR /home/runner'}"
df_ok "a USER 0 in the fetch stage before the final USER" "${good_df/'RUN tar -xzf'/$'USER 0\nRUN tar -xzf'}"

df_bad "first FROM by tag" from "FROM debian:bookworm-slim@sha256:$d1 AS fetch" "FROM debian:bookworm-slim AS fetch"
df_bad "final FROM by tag" from "FROM debian:bookworm-slim@sha256:$d1
RUN apt-get" "FROM debian:bookworm-slim
RUN apt-get"
df_bad "FROM latest" from "debian:bookworm-slim@sha256:$d1 AS fetch" "debian:latest AS fetch"
df_bad "digest 63 hex digits" from "@sha256:$d1 AS fetch" "@sha256:${d1:0:63} AS fetch"
df_bad "digest 65 hex digits" from "@sha256:$d1 AS fetch" "@sha256:${d1}a AS fetch"
df_bad "digest with uppercase" from "@sha256:$d1 AS fetch" "@sha256:${d1^^} AS fetch"
df_bad "digest not hex" from "@sha256:$d1 AS fetch" "@sha256:${d1:0:63}g AS fetch"
df_bad "digest placeholder" from "@sha256:$d1 AS fetch" "@sha256:PENDING AS fetch"
df_bad "sha1 instead of sha256" from "@sha256:$d1 AS fetch" "@sha1:${d1:0:40} AS fetch"
df_bad "third FROM" from-count "USER 10001" "FROM scratch
USER 10001"
df_bad "single FROM" from-count "FROM debian:bookworm-slim@sha256:$d1 AS fetch" "# no fetch stage"
df_bad "ADD without checksum" add "--checksum=sha256:$d3 " ""
df_bad "ADD checksum md5" add "--checksum=sha256:$d3" "--checksum=md5:${d3:0:32}"
df_bad "ADD checksum 63 hex digits" add "--checksum=sha256:$d3" "--checksum=sha256:${d3:0:63}"
df_bad "ADD checksum uppercase" add "--checksum=sha256:$d3" "--checksum=sha256:${d3//3/A}"
df_bad "ADD checksum flag spelled differently" add "--checksum=sha256:$d3" "--chksum=sha256:$d3"
df_bad "tarball fetched by RUN curl instead of ADD" add "ADD --checksum=sha256:$d3 https://example.test/runner-linux-x64-\${RUNNER_VERSION}.tar.gz /runner.tgz" "RUN curl -o /runner.tgz https://example.test/runner.tgz"
df_bad "second downloading ADD without a pin" add "RUN tar -xzf /runner.tgz -C /runner" "ADD https://example.test/x.tgz /x.tgz
RUN tar -xzf /runner.tgz -C /runner"
df_bad "no USER" user "USER 10001
" ""
df_bad "USER 0" user "USER 10001" "USER 0"
df_bad "USER 00" user "USER 10001" "USER 00"
df_bad "USER root" user "USER 10001" "USER root"
df_bad "USER runner by name" user "USER 10001" "USER runner"
df_bad "USER 0:0" user "USER 10001" "USER 0:0"
df_bad "USER from a variable" user "USER 10001" 'USER $UID'
df_bad "last USER is root after a numeric one" user "WORKDIR /home/runner" "USER root
WORKDIR /home/runner"
df_bad "version with a suffix" runner-version "RUNNER_VERSION=2.339.1" "RUNNER_VERSION=2.339.1-rc1"
df_bad "version as latest" runner-version "RUNNER_VERSION=2.339.1" "RUNNER_VERSION=latest"
df_bad "version with a command" runner-version "RUNNER_VERSION=2.339.1" 'RUNNER_VERSION=$(x)'
df_bad "version missing" runner-version "ARG RUNNER_VERSION=2.339.1
" ""
df_bad "version twice" runner-version "ARG RUNNER_VERSION=2.339.1" "ARG RUNNER_VERSION=2.339.1
ARG RUNNER_VERSION=2.340.0"

# Property: a digest corrupted at any position with a non-lowercase-hex character is caught.
RANDOM=13
breakers=(Z g A F - _ .)
for ((i = 0; i < 60; i++)); do
	pos=$((RANDOM % 64))
	broken=${d1:0:pos}${breakers[RANDOM % ${#breakers[@]}]}${d1:pos+1}
	t=${good_df/"@sha256:$d1 AS fetch"/"@sha256:$broken AS fetch"}
	msgs=()
	check_dockerfile fixture "$t"
	[[ "${msgs[*]:-}" == *"[from]"* ]] || st "corrupted digest at position $pos passed"
done

# --- Dependabot fixtures -------------------------------------------------------------------------------
IFS= read -r -d '' good_db <<'EOT'
version: 2
updates:
  - {package-ecosystem: github-actions, directory: /, schedule: {interval: weekly}}
  - {package-ecosystem: docker, directory: /docker-images/gh-runner, schedule: {interval: weekly}}
EOT
good_db=${good_db%$'\n'}
IFS= read -r -d '' block_db <<'EOT'
version: 2
updates:
  - package-ecosystem: "github-actions"
    directory: "/"
    schedule:
      interval: weekly
  - package-ecosystem: "docker"
    directory: "/docker-images/gh-runner"
    schedule:
      interval: weekly
EOT
block_db=${block_db%$'\n'}

db_ok() {
	msgs=()
	check_dependabot fixture "$2"
	((${#msgs[@]})) && st "$1 should pass but got: ${msgs[*]}"
}
db_bad() { # name tag text
	msgs=()
	check_dependabot fixture "$3"
	[[ "${msgs[*]:-}" == *"[$2]"* ]] || st "$1 should fail with [$2], got: ${msgs[*]:-nothing}"
}
# AC-029
db_ok "good flow-style file" "$good_db"
db_ok "good block-style file" "$block_db"
db_ok "good file with comments and CRLF" "${good_db//$'\n'/$'\r\n'}"$'\r\n# bumps action pins and the base image'
db_bad "empty file" version ""
db_bad "no version line" version "${good_db#version: 2$'\n'}"
db_bad "version 1" version "${good_db/version: 2/version: 1}"
db_bad "github-actions entry missing" ecosystems "${good_db/github-actions/docker}"
db_bad "docker entry missing" ecosystems "${good_db/'package-ecosystem: docker, directory: /docker-images/gh-runner'/'package-ecosystem: github-actions, directory: /'}"
db_bad "a third ecosystem" ecosystems "$good_db"$'\n  - {package-ecosystem: pip, directory: /, schedule: {interval: weekly}}'
db_bad "github-actions twice" ecosystems "$good_db"$'\n'"  - {package-ecosystem: github-actions, directory: /, schedule: {interval: daily}}"
db_bad "no update entry" ecosystems "version: 2"$'\nupdates:'
db_bad "pip ecosystem" ecosystems "${good_db/github-actions/pip}"
db_bad "github-actions directory not root" directory "${good_db/directory: \/,/directory: /.github,}"
db_bad "docker directory missing" directory "${good_db/directory: \/docker-images\/gh-runner, /}"
db_bad "docker directory is /" directory "${block_db/'"/docker-images/gh-runner"'/'"/"'}"
db_bad "no schedule interval" schedule "${good_db/'/docker-images/gh-runner, schedule: {interval: weekly}'/'/docker-images/gh-runner'}"
db_bad "unreadable top-level key" yaml "$good_db"$'\nregistries:'

# --- the entrypoint harness catches a script that does not refuse ---------------------------------------
tmp_ep=${TMPDIR:-/tmp}
[[ -d $tmp_ep && -w $tmp_ep ]] || tmp_ep=$PWD
ep_copy=$tmp_ep/image-test.$$.sh
printf '%s\n' '#!/bin/bash' 'echo "registered $1"' 'exit 0' >"$ep_copy"
entrypoint_saved=$entrypoint
entrypoint=$ep_copy
entry_in=""
run_entry bogus
((entry_rc == 0)) || st "the harness cannot see a script that accepts bogus"
entrypoint=$entrypoint_saved
command -v rm >/dev/null && rm -f "$ep_copy"

fail=$real_fail
((st_fail)) && fail=1
((fail)) || echo "ok image: Dockerfile pins, Dependabot file and entrypoint refusals passed"
exit "$fail"
