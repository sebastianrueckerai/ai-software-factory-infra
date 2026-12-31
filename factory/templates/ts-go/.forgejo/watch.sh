#!/usr/bin/env bash
# watch.sh staging|prod DIGEST SECONDS: judges the image DIGEST, which this run
# rolled in the environment. It watches the environment for SECONDS and then says
# whether the roll holds. SECONDS count from the environment's newest roll of
# this run. A fault is an alert that began after the run first rolled the
# environment, or a rollout that is not ready for ROLLOUT_SECONDS (ci.yml)
# without a break. A watch can break off and judge nothing. The watch of a later
# attempt then counts every alert that began since that first roll, however long
# ago the roll was.
# A fault goes to the step's outputs as fault=<text>, and the step ends green,
# since Forgejo passes no output of a failed job. Without a fault the output is
# clear=true.
# An alert from before the roll is no fault of the image. It keeps staging's
# image from prod, and prod's watch passes over it: the image can be the one
# that ends it. The time of the first roll comes from the branch deploy, so a job
# that runs again still knows an alert that its earlier attempt raised.
# When a newer run overtook this one (overtaken.sh), it writes neither.
# Registration seeds this file without the executable bit, as roll.sh.
set -euo pipefail
env=$1 digest=$2 seconds=$3
case "$env" in
  staging) namespace='[[index .Namespaces "deploy/staging"]]' ;;
  prod) namespace='[[index .Namespaces "deploy/prod"]]' ;;
esac
repository=$FORGEJO_SERVER_URL/$FORGEJO_REPOSITORY.git
auth=$(printf 'x-access-token:%s' "$FORGEJO_TOKEN" | base64 -w0)
token=$(cat "$RUN_LOGINS/factory-token")
answer=$(mktemp)
url="$FACTORY_URL/projects/[[.Name]]/alerts?namespace=$namespace&digest=$digest&commit=$GITHUB_SHA"

GIT_TERMINAL_PROMPT=0 GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader GIT_CONFIG_VALUE_0="Authorization: Basic $auth" \
  git fetch -q --no-tags --depth 50 "$repository" deploy
rolls=$(git log --format='%ct %s' FETCH_HEAD | sed -nE "s/^([0-9]+) Roll $env to ${GITHUB_SHA::7}\$/\1/p")
start=$(date +%s)
newest=$(sed -n 1p <<<"$rolls") rolled=$(tail -n 1 <<<"$rolls")
newest=${newest:-$start} rolled=${rolled:-$start}

# read_alerts prints one word and the alerts it stands for: fresh (began after
# the roll), late (the rollout is not ready), old (began before the roll), clear
read_alerts() {
  local code
  code=$(curl -sS -m 30 -o "$answer" -w '%{http_code}' -H "Authorization: Bearer $token" "$url") || code=""
  if [ "$code" != 200 ]; then
    echo "the factory answered ${code:-nothing} at $url, so the watch reads again" >&2
    return 0
  fi
  node -e '
    const list = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const late = list.filter((a) => a.name === "rollout_not_ready");
    const alerts = list.filter((a) => a.name !== "rollout_not_ready");
    const fresh = alerts.filter((a) => !a.since || Date.parse(a.since) >= process.argv[2] * 1000);
    const [word, found] = fresh.length ? ["fresh", fresh] : late.length ? ["late", late] : alerts.length ? ["old", alerts] : ["clear", []];
    const text = found.map((a) => a.name + ": " + a.summary).join(", ").replace(/\s+/g, " ");
    console.log(word, [...text].slice(0, 250).join(""));
  ' "$answer" "$rolled" || echo "the factory's answer is no JSON list, so the watch reads again" >&2
}

end=$((newest + seconds))
if [ "$end" -lt "$start" ]; then end=$start; fi
late=''
while :; do
  now=$(date +%s)
  state=$(read_alerts)
  case "$state" in
    fresh*) break ;;
    late*)
      if bash .forgejo/overtaken.sh "$env" "$digest"; then exit 0; fi
      late=${late:-$now}
      if [ $((now - late)) -ge "$ROLLOUT_SECONDS" ]; then break; fi
      ;;
    old* | clear*)
      late=''
      if [ "$now" -ge "$end" ]; then break; fi
      ;;
    *) late='' ;;
  esac
  if [ "$now" -ge $((end + ROLLOUT_SECONDS)) ]; then
    state=''
    break
  fi
  # factoryd serves one answer for 30 seconds
  sleep 45
done

if [ "${state%% *}" != clear ] && bash .forgejo/overtaken.sh "$env" "$digest"; then exit 0; fi

found=${state#* }
case "$env $state" in
  *" fresh "*) fault="an alert began in $env after its roll: $found" ;;
  *" late "*) fault="the image was not ready in $env for $((ROLLOUT_SECONDS / 60)) minutes: $found" ;;
  "staging old "*)
    echo "An alert that began before this run's roll still fires in staging, so prod stays: $found"
    echo "The run keeps this roll, since the roll did not cause the alert. End the alert, then run the job staging again."
    exit 1
    ;;
  *" old "* | *" clear"*)
    echo "$env runs $digest, and no alert began after its roll"
    echo "clear=true" >>"$GITHUB_OUTPUT"
    exit 0
    ;;
  *)
    echo "The factory gave no answer that judges $env, so nobody knows whether the image holds."
    exit 1
    ;;
esac
echo "The roll of $env does not hold: $fault. The job revert takes it back and ends this run red."
echo "fault=$fault" >>"$GITHUB_OUTPUT"
