#!/bin/bash
# Runner job-started hook. A lost firewall rule fails the job, then strays and leftovers of earlier
# jobs go, so nothing a job plants (a process, a cached action or tool) reaches the next one.
here=${BASH_SOURCE[0]%/*}/..
# shellcheck source=../probe.sh
. "$here/probe.sh"
probe || exit 1
"$here/reap.sh" || true
"$here/clean.sh" check-disk || exit 1
