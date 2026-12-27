#!/bin/bash
# Runner job-completed hook: kills what the job left running, then wipes the workspace. It exits 0 so the
# job's result stands; when the strays cannot be removed, reap.sh kills the listener instead, and the
# container restarts and wipes the work volume at start-up.
here=${BASH_SOURCE[0]%/*}/..
"$here/reap.sh" kill-listener || true
"$here/clean.sh" || true
exit 0
