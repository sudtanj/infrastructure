#!/usr/bin/bash
# Checks scripts/vm/setup.sh (the script CI streams to the VM) and, once it exists, the vm-setup
# job's command text in .github/workflows/ci.yml. Plan: specs/001-ci-vm-iap, ACs 006, 007, 008,
# 014, 017. The script is never executed here (it needs root, flock and /run); the only parse
# is `bash -n` on truncated copies, which proves a dropped stream runs nothing.
# ponytail: text checks on a line-based reading of both files; the truncation check is a real parse.
# The job checks run only when a job named vm-setup exists (the workflow job is a later change);
# until then they run on fixtures only.
set -uo pipefail
shopt -s nullglob
cd "${0%/*}/.." || exit 1

script=scripts/vm/setup.sh
workflow=.github/workflows/ci.yml
max_bytes=65536

declare -a msgs=()
add() { msgs+=("FAIL $1: [$2] $3"); }

# trim TEXT: sets REPLY to TEXT without surrounding whitespace (no subshell, so it stays fast).
trim() {
	REPLY=${1#"${1%%[![:space:]]*}"}
	REPLY=${REPLY%"${REPLY##*[![:space:]]}"}
}

# byte_len TEXT: size in bytes, not characters.
byte_len() {
	local LC_ALL=C
	printf '%s' "${#1}"
}

# size_ok BYTES: the script must stay under 64 KB (one argument on the VM caps near 128 KB).
size_ok() { (($1 < max_bytes)); }

# parses_clean TEXT: true when bash accepts TEXT as a complete script.
parses_clean() { printf '%s' "$1" | "$BASH" -n >/dev/null 2>&1; }

re_xtrace='(^|[[:space:];&|(])(set[[:space:]]+-[A-Za-z]*x|set[[:space:]]+[-+]o[[:space:]]+xtrace|bash[[:space:]]+-[A-Za-z]*x)'
re_env='(^|[[:space:];&|(]|\$\()(env|printenv)([[:space:];|&)]|$)'
re_envdump='(^|[[:space:];&|(])((export|declare|typeset)[[:space:]]+-[A-Za-z]*[px]([[:space:];|&]|$)|compgen[[:space:]]+-[ev]|set[[:space:]]*$)'
re_stdin='(/dev/stdin|(^|[[:space:];&|(]|\$\()cat[[:space:]]*($|[;|&)])|<&0)'
re_network='(^|[[:space:];&|(]|\$\()(curl|wget|apt|apt-get|dnf|yum|pip|pip3|npm|ssh|scp|nc|gcloud|bws)([[:space:];|&)]|$)|https?://'

# check_script NAME TEXT: appends one message per broken rule.
check_script() {
	local name=$1 text=$2 i j t start=-1 end=-1 last=-1 nmain=0
	local -a L=() code=()
	mapfile -t L <<<"$text"
	local n=${#L[@]}

	for ((i = 0; i < n; i++)); do
		if [[ ${L[i]} == 'main() {' ]]; then
			((nmain++))
			((start < 0)) && start=$i
		fi
		trim "${L[i]}"
		[[ -n $REPLY ]] && last=$i
	done
	if ((nmain != 1)); then
		add "$name" wrapper "need exactly one line 'main() {', found $nmain"
		return
	fi
	for ((i = start + 1; i < n; i++)); do
		if [[ ${L[i]} == '}' ]]; then
			end=$i
			break
		fi
	done
	if ((end < 0)); then
		add "$name" wrapper "main() has no closing brace at column 0"
		return
	fi
	if ((last < 0)) || [[ ${L[last]} != 'main "$@"' ]]; then
		add "$name" wrapper 'the last line must be: main "$@"'
	fi

	# top level: comments, blanks, main() and the final call only
	for ((i = 0; i < n; i++)); do
		((i >= start && i <= end)) && continue
		trim "${L[i]}"
		t=$REPLY
		[[ -z $t || $t == '#'* ]] && continue
		((i == last)) && [[ ${L[i]} == 'main "$@"' ]] && continue
		add "$name:$((i + 1))" top-level "only comments, main() { ... } and a final main \"\$@\" may sit outside main"
	done

	# code lines inside main, with their file line numbers
	local -a num=()
	for ((i = start + 1; i < end; i++)); do
		trim "${L[i]}"
		t=$REPLY
		[[ -z $t || $t == '#'* ]] && continue
		code+=("$t")
		num+=($((i + 1)))
	done
	local cn=${#code[@]}
	if ((cn == 0)); then
		add "$name" wrapper "main is empty"
		return
	fi

	# say() definition span
	local say_from=-1 say_to=-1
	for ((i = 0; i < cn; i++)); do
		if [[ ${code[i]} =~ ^(function[[:space:]]+)?say[[:space:]]*\(\) ]]; then
			say_from=$i
			if [[ ${code[i]} == *'}'* ]]; then
				say_to=$i
			else
				for ((j = i + 1; j < cn; j++)); do
					if [[ ${code[j]} == '}' ]]; then
						say_to=$j
						break
					fi
				done
			fi
			break
		fi
	done

	# lock: first statement(s) before the fd 3 line
	local l_exec3=-1 l_set=-1 l_start=-1 l_trap=-1 prefix=""
	for ((i = 0; i < cn; i++)); do
		if ((l_exec3 < 0)) && [[ ${code[i]} == *'exec 3>'* ]]; then l_exec3=$i; fi
		if ((l_set < 0)) && [[ ${code[i]} =~ ^set[[:space:]]+-[Eeu]*e[Eeu]*u[Eeu]*o[[:space:]]+pipefail([[:space:]]|$) ]]; then l_set=$i; fi
		if ((l_trap < 0)) && [[ ${code[i]} == trap*ERR* ]]; then l_trap=$i; fi
		if ((l_start < 0)) && [[ ${code[i]} =~ ^say[[:space:]]+[\"\']?start[\"\']?$ ]]; then l_start=$i; fi
	done
	if ((l_exec3 < 0)); then
		add "$name" fd3 'missing: exec 3>&1 >>/var/log/vm-setup.log 2>&1'
	else
		if [[ ${code[l_exec3]} != *'exec 3>&1 >>/var/log/vm-setup.log 2>&1'* ]]; then
			add "$name:${num[l_exec3]}" fd3 'fd 3 line must be: exec 3>&1 >>/var/log/vm-setup.log 2>&1'
		fi
		for ((i = 0; i < l_exec3; i++)); do prefix+="${code[i]} "; done
		first=0
		if [[ ${code[0]} == "umask 077" ]]; then
			first=1
		else
			add "$name:${num[0]}" umask "the first line of main must be umask 077 (log and marker are not world-readable)"
		fi
		if [[ ${code[first]} != 'exec 9>'* && ${code[first]} != 'flock -n 9'* ]]; then
			add "$name:${num[first]}" lock "the first statement of main (after umask 077) must take the lock (exec 9>/run/vm-setup.lock; flock -n 9)"
		fi
		if [[ $prefix != *'exec 9>'* || $prefix != *'flock -n 9'* || $prefix != *'exit 75'* ]]; then
			add "$name" lock "before the fd 3 line: exec 9>FILE, flock -n 9 and exit 75 are all required"
		elif [[ ${prefix%%'flock -n 9'*} != *'exec 9>'* ]]; then
			add "$name" lock "exec 9>FILE must come before flock -n 9"
		fi
		if [[ $prefix != *'vm-setup: busy'* ]]; then
			add "$name" lock "the lock failure must print: vm-setup: busy"
		fi
	fi
	if ((l_set < 0)); then
		add "$name" set-e "missing: set -euo pipefail"
	elif ((l_exec3 >= 0 && l_set < l_exec3)); then
		add "$name:${num[l_set]}" set-e "set -euo pipefail belongs after the fd 3 line"
	fi
	if ((l_trap < 0)); then
		add "$name" err-trap "missing: trap ... ERR"
	elif [[ $text != *failed* || $text != *LINENO* ]]; then
		add "$name" err-trap "the ERR trap must report: vm-setup: failed <step> line <n>"
	fi
	if ((l_start < 0)); then
		add "$name" say-start "missing: say start"
	elif ((l_set >= 0 && l_start < l_set)) || ((l_trap >= 0 && l_start < l_trap)); then
		add "$name:${num[l_start]}" say-start "say start must come after set -euo pipefail and the ERR trap"
	fi
	if [[ ${code[cn - 1]} != 'say ok' ]]; then
		add "$name:${num[cn - 1]}" say-ok "the last statement of main must be: say ok"
	fi
	if ((say_from < 0)); then
		add "$name" say "missing the say() helper"
	elif [[ ${code[say_from]} != *'vm-setup:'* && ${code[say_to]} != *'vm-setup:'* && ${code[say_from + 1]:-} != *'vm-setup:'* ]]; then
		add "$name:${num[say_from]}" say "say() must prefix every line with 'vm-setup: '"
	fi
	if [[ $text != *unchanged* || $text != *changed* ]]; then
		add "$name" steps "steps must report 'changed' or 'unchanged'"
	fi

	# CI channel (fd 3) and the lines it may carry
	for ((i = 0; i < cn; i++)); do
		((i >= say_from && i <= say_to && say_from >= 0)) && continue
		t=${code[i]}
		if [[ $t == *'>&3'* || $t == *'/dev/fd/3'* || $t == *'>& 3'* ]]; then
			add "$name:${num[i]}" fd3-say "fd 3 is written only inside say()"
		fi
		if [[ $t == *'vm-setup:'* && $t != *'vm-setup: busy'* && $t != *'vm-setup: cannot open lock'* ]]; then
			add "$name:${num[i]}" say-only "lines for the CI channel go through say, not echo or printf"
		fi
	done
	if [[ $text == *'vm-setup: busy'* ]]; then
		for ((i = 0; i < cn; i++)); do
			[[ ${code[i]} == *'vm-setup: busy'* ]] || continue
			((l_exec3 >= 0 && i >= l_exec3)) && add "$name:${num[i]}" say-only "the busy line is printed before fd 3 exists"
		done
	fi

	# output hygiene
	for ((i = 0; i < cn; i++)); do
		t=${code[i]}
		[[ $t =~ $re_xtrace ]] && add "$name:${num[i]}" xtrace "no set -x or xtrace"
		[[ $t =~ $re_env || $t =~ $re_envdump ]] && add "$name:${num[i]}" env "no env, printenv or environment dump"
		[[ $t =~ $re_stdin ]] && add "$name:${num[i]}" stdin "the script reads no stdin"
		[[ $t =~ $re_network ]] && add "$name:${num[i]}" network "v1 makes no network call and installs nothing"
	done

	size_ok "$(byte_len "$text")" || add "$name" size "script is not under $max_bytes bytes"
	parses_clean "$text" || add "$name" syntax "bash -n rejects the script"
}

# main_span TEXT: prints "lo hi", the byte offsets of the end of the line "main() {" and of the
# start of its closing brace line.
main_span() {
	local text=$'\n'$1 marker=$'\nmain() {\n' pre rest body lo
	pre=${text%%"$marker"*}
	[[ $pre == "$text" ]] && return 1
	lo=$((${#pre} + ${#marker} - 1))
	rest=${text:lo+1}
	if [[ $rest == $'}\n'* ]]; then
		printf '%s %s' "$lo" "$lo"
		return 0
	fi
	body=${rest%%$'\n}\n'*}
	[[ $body == "$rest" ]] && return 1
	printf '%s %s' "$lo" "$((lo + ${#body} + 1))"
}

# check_trunc NAME TEXT: every proper prefix cut inside main must fail `bash -n`, and the
# prefix cut right after main's closing brace must define main without running it.
check_trunc() {
	local name=$1 text=$2 span lo hi off k bad=0 p
	local -a L
	span=$(main_span "$text") || {
		add "$name" trunc "cannot find main() { ... } to truncate"
		return
	}
	read -r lo hi <<<"$span"
	# every line boundary inside main, and a cut in the middle of every line
	local pos=$lo
	mapfile -t L <<<"${text:lo:hi-lo}"
	local line
	for line in "${L[@]}"; do
		p=${text:0:pos}
		if parses_clean "$p"; then
			add "$name" trunc "a copy cut at byte $pos (inside main) parses; it would run a partial script"
			((bad++))
		fi
		off=$((pos + ${#line} / 2))
		p=${text:0:off}
		if ((off > lo)) && parses_clean "$p"; then
			add "$name" trunc "a copy cut at byte $off (inside main) parses; it would run a partial script"
			((bad++))
		fi
		pos=$((pos + ${#line} + 1))
		((bad > 3)) && return
	done
	# random cuts, fixed seed
	RANDOM=11
	for ((k = 0; k < 12; k++)); do
		((hi > lo)) || break
		off=$((lo + (RANDOM * 32768 + RANDOM) % (hi - lo)))
		if parses_clean "${text:0:off}"; then
			add "$name" trunc "a copy cut at byte $off (inside main) parses; it would run a partial script"
		fi
	done
	# sentinel case: cut after the closing brace defines main and runs nothing
	local closed=${text:0:hi+2}
	if ! parses_clean "$closed"; then
		add "$name" trunc "the copy cut after main's closing brace should parse (the sentinel covers it)"
	else
		local out rc
		out=$("$BASH" -c "$closed" 2>&1)
		rc=$?
		if ((rc != 0)) || [[ -n $out ]]; then
			add "$name" trunc "a copy cut after the closing brace must exit 0 with no output, got rc=$rc"
		fi
	fi
}

# --- runtime: a copy of the script with its paths moved into the temp dir, run for real ---------------

# dilu-runner has no mkdir, mv or flock. Where one is missing, a builtin stand-in keeps the script's
# own logic running (the temp dir already exists, so mkdir has nothing to do). Only a real flock can
# test the lock, so without it the lock assertions are dropped and a note says so.
runtime_flock=1
command -v flock >/dev/null || runtime_flock=0
if ! command -v mkdir >/dev/null; then
	mkdir() { :; }
	export -f mkdir
fi
if ! command -v mv >/dev/null; then
	mv() {
		local body
		body=$(<"$1")
		printf '%s\n' "$body" >"$2"
	}
	export -f mv
fi
if ((!runtime_flock)); then
	flock() { return 0; }
	export -f flock
fi

# check_runtime NAME TEXT: first run writes the marker, second run changes nothing, and a held
# lock makes a run exit 75 with "vm-setup: busy".
check_runtime() {
	local name=$1 s=$2 dir=${TMPDIR:-/tmp} id=vmtest.$$ out rc tries=0 holder
	[[ -d $dir && -w $dir ]] || dir=$PWD
	local lock=$dir/$id.lock copy=$dir/$id.sh
	s=${s//"/run/vm-setup.lock"/$lock}
	s=${s//"/var/log/vm-setup.log"/$dir/$id.log}
	s=${s//"/var/lib/vm-setup"/$dir}
	s=${s//'$dir/version'/'$dir/'$id}
	printf '%s\n' "$s" >"$copy"
	printf '0\n' >"$dir/$id"

	out=$("$BASH" "$copy" 2>&1)
	rc=$?
	((rc == 0)) || add "$name" runtime "first run exited $rc: $out"
	[[ $out == *"vm-setup: marker changed"* ]] || add "$name" runtime "first run should print 'vm-setup: marker changed'"
	[[ $out == *"vm-setup: ok" ]] || add "$name" runtime "first run should end with 'vm-setup: ok'"
	out=$("$BASH" "$copy" 2>&1)
	rc=$?
	((rc == 0)) || add "$name" runtime "second run exited $rc: $out"
	[[ $out == *"vm-setup: marker unchanged"* ]] || add "$name" runtime "second run should print 'vm-setup: marker unchanged'"
	[[ $out == *"vm-setup: ok" ]] || add "$name" runtime "second run should end with 'vm-setup: ok'"

	if ((runtime_flock)); then
		flock "$lock" "$BASH" -c 'read -r -t 5 <> <(:)' &
		holder=$!
		while flock -n "$lock" "$BASH" -c : && ((tries++ < 50)); do
			read -r -t 0.1 <> <(:) || :
		done
		out=$("$BASH" "$copy" 2>&1)
		rc=$?
		((rc == 75)) || add "$name" runtime "a held lock should make the run exit 75, got $rc"
		[[ $out == *"vm-setup: busy"* ]] || add "$name" runtime "a held lock should print 'vm-setup: busy'"
		kill "$holder" 2>/dev/null
		wait "$holder" 2>/dev/null
	fi
}
# --- job text -------------------------------------------------------------------------------

# job_text NAME: prints the lines of the workflow job NAME from stdin.
job_text() {
	local line in=0
	while IFS= read -r line || [[ -n $line ]]; do
		if [[ $line =~ ^[[:space:]]{2}([A-Za-z0-9_-]+):[[:space:]]*$ ]]; then
			[[ ${BASH_REMATCH[1]} == "$1" ]] && in=1 || in=0
			((in)) && printf '%s\n' "$line"
			continue
		fi
		[[ $line =~ ^[^[:space:]] ]] && in=0
		((in)) && printf '%s\n' "$line"
	done
}

re_shell=$'(^|\n)[[:space:]]*(-[[:space:]]+)?shell:[[:space:]]+bash[[:space:]]*(\n|$)'
re_attempts_ok='(in[[:space:]]+1[[:space:]]+2[[:space:]]+3[[:space:]]*[;[:space:]])|(\{1\.\.3\})|(-(le|lt|ge|gt|eq)[[:space:]]+[34])|(<=?[[:space:]]*[34])'
re_attempts_bad='(in[[:space:]]+1[[:space:]]+2[[:space:]]+3[[:space:]]+[0-9])|(\{1\.\.([4-9]|[0-9][0-9]+)\})|(seq[[:space:]]+([4-9]|[0-9][0-9]+))'

# check_job NAME TEXT: the vm-setup job's command text.
check_job() {
	local name=$1 text=$2 line code="" t
	while IFS= read -r line || [[ -n $line ]]; do
		trim "$line"
		t=$REPLY
		[[ $t == '#'* ]] && continue
		code+="$line"$'\n'
	done <<<"$text"
	[[ $code == *--tunnel-through-iap* ]] || add "$name" iap "the ssh command needs --tunnel-through-iap"
	[[ $code == *--strict-host-key-checking=yes* ]] || add "$name" host-key "the ssh command needs --strict-host-key-checking=yes"
	[[ $code == *--ssh-key-expire-after* ]] || add "$name" key-expiry "the ssh command needs --ssh-key-expire-after"
	[[ $code == *'timeout -k 10 840'* ]] || add "$name" remote-timeout "the remote command needs: timeout -k 10 840"
	[[ $code =~ $re_shell ]] || add "$name" shell "the ssh step needs shell: bash (for pipefail)"
	[[ $code =~ (^|[[:space:]])tee([[:space:]]|$) ]] || add "$name" tee "the output must be captured with tee"
	[[ $code == *'vm-setup: ok'* ]] || add "$name" ok-line "the job must require the line 'vm-setup: ok'"
	[[ $code == *'vm-setup: start'* ]] || add "$name" retry "retry must stop once 'vm-setup: start' has appeared"
	[[ $code == *'vm-setup: busy'* ]] || add "$name" busy "a busy VM (exit 75, 'vm-setup: busy') must fail without retry"
	[[ $code == *255* ]] || add "$name" retry "retry must key on exit 255"
	[[ $code == *'4[0-9]'* || $code == *'4[[:digit:]]'* || $code == *4xxx* || $code == *'4...'* ]] || add "$name" retry "retry must key on the IAP 4xxx tunnel error"
	if [[ ! $code =~ $re_attempts_ok || $code =~ $re_attempts_bad ]]; then
		add "$name" attempts "at most 3 attempts"
	fi
	[[ $code == *nohup* ]] && add "$name" no-background "no nohup"
	[[ $code == *start-iap-tunnel* ]] && add "$name" no-background "no start-iap-tunnel"
	local flat=${code//2>&1/}
	flat=${flat//1>&2/}
	flat=${flat//>&2/}
	flat=${flat//&>/}
	flat=${flat//&&/}
	flat=${flat//\&\|/}
	[[ $flat == *'&'* ]] && add "$name" no-background "no background operator &"
}

# --- run on the real files ---------------------------------------------------------------------

if [[ -f $script ]]; then
	text=$(<"$script")
	check_script "$script" "$text"
	check_trunc "$script" "$text"
	check_runtime "$script" "$text"
else
	add "$script" missing "scripts/vm/setup.sh does not exist yet"
fi

job_skipped=0
jt=""
if [[ -f $workflow ]]; then
	jt=$(job_text vm-setup <"$workflow")
	if [[ -n $jt ]]; then
		check_job "$workflow vm-setup" "$jt"
	else
		# T019 removes this skip (the job exists from then on), so tests never skip (Principle VII).
		job_skipped=1
	fi
fi

if ((${#msgs[@]})); then
	printf '%s\n' "${msgs[@]}"
	real_fail=1
else
	real_fail=0
fi

# --- self-test: fixtures for every rule ---------------------------------------------------------

st_fail=0
st() {
	echo "FAIL self-test: $1"
	st_fail=1
}

IFS= read -r -d '' good_script <<'EOF'
#!/usr/bin/bash
# Presetup for the VM. Streamed over ssh and run as root.
main() {
	umask 077
	exec 9>/run/vm-setup.lock || { echo "vm-setup: cannot open lock (run as root)"; exit 1; }
	flock -n 9 || { echo "vm-setup: busy"; exit 75; }
	exec 3>&1 >>/var/log/vm-setup.log 2>&1
	set -euo pipefail
	step=init
	say() { printf 'vm-setup: %s\n' "$*" >&3; }
	trap 'say "failed $step line $LINENO"' ERR
	say start
	step=marker
	local marker=/var/lib/vm-setup.version want=1
	if [[ -f $marker && $(<"$marker") == "$want" ]]; then
		say "marker unchanged"
	else
		echo "$want" >"$marker"
		say "marker changed"
	fi
	say ok
}
main "$@"
EOF
good_script=${good_script%$'\n'}

multiline_lock_script=${good_script/'	flock -n 9 || { echo "vm-setup: busy"; exit 75; }'/'	flock -n 9 || {
		echo "vm-setup: busy"
		exit 75
	}'}

multi_say=${good_script/"	say() { printf 'vm-setup: %s\n' \"\$*\" >&3; }"/'	say() {
		printf "vm-setup: %s\n" "$*" >&3
	}'}

script_ok() { # name text
	msgs=()
	check_script "fixture" "$2"
	check_trunc "fixture" "$2"
	if ((${#msgs[@]})); then
		st "$1 should pass but got: ${msgs[*]}"
	fi
}
script_bad() { # name tag text
	msgs=()
	check_script "fixture" "$3"
	[[ "${msgs[*]:-}" == *"[$2]"* ]] || st "$1 should fail with [$2], got: ${msgs[*]:-nothing}"
}
smut() { # name tag old new
	local t=${good_script/"$3"/"$4"}
	if [[ $t == "$good_script" ]]; then
		st "$1: mutation did not change the fixture (bad test)"
		return
	fi
	script_bad "$1" "$2" "$t"
}
sdrop() { # name tag line
	local t=${good_script/"$3"$'\n'/}
	if [[ $t == "$good_script" ]]; then
		st "$1: line not found (bad test)"
		return
	fi
	script_bad "$1" "$2" "$t"
}

script_ok "good script" "$good_script"
script_ok "good script, flock block on several lines" "$multiline_lock_script"
script_ok "good script, say() on several lines" "$multi_say"
script_ok "good script with a comment between statements" "${good_script/'	step=init'/'	# the first step
	step=init'}"

smut "statement before main" top-level 'main() {' 'echo hi
main() {'
smut "statement after main call" top-level 'main "$@"' 'main "$@"
echo done'
smut "variable at top level" top-level '# Presetup for the VM.' 'FOO=1
# Presetup for the VM.'
script_bad "no main wrapper" wrapper $'#!/usr/bin/bash\necho hi\n'
script_bad "two main functions" wrapper "$good_script"$'\nmain() {\n}\nmain "$@"'
smut "no final call" wrapper 'main "$@"' '# end'
script_bad "main never closed" wrapper $'main() {\n\techo hi\nmain "$@"'
script_bad "empty main" wrapper $'main() {\n}\nmain "$@"'
smut "extra call line after final call" wrapper 'main "$@"' 'main "$@"
main'

sdrop "no exec 9 lock" lock '	exec 9>/run/vm-setup.lock || { echo "vm-setup: cannot open lock (run as root)"; exit 1; }'
smut "no flock" lock 'flock -n 9 ||' 'true ||'
smut "flock without exit 75" lock 'exit 75' 'exit 1'
smut "flock before the lock file" lock '	exec 9>/run/vm-setup.lock || { echo "vm-setup: cannot open lock (run as root)"; exit 1; }
	flock -n 9 || { echo "vm-setup: busy"; exit 75; }' '	flock -n 9 || { echo "vm-setup: busy"; exit 75; }
	exec 9>/run/vm-setup.lock || { echo "vm-setup: cannot open lock (run as root)"; exit 1; }'
sdrop "no umask" umask '	umask 077'
smut "lock is not the first statement" lock '	exec 9>/run/vm-setup.lock' '	step=pre
	exec 9>/run/vm-setup.lock'
smut "busy line missing" lock 'echo "vm-setup: busy"; ' ''
sdrop "no fd 3 line" fd3 '	exec 3>&1 >>/var/log/vm-setup.log 2>&1'
smut "fd 3 line without the log" fd3 '>>/var/log/vm-setup.log' '>/dev/null'
sdrop "no set -euo pipefail" set-e '	set -euo pipefail'
smut "set -e only" set-e 'set -euo pipefail' 'set -e'
smut "set before fd 3 line" set-e '	exec 3>&1 >>/var/log/vm-setup.log 2>&1
	set -euo pipefail' '	set -euo pipefail
	exec 3>&1 >>/var/log/vm-setup.log 2>&1'
sdrop "no ERR trap" err-trap "	trap 'say \"failed \$step line \$LINENO\"' ERR"
smut "ERR trap without failed line number" err-trap "failed \$step line \$LINENO" 'oops'
sdrop "no say start" say-start '	say start'
t=${good_script/$'\tset -euo pipefail\n'/}
t=${t/$'\tsay start\n'/$'\tsay start\n\tset -euo pipefail\n'}
script_bad "say start before set" say-start "$t"
smut "last statement is not say ok" say-ok '	say ok' '	say done'
smut "say ok is not last" say-ok '	say ok' '	say ok
	step=after'
sdrop "no say helper" say "	say() { printf 'vm-setup: %s\\n' \"\$*\" >&3; }"
smut "say without prefix" say "'vm-setup: %s\\n'" "'%s\\n'"
smut "steps never report changed" steps 'changed' 'done'

smut "set -x" xtrace '	step=init' '	set -x
	step=init'
smut "set -ex" xtrace 'set -euo pipefail' 'set -xeuo pipefail'
smut "xtrace option" xtrace '	step=init' '	set -o xtrace
	step=init'
smut "bash -x" xtrace '	step=init' '	bash -x /tmp/other
	step=init'
smut "env call" env '	step=init' '	env
	step=init'
smut "env in a pipe" env '	step=init' '	env | sort
	step=init'
smut "printenv" env '	step=init' '	printenv HOME
	step=init'
smut "export -p" env '	step=init' '	export -p
	step=init'
smut "declare -x" env '	step=init' '	declare -x
	step=init'
smut "bare set" env '	step=init' '	set
	step=init'
smut "env in command substitution" env '	step=init' '	v=$(env)
	step=init'
script_ok "local named env is fine" "${good_script/'	step=init'/'	local env_name=x; local environment=1; step=init'}"
script_ok "a word with env inside is fine" "${good_script/'	step=init'/'	local envelope=1; step=init'}"
smut "reads stdin" stdin '	step=init' '	cat
	step=init'
smut "reads /dev/stdin" stdin '	step=init' '	x=$(< /dev/stdin)
	step=init'
smut "curl" network '	step=init' '	curl -s example.test
	step=init'
smut "apt-get" network '	step=init' '	apt-get install -y x
	step=init'
smut "url" network '	step=init' '	x=https://example.test
	step=init'
smut "echo to the CI channel" say-only '	step=init' '	echo "vm-setup: hello"
	step=init'
smut "printf to the CI channel" say-only '	step=init' '	printf "vm-setup: x\n"
	step=init'
smut "write to fd 3 outside say" fd3-say '	step=init' '	echo hi >&3
	step=init'
smut "write to fd 3 as 2>&3" fd3-say '	step=init' '	ls 2>&3
	step=init'
smut "write to /dev/fd/3" fd3-say '	step=init' '	echo hi >/dev/fd/3
	step=init'
smut "busy line printed after fd 3" say-only '	say start' '	say start
	echo "vm-setup: busy"'

pad66=$(printf 'x%.0s' {1..66000})
smut "script over 64 KB" size '	step=init' "	# $pad66
	step=init"
smut "syntax error" syntax '	step=init' '	if
	step=init'

# size boundary and byte counting
size_ok 65535 || st "65535 bytes should be under the cap"
size_ok 65536 && st "65536 bytes should be over the cap"
size_ok 0 || st "0 bytes should be under the cap"
[[ $(byte_len 'abc') == 3 ]] || st "byte_len ascii"
[[ $(byte_len 'é') == 2 ]] || st "byte_len counts bytes, not characters"
[[ $(byte_len '日本') == 6 ]] || st "byte_len multi-byte"

# bash -n harness: complete text parses, a cut function does not
parses_clean 'echo ok' || st "complete text should parse"
parses_clean $'f() {\n echo' && st "cut function should not parse"
parses_clean $'f() {\n echo\n}\n' || st "closed function should parse"

# main_span finds the span of main, and nothing in a script without one
span_text=$'x\nmain() {\n a\n}\nmain "$@"'
main_span "$span_text" >/dev/null || st "main_span missed main"
main_span $'x\necho hi' >/dev/null && st "main_span found a main in a script with none"
[[ $(main_span "$span_text") == "11 14" ]] || st "main_span offsets: $(main_span "$span_text")"
[[ $(main_span $'main() {\n a\n}\nmain "$@"') == "9 12" ]] || st "main_span at byte 0: $(main_span $'main() {\n a\n}\nmain "$@"')"

# Property: every proper prefix of the good script that ends inside main fails bash -n.
full=$good_script
read -r lo hi <<<"$(main_span "$full")"
RANDOM=23
for ((k = 0; k < 40; k++)); do
	off=$((lo + RANDOM % (hi - lo + 1)))
	parses_clean "${full:0:off}" && st "prefix of $off bytes inside main parsed"
done

# --- job fixtures ---
IFS= read -r -d '' good_job <<'EOF'
  vm-setup:
    needs: test
    steps:
      - name: Run the VM script
        shell: bash
        run: |
          out=$RUNNER_TEMP/vm-setup.out
          for attempt in 1 2 3; do
            rc=0
            gcloud compute ssh "$GCP_VM_NAME" --project="$GCP_PROJECT_ID" --zone="$GCP_ZONE" \
              --tunnel-through-iap --quiet --strict-host-key-checking=yes \
              --ssh-key-expire-after=10m \
              --command='sudo timeout -k 10 840 bash -c "$(cat)"' \
              < scripts/vm/setup.sh 2>&1 | tee "$out" || rc=${PIPESTATUS[0]}
            seen=$(< "$out")
            if [[ $rc == 0 && $seen == *"vm-setup: ok"* ]]; then exit 0; fi
            [[ $seen == *"vm-setup: busy"* ]] && { echo "vm busy"; exit 75; }
            [[ $seen == *"vm-setup: start"* ]] && { echo "session lost after start"; exit 1; }
            if [[ $rc == 255 || $seen =~ 4[0-9]{3} ]]; then sleep 15; continue; fi
            exit 1
          done
EOF
good_job=${good_job%$'\n'}
job_ok() {
	msgs=()
	check_job fixture "$2"
	((${#msgs[@]})) && st "$1 should pass but got: ${msgs[*]}"
}
job_bad() { # name tag old new
	local t=${good_job/"$3"/"$4"}
	if [[ $t == "$good_job" ]]; then
		st "$1: mutation did not change the fixture (bad test)"
		return
	fi
	msgs=()
	check_job fixture "$t"
	[[ "${msgs[*]:-}" == *"[$2]"* ]] || st "$1 should fail with [$2], got: ${msgs[*]:-nothing}"
}
job_ok "good job" "$good_job"
job_ok "good job with {1..3}" "${good_job/'in 1 2 3;'/'in {1..3};'}"
job_ok "&& and 2>&1 are not background operators" "${good_job/'exit 1
          done'/'exit 1 && true
          done'}"
job_bad "no iap tunnel" iap "--tunnel-through-iap " ""
job_bad "host key checking off" host-key "--strict-host-key-checking=yes" "--strict-host-key-checking=no"
job_bad "host key flag missing" host-key "--strict-host-key-checking=yes" ""
job_bad "no key expiry" key-expiry "--ssh-key-expire-after=10m" ""
job_bad "remote timeout missing" remote-timeout "timeout -k 10 840" "timeout 840"
job_bad "remote timeout too long" remote-timeout "timeout -k 10 840" "timeout -k 10 3000"
job_bad "no shell: bash" shell "        shell: bash
" ""
job_bad "shell: sh" shell "shell: bash" "shell: sh"
job_bad "no tee" tee '| tee "$out"' '> "$out"'
job_bad "no ok line" ok-line 'vm-setup: ok' 'done'
job_bad "no start check" retry 'vm-setup: start' 'vm-setup: began'
job_bad "no busy check" busy 'vm-setup: busy' 'vm-setup: idle'
job_bad "retry not on 255" retry '$rc == 255' '$rc == 254'
job_bad "retry not on 4xxx" retry '$seen =~ 4[0-9]{3}' '$seen =~ boom'
job_bad "four attempts" attempts 'in 1 2 3;' 'in 1 2 3 4;'
job_bad "five attempts by brace" attempts 'in 1 2 3;' 'in {1..5};'
job_bad "ten attempts by brace" attempts 'in 1 2 3;' 'in {1..10};'
job_bad "unbounded retry" attempts 'for attempt in 1 2 3; do' 'while true; do'
job_bad "background operator" no-background 'exit 1
          done' 'exit 1 &
          done'
job_bad "background with wait" no-background 'sleep 15; continue' 'sleep 15 & wait; continue'
job_bad "nohup" no-background 'out=$RUNNER_TEMP' 'nohup true; out=$RUNNER_TEMP'
job_bad "start-iap-tunnel" no-background 'out=$RUNNER_TEMP' 'start-iap-tunnel x 22 & out=$RUNNER_TEMP'
msgs=()
check_job fixture "${good_job/'--tunnel-through-iap --quiet'/'--quiet'}"$'\n          # --tunnel-through-iap'
[[ "${msgs[*]:-}" == *"[iap]"* ]] || st "a comment must not satisfy the tunnel check"

# job_text picks one job and stops at the next
wf=$'name: x\njobs:\n  test:\n    runs-on: a\n  vm-setup:\n    needs: test\n    steps: []\n  other:\n    runs-on: b\n'
[[ $(job_text vm-setup <<<"$wf") == $'  vm-setup:\n    needs: test\n    steps: []' ]] || st "job_text did not isolate vm-setup"
[[ -z $(job_text missing <<<"$wf") ]] || st "job_text found a job that is not there"

# the runtime check must catch a marker check that never matches
if [[ -f $script ]]; then
	msgs=()
	old='if [[ -f $dir/version && $(<"$dir/version") == "$version" ]]; then'
	check_runtime fixture "${text/"$old"/if false; then}"
	[[ "${msgs[*]:-}" == *"marker unchanged"* ]] || st "the runtime check missed a marker check replaced by if false"
fi

fail=$real_fail
((st_fail)) && fail=1
if ((!fail)); then
	((runtime_flock)) || echo "note: flock is missing here, so the lock assertions did not run"
	if ((job_skipped)); then
		echo "ok vm-setup: script checks passed; job text checks skipped (no vm-setup job in $workflow yet)"
	else
		echo "ok vm-setup: script and vm-setup job text checks passed"
	fi
elif ((job_skipped)); then
	echo "note: job text checks skipped (no vm-setup job in $workflow yet)"
fi
exit "$fail"
