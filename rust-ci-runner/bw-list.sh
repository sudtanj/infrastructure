#!/bin/sh
# Lists the items of one Bitwarden collection as JSON on stdout (011 D3). Usage: bw-list <org id> <collection id>.
# The credentials arrive in the environment (BW_CLIENTID, BW_CLIENTSECRET, BW_PASSWORD), never as arguments.
# Everything bw prints on stderr is discarded: it can hold item data. stdout carries only the list, and only
# after the logout and the wipe. Exit codes: 11 login, 12 unlock, 13 list, 14 bw missing or unusable, 15 wipe.
set -u
umask 077

org=${1:-}
col=${2:-}
[ -n "$org" ] && [ -n "$col" ] || exit 13
bw --version >/dev/null 2>&1 || exit 14

dir=$(mktemp -d /tmp/bwXXXXXX 2>/dev/null) || exit 14
export BITWARDENCLI_APPDATA_DIR=$dir

# Logs out and deletes the data directory; a directory that survives is exit 15 unless a step failed first.
finish() {
  trap - EXIT
  bw logout >/dev/null 2>&1
  rm -rf "$dir" 2>/dev/null
  if [ -e "$dir" ] && [ "$1" -eq 0 ]; then
    exit 15
  fi
  exit "$1"
}
trap 'finish 15' EXIT HUP INT TERM

bw login --apikey --nointeraction --quiet >/dev/null 2>&1 || finish 11
session=$(bw unlock --passwordenv BW_PASSWORD --raw --nointeraction 2>/dev/null) || finish 12
[ -n "$session" ] || finish 12
list=$(BW_SESSION=$session bw list items --organizationid "$org" --collectionid "$col" --nointeraction 2>/dev/null) || finish 13
unset session BW_PASSWORD BW_CLIENTSECRET

bw logout >/dev/null 2>&1
rm -rf "$dir" 2>/dev/null
[ ! -e "$dir" ] || finish 15
trap - EXIT
printf '%s\n' "$list"
