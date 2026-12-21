#!/usr/bin/env bash
# Runner side: copies the job to the server and runs it through private_run.sh.
# Prints only the one-line status; SSH errors are hidden (they can contain the
# server address), so a login problem shows as a generic message.
#
#   run_remote.sh NAME JOB_SCRIPT [job args...]      (needs APP_DIR, and an
#   optional PREFIX such as "nice -n 19 ionice -c3", in the environment)
set -uo pipefail
name="$1"; job="$2"; shift 2
q() { printf '%q ' "$@"; }

if ! ssh -q server 'mkdir -p ~/kj-ops/bin && chmod 700 ~/kj-ops' 2>/dev/null; then
  echo "::error::${name}: could not log in to the server (check the server settings)."; exit 1
fi
scp -q scripts/private_run.sh "$job" server:kj-ops/bin/ 2>/dev/null || { echo "::error::${name}: could not copy the job to the server."; exit 1; }
cmd="${PREFIX:-} bash ~/kj-ops/bin/private_run.sh $(q "$name" "$APP_DIR") ~/kj-ops/bin/$(basename "$job") $(q "$@")"
ssh -q server "$cmd" 2>/dev/null | tail -n 1 | tee status.txt
rc=${PIPESTATUS[0]}
{ echo "**$(cat status.txt)**"; } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
exit "$rc"
