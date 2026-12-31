#!/usr/bin/env bash
# wait.sh staging|prod DIGEST [COMMIT]: waits until the environment runs DIGEST,
# at most ROLLOUT_SECONDS (ci.yml). COMMIT is the one that built DIGEST: factoryd
# records its deploy. When a newer run overtook this one (overtaken.sh), the step's
# output is superseded=true. The factory answers an entry rollout_not_ready while no pod
# of the namespace's Deployments runs the digest or its rollout goes on.
# Registration seeds this file without the executable bit, as roll.sh.
set -uo pipefail
env=$1 digest=$2
case "$env" in
  staging) namespace='[[index .Namespaces "deploy/staging"]]' ;;
  prod) namespace='[[index .Namespaces "deploy/prod"]]' ;;
esac
token=$(cat "$RUN_LOGINS/factory-token")
url="$FACTORY_URL/projects/[[.Name]]/alerts?namespace=$namespace&digest=$digest&commit=${3:-}"
answer=$(mktemp)
deadline=$(($(date +%s) + ROLLOUT_SECONDS))
while :; do
  code=$(curl -sS -m 30 -o "$answer" -w '%{http_code}' -H "Authorization: Bearer $token" "$url") || code=""
  if [ "$code" != 200 ]; then
    waiting="the factory answered ${code:-nothing} at $url: $(head -c 500 "$answer")"
  elif waiting=$(node -e 'for (const a of JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))) if (a.name === "rollout_not_ready") console.log(a.summary)' "$answer" 2>&1); then
    if [ -z "$waiting" ]; then
      echo "$env runs $digest"
      exit 0
    fi
  else
    waiting="the factory's answer is not JSON: $waiting"
  fi
  if [ "$(date +%s)" -ge "$deadline" ]; then
    if bash .forgejo/overtaken.sh "$env" "$digest"; then
      echo "superseded=true" >>"$GITHUB_OUTPUT"
      exit 0
    fi
    echo "$env does not run $digest, or its rollout is not ready, after $((ROLLOUT_SECONDS / 60)) minutes:"
    echo "$waiting"
    exit 1
  fi
  sleep 10
done
