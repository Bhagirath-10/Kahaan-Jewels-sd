#!/usr/bin/env bash
# Runs one job on the server and keeps its full output PRIVATE.
#
#   private_run.sh NAME APP_DIR JOB_SCRIPT [job args...]
#
# The job's complete output is saved on the server (~/kj-ops/reports, owner-only)
# and pushed to the branch "ops-reports" of the PRIVATE code repository (the same
# repository the app folder APP_DIR pulls from). Only one status line is printed,
# because the run logs of this public repository are public.
set -u
name="$1"; app_dir="$2"; job="$3"; shift 3

ops="$HOME/kj-ops"
umask 077
mkdir -p "$ops/reports"
stamp=$(TZ=Asia/Kolkata date +%Y-%m-%d_%H%M%S)
month=${stamp:0:7}
out="$ops/reports/${stamp}_${name}.log"

{
  echo "# ${name} — $(TZ=Asia/Kolkata date '+%d %b %Y %H:%M IST')"
  echo
} > "$out"
bash "$job" "$@" >> "$out" 2>&1
rc=$?
echo >> "$out"; echo "exit code: $rc" >> "$out"

# Keep the last 200 local reports.
ls -1t "$ops/reports"/*.log 2>/dev/null | tail -n +201 | xargs -r rm -f

# Publish to the private repository (best effort; never changes the app folder).
saved="on the server only"
remote=$(git -C "$app_dir" remote get-url origin 2>/dev/null || true)
if [ -n "$remote" ]; then
  (
    flock -w 120 9 || exit 1
    repo="$ops/repo"
    if [ ! -d "$repo/.git" ]; then
      git init -q "$repo" && git -C "$repo" remote add origin "$remote"
    fi
    cd "$repo" || exit 1
    git remote set-url origin "$remote"
    if git fetch -q --depth 1 origin ops-reports 2>/dev/null; then
      git checkout -q -B ops-reports FETCH_HEAD
    else
      # The branch is missing on GitHub: start it fresh (never re-push old local history).
      git checkout -q --orphan "ops-new-$$" && git branch -D ops-reports >/dev/null 2>&1
      git branch -m ops-reports
      git rm -rq --cached . 2>/dev/null || true; rm -rf reports
      printf '# Server operation reports\n\nFull output of deploys, log reports and checks, saved by the server automation.\nPrivate: never copy these into the public automation repository.\n' > README.md
      git add README.md
    fi
    mkdir -p "reports/$month"
    cp "$out" "reports/$month/"
    git add "reports/$month/$(basename "$out")"
    git -c user.name="kj-ops" -c user.email="kj-ops@localhost" commit -qm "ops report: ${name} ${stamp}" >/dev/null 2>&1
    git push -q origin ops-reports >/dev/null 2>&1
  ) 9>"$ops/repo.lock" && saved="in the private repository (branch ops-reports)"
fi

if [ "$rc" -eq 0 ]; then status=OK; else status=FAILED; fi
echo "${name}: ${status} — full details saved ${saved}."
exit "$rc"
