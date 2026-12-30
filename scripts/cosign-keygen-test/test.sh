#!/usr/bin/env bash
# End-to-end test of scripts/cosign-keygen.sh against a throwaway OpenBao of
# the cluster's version in docker, kubectl stubbed onto it, so it reaches no
# cluster. A human runs it on a workstation, no workflow does. It needs docker, a
# checkout of the code repository for Dockerfile.runner, and the factory's store
# for cosign (on the local base through BUILDX_BUILDER, README "The images key"):
#   scripts/cosign-keygen-test/test.sh ~/repos/ai-software-factory-code
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
code=${1:?usage: $0 <code checkout>}
t=$(mktemp -d)
mkdir -p "$t/tmp" "$t/code/k8s"
cp "$code/Dockerfile.runner" "$t/code/"
export TMPDIR=$t/tmp PATH="$here/bin:$PATH" BAO_CONTAINER=cosign-keygen-test-$$
# pin quay.io/openbao/openbao
bao_image=quay.io/openbao/openbao:2.7.4@sha256:e4041d79e8d97bb94101afcaf3aee114717f4173ca2c68576ef6c815aaa5475f
# pin docker.io/alpine/k8s
k8s_image=docker.io/alpine/k8s:1.36.8@sha256:6517c2369898a966adf83ec99f44099b88963db7695759ff15dd57266f85b7a2
[ "$(command -v kubectl)" = "$here/bin/kubectl" ] || {
  echo "kubectl is not the test's stub"
  exit 1
}
docker run -d --rm --name "$BAO_CONTAINER" -e BAO_DEV_ROOT_TOKEN_ID=root-test -e BAO_ADDR=http://127.0.0.1:8200 \
  $bao_image server -dev >/dev/null || exit 1
trap 'docker stop "$BAO_CONTAINER" >/dev/null; rm -r "$t"' EXIT
until docker exec "$BAO_CONTAINER" bao status >/dev/null 2>&1; do
  [ -n "$(docker ps -q -f "name=^$BAO_CONTAINER\$")" ] || {
    echo "the throwaway OpenBao does not run"
    exit 1
  }
  sleep 1
done
docker build -q -f "$code/Dockerfile.runner" --target cosign -o "$t/bin" "$code" >/dev/null || exit 1
bao() { docker exec -i -e BAO_TOKEN=root-test "$BAO_CONTAINER" bao "$@"; }
bao secrets enable -path=factory -version=2 kv >/dev/null
version() { bao kv metadata get -mount=factory -format=json "$pair" 2>/dev/null | jq -r .data.current_version; }
# the pair OpenBao holds makes k8s/$pair.pub, checked apart from the script
derives() {
  bao kv get -mount=factory -format=json "$pair" |
    docker run --rm -i --read-only --network none --log-driver none --tmpfs /work:mode=1777 -e HOME=/work -e pair="$pair" \
      -v "$t/code/k8s:/k8s:ro" -v "$t/bin/cosign:/usr/local/bin/cosign:ro" $k8s_image sh -ec '
      j=$(cat)
      COSIGN_PRIVATE_KEY=$(printf "%s" "$j" | jq -r .data.data.private_key) COSIGN_PASSWORD=$(printf "%s" "$j" | jq -r .data.data.password) \
        cosign public-key --key env://COSIGN_PRIVATE_KEY 2>/dev/null | cmp -s - /k8s/$pair.pub'
}
pass=0 fail=0
# case NAME TOKEN WANT_EXIT WANT_LINE WANT_VERSION WANT_PUB(new|same) ARGS...
case_() {
  local name=$1 token=$2 want_rc=$3 want_out=$4 want_version=$5 want_pub=$6; shift 6
  local before rc out why=""
  before=$(cat "$t/code/k8s/$pair.pub" 2>/dev/null)
  out=$(BAO_TOKEN=$token "$here/../cosign-keygen.sh" "$@" "$t/code" 2>&1)
  rc=$?
  [ "$rc" = "$want_rc" ] || why="$why exit $rc, want $want_rc;"
  grep -qxF -- "$want_out" <<<"$out" || why="$why no line [$want_out];"
  [ "$(version)" = "$want_version" ] || why="$why version [$(version)], want [$want_version];"
  if [ "$want_pub" = new ]; then
    { [ "$(cat "$t/code/k8s/$pair.pub")" != "$before" ] && [ "$(head -n1 "$t/code/k8s/$pair.pub")" = '-----BEGIN PUBLIC KEY-----' ] && derives; } ||
      why="$why no new $pair.pub of the stored pair;"
  else
    [ "$(cat "$t/code/k8s/$pair.pub" 2>/dev/null)" = "$before" ] || why="$why $pair.pub changed;"
  fi
  [ -z "$(ls -A "$TMPDIR")" ] || why="$why left $(ls -A "$TMPDIR") in TMPDIR;"
  # cosign's own program holds the words
  ! grep -rqs --exclude-dir=bin "PRIVATE KEY" "$t" || why="$why a private key in a file;"
  if [ -z "$why" ]; then
    pass=$((pass + 1))
    echo "PASS $name"
  else
    fail=$((fail + 1))
    printf 'FAIL %s:%s\n%s\n' "$name" "$why" "$out"
  fi
}
pair=images-cosign
case_ fresh root-test 0 "cosign-keygen: factory/images-cosign written to OpenBao and checked; its public half is $t/code/k8s/images-cosign.pub" 1 new
case_ exists-without-rotate root-test 1 "cosign-keygen: OpenBao holds factory/images-cosign already; --rotate replaces it" 1 same
case_ rotate root-test 0 "cosign-keygen: factory/images-cosign written to OpenBao and checked; its public half is $t/code/k8s/images-cosign.pub" 2 new --rotate
case_ token-refused wrong-token 1 "cosign-keygen: cannot read factory/images-cosign (OpenBao sealed, the token refused, or no mount factory)" 2 same --rotate
echo "pass=$pass fail=$fail"
[ "$fail" = 0 ]
