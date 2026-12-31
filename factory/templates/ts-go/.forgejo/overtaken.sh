#!/usr/bin/env bash
# overtaken.sh staging|prod DIGEST: ends with 0 and says so when main moved past
# this run's commit and the environment holds another image than DIGEST. Then the
# newest run of main rolls and judges its own image, and nothing is left for this
# run to judge. Registration seeds this file without the executable bit, as roll.sh.
set -euo pipefail
repository=$FORGEJO_SERVER_URL/$FORGEJO_REPOSITORY.git
auth=$(printf 'x-access-token:%s' "$FORGEJO_TOKEN" | base64 -w0)
export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader GIT_CONFIG_VALUE_0="Authorization: Basic $auth"
main=$(git ls-remote "$repository" refs/heads/main | cut -f1)
git fetch -q --no-tags --depth 1 "$repository" deploy
if [ "$main" = "$GITHUB_SHA" ] || git show FETCH_HEAD:"deploy/$1/kustomization.yaml" | grep -c "^ *digest: $2\$" >/dev/null; then
  exit 1
fi
echo "Main moved past this commit, and $1 no longer holds this image. The newest run of main rolls and judges its own image."
