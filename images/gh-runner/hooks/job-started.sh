#!/bin/bash
# Runner job-started hook. It runs after the runner has set up the job's workspace and downloaded its
# actions, so it must not delete them. A lost firewall rule fails the job, strays of earlier jobs are
# killed, HOME and /tmp are emptied, and low disk space fails the job. Leftovers of the last job are
# wiped by the job-completed hook.
here=${BASH_SOURCE[0]%/*}/..
# shellcheck source=../probe.sh
. "$here/probe.sh"
probe || exit 1
"$here/reap.sh" || exit 1
"$here/clean.sh" start || exit 1
