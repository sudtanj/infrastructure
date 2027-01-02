#!/usr/bin/bash
# Enforces constitution Principle VI (public repository) on every file in the checkout: no key,
# token, private IP, personal email or stray UUID. Bash builtins only, because dilu-runner has no
# grep or git; in CI the checkout holds tracked files only.
# Output is "FAIL <file>:<line> <rule>" and never the matched text, so a leak is not echoed into a
# public log. Every pattern below is built from fragments so this file does not match itself, and
# the self-test builds its violations at run time, so no violation text is stored in the repo.
# ponytail: shapes only. A project ID or VM name has no shape, and a split or encoded secret
# passes; reviewers read commit messages and PR text.
set -uo pipefail
shopt -s nullglob dotglob
cd "${0%/*}/.." || exit 1

hex='[0-9a-fA-F]'
uuid="$hex{8}-$hex{4}-$hex{4}-$hex{4}-$hex{12}"
re_key_header='-----BEG''IN [A-Z ]*PRIV''ATE KEY( BLOCK)?-----'
re_key_json_a='"private''_key"'
re_key_json_b='"type"[[:space:]]*:[[:space:]]*"service''_account"'
re_token_gh='(^|[^A-Za-z0-9_])(gh[pousr]''_[A-Za-z0-9]{20,}|github''_pat_[A-Za-z0-9_]{20,})'
re_token_aws='(^|[^A-Za-z0-9])(AK''IA|AS''IA)[0-9A-Z]{16}'
re_token_other='(^|[^A-Za-z0-9_-])(AI''za[0-9A-Za-z_-]{35}|ya''29\.[0-9A-Za-z_-]{20,}|xo''x[abprs]-[0-9A-Za-z-]{10,}|sk_li''ve_[0-9A-Za-z]{16,}|dckr_''pat_[0-9A-Za-z_-]{20,}|ey''J[0-9A-Za-z_-]{5,}\.ey''J[0-9A-Za-z_-]{5,})'
re_token_bws="(^|[^0-9A-Za-z.])0\\.$uuid\\."
re_ip='(^|[^0-9.])(10\.[0-9]+|172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.[0-9]+\.[0-9]+([^0-9]|$)'
re_uuid="$uuid"
re_email='[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}'
# U15 override: the four Bitwarden secret IDs, only as "<id> > <KEY>" lines in this one file.
allow_file='.github/workflows/ci.yml'
# Firewall allow-list (specs/002-vm-gh-runner): the three RFC 1918 block literals, spelled in full
# dotted form, only in the two VM scripts. A host address in those ranges still fails there.
allow_block_files=(scripts/gcp-vm/runner.sh scripts/gcp-vm/boot.sh)
allow_blocks=("10"".0.0.0/8" "172"".16.0.0/12" "192"".168.0.0/16")
# The shared network of specs/023-opi-honeygain: the same three blocks plus the networks it names, only in the two
# Pi scripts and their golden copies.
allow_net_files=(scripts/opi/earn-net.sh scripts/opi/honeygain.sh tests/golden/earn-net.sh tests/golden/honeygain.sh)
allow_nets=("${allow_blocks[@]}" "10"".213.53.0/29" "10"".213.54.0/27" "10"".213.53.40/29")
re_mapping="^[[:space:]]*(-[[:space:]]+)?$uuid[[:space:]]*>[[:space:]]*(GCP_SA_KEY|GCP_PROJECT_ID|GCP_ZONE|GCP_VM_NAME)[[:space:]]*(#.*)?\$"

# strip_blocks TEXT LITERAL...: sets REPLY to TEXT without the allowed literals. A literal counts only
# when no digit or dot touches it on the left and no digit on the right.
strip_blocks() {
	local s=$1 lit re m
	shift
	for lit; do
		re="(^|[^0-9.])${lit//./\\.}([^0-9]|\$)"
		while [[ $s =~ $re ]]; do
			m=${BASH_REMATCH[0]}
			s=${s/"$m"/"${BASH_REMATCH[1]}${BASH_REMATCH[2]}"}
		done
	done
	REPLY=$s
}

# check_line TEXT FILE: sets hit[] to the rules TEXT breaks. It never returns TEXT.
check_line() {
	local line=$1 file=$2 rest m ipline
	hit=()
	# Glob prefilters keep the regexes off lines that cannot match. TRE compiles a regex on every
	# call and is slow on long doc lines otherwise.
	local h4='[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]'
	[[ $line == *-----* && $line =~ $re_key_header ]] && hit+=(private-key-header)
	if [[ $line == *'"'* ]] && [[ $line =~ $re_key_json_a || $line =~ $re_key_json_b ]]; then
		hit+=(key-json-marker)
	fi
	if [[ $line == *gh[pousr]_* || $line == *github_pat_* || $line == *AKIA* || $line == *ASIA* || $line == *0.*-$h4-* ||
		$line == *AIza* || $line == *ya29.* || $line == *xox[abprs]-* || $line == *sk_live_* || $line == *dckr_pat_* || $line == *eyJ* ]] &&
		[[ $line =~ $re_token_gh || $line =~ $re_token_aws || $line =~ $re_token_bws || $line =~ $re_token_other ]]; then
		hit+=(token-shape)
	fi
	if [[ $line == *[0-9].[0-9]*.[0-9]*.[0-9]* ]]; then
		ipline=$line
		for m in "${allow_block_files[@]}"; do
			if [[ $file == "$m" ]]; then
				strip_blocks "$ipline" "${allow_blocks[@]}"
				ipline=$REPLY
			fi
		done
		for m in "${allow_net_files[@]}"; do
			if [[ $file == "$m" ]]; then
				strip_blocks "$ipline" "${allow_nets[@]}"
				ipline=$REPLY
			fi
		done
		[[ $ipline =~ $re_ip ]] && hit+=(private-ip)
	fi
	rest=$line
	if [[ $line == *-$h4-$h4-* ]]; then
		if [[ $file == "$allow_file" && $line =~ $re_mapping ]]; then
			[[ $line =~ $re_uuid ]] && rest=${line/"${BASH_REMATCH[0]}"/}
		fi
		[[ $rest =~ $re_uuid ]] && hit+=(uuid)
	fi
	rest=$line
	while [[ $rest == *@* && $rest =~ $re_email ]]; do
		m=${BASH_REMATCH[0]}
		if [[ $m != noreply@anthropic.com && $m != *@users.noreply.github.com ]]; then
			hit+=(email)
			break
		fi
		rest=${rest#*"$m"}
	done
}

# scan_stream FILE: reads lines on stdin, prints "FAIL file:line rule" per broken rule.
scan_stream() {
	local file=$1 line n=0 r hits=0
	while IFS= read -r line || [[ -n $line ]]; do
		((n++))
		check_line "$line" "$file"
		for r in "${hit[@]}"; do
			echo "FAIL ${file//[^[:print:]]/?}:$n $r"
			((hits++))
		done
	done
	return $((hits > 0))
}

fail=0
files=0
# walk DIR: scans every regular file under DIR, skipping .git (a glob over **/* would visit it).
walk() {
	local p
	for p in "$1"/*; do
		p=${p#./}
		[[ $p == .git ]] && continue
		if [[ -L $p ]]; then
			continue
		elif [[ -d $p ]]; then
			walk "$p"
		elif [[ -f $p ]]; then
			((files++))
			scan_stream "$p" <"$p" || fail=1
		fi
	done
}
walk .

# --- self-test: every rule fires on a run-time-built string, a clean line passes ---
st_fail=0
st() {
	echo "FAIL self-test: $1"
	st_fail=1
}
rules_of() {
	check_line "$1" "${2:-README.md}"
	((${#hit[@]})) && printf "%s " "${hit[@]}"
}
expect() { # name line file rule  (rule "" means clean)
	local got
	got=$(rules_of "$2" "$3")
	if [[ -z $4 ]]; then
		[[ -z $got ]] || st "$1 should be clean, got: $got"
	else
		[[ " $got" == *" $4 "* ]] || st "$1 should fire $4, got: ${got:-nothing}"
	fi
}

u1="aaaaaaaa""-bbbb""-cccc""-dddd""-eeeeeeeeeeee"
u2="01234567""-89ab""-cdef""-0123""-456789abcdef"
pad=$(printf 'x%.0s' {1..40})
at=@
dash5=$(printf -- '-%.0s' {1..5})
p10="10"".1.2.3"
p172a="172"".16.0.9"
p172b="172"".31.255.255"
p192="192"".168.1.1"

expect clean-line "just a normal line of text, version v1.2.3 and image${at}sha256:abc" README.md ""
expect clean-empty "" README.md ""
expect key-header "$dash5""BEG""IN RSA PRIV""ATE KEY$dash5" README.md private-key-header
expect key-header-plain "$dash5""BEG""IN PRIV""ATE KEY$dash5" README.md private-key-header
expect key-json-private "{\"private""_key\": \"x\"}" README.md key-json-marker
expect key-json-type "{\"type\":  \"service""_account\"}" README.md key-json-marker
expect token-ghp "t=gh""p_${pad}" README.md token-shape
expect token-gho "gh""o_${pad}" README.md token-shape
expect token-pat "github""_pat_${pad}" README.md token-shape
expect token-aws "k=AK""IA0123456789ABCDEF" README.md token-shape
expect token-bws "0.$u1.${pad}" README.md token-shape
expect token-aws-temp "k=AS""IA0123456789ABCDEF" README.md token-shape
expect token-google-key "AI""za${pad}" README.md token-shape
expect token-google-oauth "ya""29.${pad}" README.md token-shape
expect token-slack "xo""xb-1234567890-abcdef" README.md token-shape
expect token-stripe "sk_li""ve_${pad}" README.md token-shape
expect token-docker "dckr_""pat_${pad}" README.md token-shape
expect token-jwt "ey""JhbGciOiJIUzI1NiJ9.ey""JzdWIiOiIxMjM0NTY3ODkwIn0.sig" README.md token-shape
expect token-lookalike "AIza is a prefix, ya29 too, and eyJ alone is not a token" README.md ""
expect key-header-block "$dash5""BEG""IN PGP PRIV""ATE KEY BLOCK$dash5" README.md private-key-header
expect uuid-plain "id $u1 here" README.md uuid
expect uuid-upper "id ${u2^^}" README.md uuid
expect ip-10 "host ${p10} up" README.md private-ip
expect ip-172-16 "${p172a}" README.md private-ip
expect ip-172-31 "x ${p172b}" README.md private-ip
expect ip-192 "${p192}" README.md private-ip
expect ip-172-15-public "172.15.0.1" README.md ""
expect ip-172-32-public "172.32.0.1" README.md ""
expect ip-public "35.235.240.0/20" README.md ""
expect ip-longer-dotted "1.10.1.2.3" README.md ""
expect email-plain "mail me: someone${at}example.com" README.md email
expect email-sa "svc${at}proj.iam.gserviceaccount.com" README.md email
expect email-allow-anthropic "Co-Authored-By: Claude <noreply${at}anthropic.com>" README.md ""
expect email-allow-github "12345+name${at}users.noreply.github.com" README.md ""
expect email-lookalike "xnoreply${at}anthropic.com.evil.org" README.md email
expect email-mixed "noreply${at}anthropic.com and bob${at}example.org" README.md email
bt='`'
expect key-marker-in-backticks "see ${bt}\"private""_key\"${bt} in docs" README.md key-json-marker
expect key-marker-json-line "  \"private""_key\": \"x\"," README.md key-json-marker
expect email-version-ref "uses: foo/bar${at}v1.2.3" README.md ""
expect email-sha-ref "image${at}sha256:0123" README.md ""

map_ok="        $u1 > GCP_SA_KEY  # GCP_SA_KEY, owner override"
expect map-allowed "$map_ok" .github/workflows/ci.yml ""
expect map-dash-form "- $u1 > GCP_ZONE" .github/workflows/ci.yml ""
expect map-vm-name "$u2 > GCP_VM_NAME" .github/workflows/ci.yml ""
expect map-project "$u2 > GCP_PROJECT_ID" .github/workflows/ci.yml ""
expect map-other-file "$map_ok" README.md uuid
expect map-other-workflow "$map_ok" .github/workflows/other.yml uuid
expect map-wrong-key "$u1 > SOME_OTHER_KEY" .github/workflows/ci.yml uuid
expect map-second-uuid "$u1 > GCP_ZONE  # $u2" .github/workflows/ci.yml uuid
expect map-no-key "uses: x with $u1" .github/workflows/ci.yml uuid
expect map-trailing-junk "$u1 > GCP_ZONE extra" .github/workflows/ci.yml uuid
expect map-rule-leak "$u1 > GCP_ZONE  # ${p10}" .github/workflows/ci.yml private-ip

# I16: the report names file, line and rule and never holds the matched text.
secret_text="k=AK""IA0123456789ABCDEF"
report=$(scan_stream some/file.txt <<<"ok line"$'\n'"$secret_text and ${u1}")
case $report in
*"FAIL some/file.txt:2 token-shape"*"FAIL some/file.txt:2 uuid"*) ;;
*) st "report should name file:line and rule, got: $report" ;;
esac
[[ $report != *AKIA0123* && $report != *"$u1"* ]] || st "report echoed the matched text"
scan_stream some/file.txt <<<"clean" >/dev/null || st "clean stream reported a failure"
odd_name=$'dir/a\x1b[31m\nb.txt'
report=$(scan_stream "$odd_name" <<<"$secret_text")
[[ $report == "FAIL dir/a?[31m?b.txt:1 token-shape" ]] || st "file name should be printed sanitised, got: $report"
scan_stream some/file.txt <<<"$secret_text" >/dev/null && st "dirty stream passed"
scan_stream some/file.txt <<<"no trailing newline: ${secret_text}"$'\r' >/dev/null && st "CRLF line passed"
printf '%s' "$secret_text" | scan_stream some/file.txt >/dev/null && st "last line without newline passed"

# Property: padding a violation with any prefix or suffix never hides it, and the report never
# repeats it. Fixed seed, so a failure reproduces.
RANDOM=7
alphabet=(a b Z 0 9 ' ' . : / _ = '"' "'" '(' ')' '#')
rand_pad() {
	local n=$((RANDOM % 12)) i s=
	for ((i = 0; i < n; i++)); do s+=${alphabet[RANDOM % ${#alphabet[@]}]}; done
	printf '%s' "$s"
}
core_rules=(private-key-header key-json-marker token-shape private-ip email uuid)
core_text=(
	"$dash5""BEG""IN PRIV""ATE KEY$dash5"
	"\"private""_key\""
	"gh""p_${pad}"
	"$p192"
	"person${at}example.net"
	"$u2"
)
for ((i = 0; i < 60; i++)); do
	k=$((i % ${#core_rules[@]}))
	# prefix and suffix drawn from characters that cannot extend the violation's own token
	pre="$(rand_pad) " suf=" $(rand_pad)"
	line="$pre${core_text[k]}$suf"
	got=$(rules_of "$line" README.md)
	[[ " $got" == *" ${core_rules[k]} "* ]] || st "padded ${core_rules[k]} missed (iteration $i)"
	rep=$(scan_stream f.txt <<<"$line")
	[[ $rep != *"${core_text[k]}"* ]] || st "padded ${core_rules[k]} echoed in report (iteration $i)"
done

# 002 firewall allow-list: AC-017, invariant I14. The blocks pass in the two VM scripts only.
blk10=${allow_blocks[0]} blk172=${allow_blocks[1]} blk192=${allow_blocks[2]}
rules_line="-i docker0 -d $blk10 -j REJECT"
for vf in scripts/gcp-vm/runner.sh scripts/gcp-vm/boot.sh; do
	expect "block 10 allowed in $vf" "$rules_line" "$vf" ""
	expect "block 172.16 allowed in $vf" "-i docker0 -d $blk172 -j REJECT" "$vf" ""
	expect "block 192.168 allowed in $vf" "-i docker0 -d $blk192 -j REJECT" "$vf" ""
	expect "all three blocks on one line in $vf" "# $blk10 $blk172 $blk192" "$vf" ""
	expect "block inside quotes in $vf" "r=\"$blk10\"" "$vf" ""
	expect "host 10 still fails in $vf" "-d $p10 -j REJECT" "$vf" private-ip
	expect "host 172.16 still fails in $vf" "-d $p172a" "$vf" private-ip
	expect "host 172.31 still fails in $vf" "-d $p172b" "$vf" private-ip
	expect "host 192.168 still fails in $vf" "-d $p192" "$vf" private-ip
	expect "block plus a host on the line fails in $vf" "$blk10 and $p10" "$vf" private-ip
	expect "block with another mask fails in $vf" "-d ${blk10%/8}/16" "$vf" private-ip
	expect "block with a longer mask fails in $vf" "-d ${blk10}0" "$vf" private-ip
	expect "bare network address fails in $vf" "-d ${blk10%/8}" "$vf" private-ip
	expect "metadata address is clean in $vf" "-d 169.254.169.254 -j REJECT" "$vf" ""
done
for of in README.md scripts/gcp-vm/setup.sh tests/vm-runner.sh scripts/gcp-vm/runner.sh.bak scripts/ci/gh-runner-api.sh .github/workflows/ci.yml specs/002-vm-gh-runner/plan.md; do
	expect "block 10 fails in $of" "$rules_line" "$of" private-ip
	expect "block 172.16 fails in $of" "-d $blk172" "$of" private-ip
	expect "block 192.168 fails in $of" "-d $blk192" "$of" private-ip
done
expect "metadata address is clean in README" "-d 169.254.169.254" README.md ""

# Property: padding never hides a host address in an allowed file and never lets a block into
# another file.
RANDOM=19
hosts=("$p10" "$p172a" "$p192")
for ((i = 0; i < 40; i++)); do
	pre="$(rand_pad) " suf=" $(rand_pad)"
	b=${allow_blocks[i % 3]}
	expect "padded block allowed (iteration $i)" "$pre$b$suf" scripts/gcp-vm/boot.sh ""
	expect "padded block refused elsewhere (iteration $i)" "$pre$b$suf" README.md private-ip
	expect "padded host refused in runner.sh (iteration $i)" "$pre${hosts[i % 3]}$suf" scripts/gcp-vm/runner.sh private-ip
done

# 023 and 024 allow-list: the shared network's literals pass in the two Pi scripts and their golden copies only.
net29=${allow_nets[3]} net27=${allow_nets[4]} ps29=${allow_nets[5]}
for nf in "${allow_net_files[@]}"; do
	for b in "${allow_nets[@]}"; do
		expect "$b allowed in $nf" "x=$b" "$nf" ""
	done
	expect "two literals on a line in $nf" "$net29 $net27" "$nf" ""
	expect "a host of the old PacketStream network fails in $nf" "-d ${ps29%.40/29}.41" "$nf" private-ip
	expect "a host of the shared network fails in $nf" "-d ${net27%.0/27}.5" "$nf" private-ip
	expect "a literal plus a host fails in $nf" "$net27 and $p10" "$nf" private-ip
	expect "another mask fails in $nf" "-d ${net29%/29}/24" "$nf" private-ip
	expect "host 192.168 still fails in $nf" "-d $p192" "$nf" private-ip
done
for of in README.md tests/opi-honeygain.sh scripts/opi/tailscale.sh scripts/gcp-vm/runner.sh; do
	expect "block of the old network fails in $of" "x=$net29" "$of" private-ip
	expect "block of the shared network fails in $of" "x=$net27" "$of" private-ip
	expect "block of the old PacketStream network fails in $of" "x=$ps29" "$of" private-ip
done

if ((st_fail)); then
	fail=1
fi
((fail)) || echo "ok public: $files files clean, self-test passed"
exit "$fail"
