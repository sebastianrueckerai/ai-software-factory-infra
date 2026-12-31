#!/usr/bin/env bash
# roll.sh staging|prod DIGEST: asks factoryd to roll deploy/<env> of the
# commit this run built to the image DIGEST. factoryd commits it on the branch
# deploy, which Flux applies. It writes superseded=true to the step's outputs
# when main moved past the commit, and held=true when production is held.
# roll.sh revert staging|prod DIGEST: asks factoryd to take that roll back, and
# writes returned=<digest>, the image that the environment then holds.
# roll.sh judged prod DIGEST: asks factoryd to record that the watch after the roll
# found no fault. factoryd takes such a roll back no more.
# ROLL_NOTE, when set, ends the commit's message. No job holds a login for the
# branch: factory-token belongs to this one job, and factoryd takes the commit
# from its own record of the run. The same ask again gets the same answer, so
# curl asks again on a 5xx answer and on every broken connection: a factoryd that
# restarts costs only time. A refusal (4xx) ends the step.
# Registration seeds this file without the executable bit (the contents API
# writes mode 100644): ci.yml calls it as bash .forgejo/roll.sh.
set -euo pipefail
act=roll
case "${1:-}" in revert | judged)
  act=$1
  shift
  ;;
esac
answer=$(mktemp)
code=$(curl -sS -m 120 --retry 20 --retry-delay 15 --retry-all-errors -o "$answer" -w '%{http_code}' \
  -H "Authorization: Bearer $(cat "$RUN_LOGINS/factory-token")" \
  --data-urlencode "env=$1" --data-urlencode "digest=$2" --data-urlencode "$act=true" --data-urlencode "note=${ROLL_NOTE:-}" \
  "$DEPLOY_URL") || true
cat "$answer"
echo
if [ "$code" != 200 ]; then
  case "$act" in
    roll) ask="to roll $1 to $2" ;;
    revert) ask="to take $1 back from $2" ;;
    judged) ask="to record that $2 is judged good in $1" ;;
  esac
  case "$code" in
    4*) echo "This step asked factoryd $ask. factoryd refused with $code, and $1 stays as it was. The line above says why." ;;
    *) echo "This step asked factoryd $ask. factoryd gave no answer that settles it (HTTP code ${code:-000}), so nobody knows whether $1 changed. The branch deploy shows what $1 holds." ;;
  esac
  exit 1
fi
for flag in superseded held; do
  if grep -q "\"$flag\":true" "$answer"; then echo "$flag=true" >>"${GITHUB_OUTPUT:-/dev/null}"; fi
done
returned=$(sed -nE 's/.*"returned":"(sha256:[0-9a-f]{64})".*/\1/p' "$answer")
if [ -n "$returned" ]; then echo "returned=$returned" >>"${GITHUB_OUTPUT:-/dev/null}"; fi
