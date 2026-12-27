#!/bin/bash
# Runner job-completed hook: wipes the workspace and kills what the job left running. Never fails the job.
here=${BASH_SOURCE[0]%/*}/..
"$here/clean.sh" || true
"$here/reap.sh" || true
exit 0
