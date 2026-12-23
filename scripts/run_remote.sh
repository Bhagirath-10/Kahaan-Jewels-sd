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

ok=no
for try in 1 2 3 4 5 6 7 8 9 10; do
  if ssh -o ConnectTimeout=25 server 'mkdir -p ~/kj-ops/bin && chmod 700 ~/kj-ops' 2>ssh_err.txt; then ok=yes; break; fi
  sleep 10
done
if [ "$ok" != yes ]; then
  # Only a fixed category word is printed, never the SSH text (it can contain the address).
  why="unknown"
  grep -qi "timed out" ssh_err.txt && why="connection timed out"
  grep -qi "refused" ssh_err.txt && why="connection refused"
  grep -qi "permission denied" ssh_err.txt && why="key not accepted"
  grep -qi "host key" ssh_err.txt && why="server identity changed"
  grep -qi "closed\|reset" ssh_err.txt && why="connection closed by server"
  rm -f ssh_err.txt
  echo "::error::${name}: could not log in to the server (${why})."; exit 1
fi
rm -f ssh_err.txt
scp -q scripts/private_run.sh "$job" server:kj-ops/bin/ 2>/dev/null || { echo "::error::${name}: could not copy the job to the server."; exit 1; }
cmd="${PREFIX:-} bash ~/kj-ops/bin/private_run.sh $(q "$name" "$APP_DIR") ~/kj-ops/bin/$(basename "$job") $(q "$@")"
ssh -q server "$cmd" 2>/dev/null | tail -n 1 | tee status.txt
rc=${PIPESTATUS[0]}
{ echo "**$(cat status.txt)**"; } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
exit "$rc"
