#!/bin/bash
# Runner job-started hook. It runs after the runner has set up the job's workspace and downloaded its
# actions, so it must not delete them. A lost firewall rule fails the job, strays of earlier jobs are
# killed (a stray that cannot be killed fails the job), HOME, /tmp and _tool are emptied, and low disk
# space fails the job. Anything that cannot be removed is logged and does not fail the job. The
# job-completed hook wipes the rest.
here=${BASH_SOURCE[0]%/*}/..
# shellcheck source=../probe.sh
. "$here/probe.sh"
probe || exit 1
"$here/reap.sh" || exit 1
"$here/clean.sh" start || { (($? == 2)) || exit 1; }
