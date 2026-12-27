#!/bin/bash
# Runner job-started hook: a lost firewall rule fails the job, then the workspace is wiped.
here=${BASH_SOURCE[0]%/*}/..
# shellcheck source=../probe.sh
. "$here/probe.sh"
probe || exit 1
"$here/clean.sh" check-disk || exit 1
