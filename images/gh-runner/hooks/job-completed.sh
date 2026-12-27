#!/bin/bash
# Runner job-completed hook: kills what the job left running, then wipes the workspace. Never fails the job.
here=${BASH_SOURCE[0]%/*}/..
"$here/reap.sh" || true
"$here/clean.sh" || true
exit 0
