#!/bin/bash
# Deletes all but the two newest runs of a test script: the folders in <dir>
# named by date (…20261224-190000) or by mktemp (run.XXXXXX). Anything else in
# <dir> stays.
#
# Usage: tool/keep_last_runs.sh <dir>
set -euo pipefail
cd "$1"
# shellcheck disable=SC2012 # the matched names hold no spaces
{ ls -dt -- *[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9] run.?????? 2>/dev/null || true; } |
  tail -n +3 |
  while IFS= read -r run; do rm -rf -- "./$run"; done
