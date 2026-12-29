#!/usr/bin/env bash
# Makes the images key pair, which signs project images (README "Image
# signing"), and writes its private half and password to OpenBao as
# factory/images-cosign.
# Both exist only in the tmpfs of a throwaway container (read-only root,
# no network, no log) and go by pipe into `bao kv put` in openbao-0; a
# second such container reads them back by pipe and checks they make the
# public half, the one file written: <code checkout>/k8s/images-cosign.pub.
# Refuses over an existing pair unless --rotate. cosign comes from the
# checkout's Dockerfile.runner (stage cosign), which reads the factory's store:
# on the local base set BUILDX_BUILDER to a builder in its network (README "The
# images key"). jq and the shell come from a line of its upstream-images.txt, at
# the upstream, since a workstation holds no login to the store. Reads BAO_TOKEN (the root
# token) from the environment; it goes over stdin, never into an argument,
# and nothing prints it.
#   set -a; . ~/repos/ai-software-factory/.env.seed; set +a
#   BAO_TOKEN="$OPENBAO_ROOT_TOKEN" scripts/cosign-keygen.sh [--rotate] <code checkout>
set -euo pipefail
: "${BAO_TOKEN:?set BAO_TOKEN to the OpenBao root token}"
rotate=false name=images-cosign
if [ "${1:-}" = --rotate ]; then
  rotate=true
  shift
fi
code=${1:?usage: BAO_TOKEN=<root token> $0 [--rotate] <code checkout>}
[ -f "$code/Dockerfile.runner" ] && [ -d "$code/k8s" ] || {
  echo "cosign-keygen: $code is no checkout of the code repository"; exit 1
}
out=$(mktemp -d)
trap '[ $? = 0 ] || echo "cosign-keygen: failed; $code/k8s/$name.pub untouched"; rm -r "$out"' EXIT
# <script>: runs it in openbao-0 with the token, this function's stdin after
# it. The script reads that stdin from a pipe in the pod, filled once the
# exec stream has ended: bao reading the stream itself reads EOF for input
# that arrives after it started (kubectl 1.33, Kubernetes 1.37, 2026-10-15).
in_bao() {
  {
    printf '%s\n' "$BAO_TOKEN"
    cat
  } | kubectl -n platform exec -i openbao-0 -- sh -c \
    "name=$name; IFS= read -r BAO_TOKEN; export BAO_TOKEN; in=\$(cat); printf '%s' \"\$in\" | { $1; }"
}
state=$(in_bao 'if err=$(bao kv metadata get -mount=factory $name 2>&1 >/dev/null); then echo exists
  else case $err in *"No value found"*) echo none ;; *) printf "%s\n" "$err" >&2 ;; esac; fi' </dev/null)
case $state in
  none) ;;
  exists) $rotate || {
    echo "cosign-keygen: OpenBao holds factory/$name already; --rotate replaces it"; exit 1
  } ;;
  *)
    echo "cosign-keygen: cannot read factory/$name (OpenBao sealed, the token refused, or no mount factory)"; exit 1
    ;;
esac
docker build -q -f "$code/Dockerfile.runner" --target cosign -o "$out" "$code" >/dev/null
# pin docker.io/alpine/k8s
img=docker.io/alpine/k8s:1.36.8@sha256:6517c2369898a966adf83ec99f44099b88963db7695759ff15dd57266f85b7a2
run=(docker run --rm --read-only --network none --log-driver none --user "$(id -u):$(id -g)"
  --tmpfs /work:mode=1777 -e HOME=/work -w /work -v "$out/cosign:/usr/local/bin/cosign:ro")
"${run[@]}" -v "$out:/out" $img sh -ec '
  COSIGN_PASSWORD=$(od -An -tx1 -N32 /dev/urandom | tr -d " \n"); export COSIGN_PASSWORD
  cosign generate-key-pair --output-key-prefix cosign >/dev/null 2>&1
  cp cosign.pub /out/
  jq -n --rawfile k cosign.key "{private_key: \$k, password: env.COSIGN_PASSWORD}"' |
  in_bao 'bao kv put -mount=factory $name - >/dev/null'
in_bao 'bao kv get -mount=factory -format=json $name' </dev/null |
  "${run[@]}" -i -v "$out:/out:ro" $img sh -ec '
  j=$(cat)
  COSIGN_PRIVATE_KEY=$(printf "%s" "$j" | jq -r .data.data.private_key) COSIGN_PASSWORD=$(printf "%s" "$j" | jq -r .data.data.password) \
    cosign public-key --key env://COSIGN_PRIVATE_KEY 2>/dev/null | cmp -s - /out/cosign.pub'
cp "$out/cosign.pub" "$code/k8s/$name.pub"
echo "cosign-keygen: factory/$name written to OpenBao and checked; its public half is $code/k8s/$name.pub"
