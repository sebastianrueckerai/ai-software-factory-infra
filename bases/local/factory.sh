#!/bin/sh
# The factory's parts on the trial instance and one card through them, run
# by bases/local/base inside the trial's network (bases/local/shell): there
# the store's name is the trial's own node, which serves a certificate of the
# trial's CA. The live base is only read, on the host's network (live()):
# the commit its factory runs, its store, and its registry read login.
#   factory  the parts on the node layer: Postgres, Forgejo, the store seeded
#            from the live store, Flux on clusters/trial, OpenBao, Temporal,
#            LiteLLM with the fake provider, the gateway, factoryd
#   card     one issue in the demo project, followed to its merge
#   check    every part healthy, and nothing of the live factory named
#   nodes stop|bad|good  on trial3, whose tree node-tree made: Talos, and with
#            good Kubernetes, by the factory's card and the job node-update
#   flux kustomize|helm|good|kinds  on trial3, which runs an older Flux: a move
#            to the lists' one by the factory's card. kustomize and helm: that
#            controller is ready and reconciles nothing. kinds: to a Flux that
#            stores its kinds in a new version, and that crashes
#   part-guard PART [OLD NEW [CHART]]
#            the job k8s/platform/part-guard on one part: a backup, the part's
#            data broken, the restore. With two image tags the part first moves
#            from OLD, which must run, to NEW, by a commit that Flux applies,
#            and its chart to version CHART. base-layer: a backup alone, and
#            where its three pieces lie
set -eu
# the image's Python, which has PyYAML, before the home directory's
export PATH="/usr/bin:$PATH"
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
code=$HOME/repos/ai-software-factory-code
STATE=$HOME/factory-${INSTANCE:-trial}
R=$STATE/render
TOOLS_ENV=$STATE/tools.env SEED_ENV=$STATE/seed.env
SSL_CERT_FILE=$STATE/ca.crt
export TOOLS_ENV SEED_ENV SSL_CERT_FILE CURL_CA_BUNDLE="$SSL_CERT_FILE" GIT_SSL_CAINFO="$SSL_CERT_FILE"
crane=$(go env GOPATH)/bin/crane
[ -x "$crane" ] || {
  echo "no $crane: go install github.com/google/go-containerregistry/cmd/crane@latest" >&2; exit 1
}
FJ=https://git.aisoftwarefactory.world
say() { echo "== $(date +%T) trial: $*"; }
die() {
  echo "trial: $*" >&2; exit 1
}
var() { sed -n "s/^$1=//p" "$SEED_ENV" | tail -1; }
fj() { curl -fsS -u "factory-admin:$(var FORGEJO_FACTORY_ADMIN_PASSWORD)" -H 'Content-Type: application/json' "$@"; }
status() { curl -sS -o /dev/null -w '%{http_code}' -u "factory-admin:$(var FORGEJO_FACTORY_ADMIN_PASSWORD)" "$@"; }
live() {
  docker run --rm --network host --add-host git.aisoftwarefactory.world:127.0.0.1 \
    --user "$(id -u):$(id -g)" -e HOME="$HOME" -e DOCKER_CONFIG="$STATE/live" -v "$HOME:$HOME" \
    -v /usr/local/bin/kubectl:/usr/local/bin/kubectl:ro -v "$crane:/usr/local/bin/crane:ro" \
    factory-local-tools:2 "$@"
}
lk() { live kubectl --kubeconfig "$HOME/factory-local/kubeconfig" "$@"; }
# the documents of a rendering by kind and name (regular expressions)
pick() {
  python3 - "$@" <<'PY'
import re, sys, yaml
f, kind, name = sys.argv[1:4]
docs = [d for d in yaml.safe_load_all(open(f)) if d and re.fullmatch(kind, d['kind']) and re.fullmatch(name, d['metadata']['name'])]
yaml.safe_dump_all(docs, sys.stdout)
PY
}
psql() { kubectl -n platform exec -i sf-cluster-1 -c postgres -- psql -qtA "$@"; }
# <name> <seed env's password variable> [<ALTER ROLE clause>]: the login role, created once, then the clause applied each run; CNPG's Database CR cannot make it
role() {
  if [ "$(psql -c "SELECT 1 FROM pg_roles WHERE rolname = '$1'")" != 1 ]; then
    printf '\\set pw %s\n' "$(var "$2")"
    echo "CREATE ROLE $1 LOGIN PASSWORD :'pw';"
  fi
  [ -z "${3:-}" ] || echo "ALTER ROLE $1 $3;"
}

# clusters/trial and the live factory's code at the commit it runs, as Flux
# renders them
render() {
  mkdir -p "$R"
  kubectl kustomize "$repo/clusters/trial/platform" >"$R/platform.yaml"
  kubectl kustomize "$repo/clusters/trial" >"$R/flux.yaml"
  # the commit the live factory ran at the trial's first build, kept after
  if [ ! -s "$R/code-commit" ]; then
    rev=$(lk -n flux-system get gitrepository factory-code -o jsonpath='{.status.artifact.revision}')
    echo "${rev#*sha1:}" >"$R/code-commit"
  fi
  commit=$(cat "$R/code-commit")
  git -C "$code" cat-file -e "$commit^{commit}" 2>/dev/null || live git -C "$code" fetch -q origin main
  git -C "$code" cat-file -e "$commit^{commit}" || die "$code lacks $commit, the live factory's commit"
  rm -rf "$R/code"
  mkdir -p "$R/code"
  git -C "$code" archive "$commit" k8s | tar -x -C "$R/code"
  python3 - "$R/flux.yaml" >"$R/code/kustomization.yaml" <<'PY'
import sys, yaml
k = next(d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d['kind'] == 'Kustomization' and d['metadata']['name'] == 'factory')
yaml.safe_dump({'resources': ['k8s'], 'patches': k['spec'].get('patches', [])}, sys.stdout)
PY
  kubectl kustomize "$R/code" >"$R/code.yaml"
  refuse "$R/platform.yaml" "$R/flux.yaml" "$R/code.yaml"
}

# No rendering for the trial may name a live bucket, the live database
# archive, the GitHub mirror or the live object storage. An archive of the
# trial's own (bases/local/backups) has another store's name. The names are the
# pattern in live-names, which the repository's check reads too.
refuse() {
  found=0
  grep -nE -f "$here/live-names" "$@" || found=$?
  # 1 is no hit, and 2 is a file that grep cannot read
  [ "$found" = 1 ] || die "the lines above name the live factory's storage or mirror, or a file cannot be read: refused"
}

# Every provider key the trial holds is its dummy, and no mirror token.
dummies() {
  for s in platform/litellm-zai/ZAI_CODING_KEY platform/litellm-qwen/ALIBABA_CLOUD_KEY factory/gateway-tool-keys/FIRECRAWL_KEY \
    factory/gateway-tool-keys/REPLICATE_KEY factory/gateway-tool-keys/FAL_AI_KEY factory/gateway-tool-keys/TYPESAFE_AI_KEY \
    factory/hetzner-ci/token factory/hetzner-agent/token platform/cloudflare-dns-token/api-token; do
    ns=${s%%/*} rest=${s#*/}
    v=$(kubectl -n "$ns" get secret "${rest%/*}" -o "jsonpath={.data.${rest#*/}}" | base64 -d)
    [ "$v" = trial-dummy ] || die "secret $s is not the trial's dummy: refused"
  done
  [ -z "$(kubectl -n platform get secret litellm-openai -o 'jsonpath={.data.OPENAI_API_KEY}')" ] ||
    die "secret platform/litellm-openai holds a key: refused"
  ! kubectl -n forgejo get secret github-mirror >/dev/null 2>&1 || die "secret forgejo/github-mirror exists: refused"
}

# the seed's environment: dummies for every outside key, fresh passwords,
# and the key pair of the trial's own S3
envs() {
  [ -f "$SEED_ENV" ] && return
  (
    umask 077
    for k in ZAI_CODING_KEY ALIBABA_CLOUD_KEY FIRECRAWL_KEY REPLICATE_KEY FAL_AI_KEY TYPESAFE_AI_KEY HETZNER_CI_KEY HETZNER_AGENT_KEY CLOUDFLARE_DNS_TOKEN; do
      echo "$k=trial-dummy"
    done >"$TOOLS_ENV"
    echo "HETZNER_S3_ACCESS_KEY_ID=trial$(openssl rand -hex 8)" >>"$TOOLS_ENV"
    echo "HETZNER_S3_SECRET_ACCESS_KEY=$(openssl rand -hex 24)" >>"$TOOLS_ENV"
    for k in SF_PG_APP_PASSWORD SF_PG_FORGEJO_PASSWORD SF_PG_LITELLM_PASSWORD SF_PG_TEMPORAL_PASSWORD SF_PG_GATEWAY_PASSWORD \
      SF_PG_FACTORY_READER_PASSWORD \
      FORGEJO_SECRET_KEY FORGEJO_ADMIN_PASSWORD FORGEJO_BOT_PASSWORD FORGEJO_WEBHOOK_SECRET SIGNOZ_ADMIN_PASSWORD; do
      echo "$k=$(openssl rand -hex 24)"
    done >"$SEED_ENV"
    echo "LITELLM_MASTER_KEY=sk-$(openssl rand -hex 24)" >>"$SEED_ENV"
  )
}

seed() { bash "$repo/scripts/seed-secrets.sh" >"$R/seed.log" 2>&1 || {
  tail -20 "$R/seed.log"
  die "scripts/seed-secrets.sh failed"
}; }

# the edge's certificates from the trial's CA, and the CA for cert-manager
# and Flux
certs() {
  for host in git console; do
    s=$host-aisoftwarefactory-world-tls
    kubectl -n forgejo get secret "$s" >/dev/null 2>&1 && continue
    t=$(mktemp -d)
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$host.aisoftwarefactory.world" \
      -addext "subjectAltName=DNS:$host.aisoftwarefactory.world" -keyout "$t/k" -out "$t/csr" 2>/dev/null
    openssl x509 -req -in "$t/csr" -CA "$STATE/ca.crt" -CAkey "$STATE/ca.key" -days 30 -copy_extensions copy -out "$t/c" 2>/dev/null
    kubectl -n forgejo create secret tls "$s" --cert "$t/c" --key "$t/k" >/dev/null
    rm -r "$t"
  done
  kubectl -n platform create secret tls trial-ca --cert "$STATE/ca.crt" --key "$STATE/ca.key" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl create namespace flux-system --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n flux-system create secret generic trial-ca --from-file=ca.crt="$STATE/ca.crt" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

# A release by hand from the chart and values its HelmRelease names, as on a
# rebuild (docs/reseed-runbook.md); Flux takes the release over
release() {
  ns=$(pick "$R/platform.yaml" HelmRelease "$1" | sed -n 's/^  targetNamespace: //p')
  helm -n "$ns" status "$1" >/dev/null 2>&1 && return
  oci=$(pick "$R/platform.yaml" OCIRepository "$1")
  url=$(printf "%s" "$oci" | sed -n 's|^  url: oci://||p') digest=$(printf "%s" "$oci" | grep -o 'sha256:[0-9a-f]*')
  layer=$(live crane manifest "$url@$digest" | jq -r '.layers[] | select(.mediaType | endswith("helm.chart.content.v1.tar+gzip")) | .digest')
  live crane blob "$url@$layer" >"$R/$1.tgz"
  pick "$R/platform.yaml" HelmRelease "$1" | python3 -c 'import sys, yaml; yaml.safe_dump(yaml.safe_load(sys.stdin)["spec"]["values"], sys.stdout)' >"$R/$1-values.yaml"
  helm install "$1" "$R/$1.tgz" -n "$ns" -f "$R/$1-values.yaml" --wait --timeout 15m >/dev/null
}

account() { # <login> [password variable]: made when missing
  [ "$(status "$FJ/api/v1/users/$1")" = 200 ] && return
  P=$(if [ -n "${2:-}" ]; then var "$2"; else openssl rand -hex 24; fi) jq -n --arg u "$1" \
    '{username: $u, email: ($u + "@factory.local"), password: $ENV.P, must_change_password: false}' |
    fj -o /dev/null -X POST "$FJ/api/v1/admin/users" -d @-
}
token() { # <user> <name> <scopes json> [repositories json]: prints a fresh token
  for id in $(fj "$FJ/api/v1/users/$1/tokens?sudo=$1" | jq -r --arg n "$2" '.[] | select(.name == $n) | .id'); do
    fj -o /dev/null -X DELETE "$FJ/api/v1/users/$1/tokens/$id?sudo=$1"
  done
  jq -n --arg n "$2" --argjson s "$3" --argjson r "${4:-[]}" '{name: $n, scopes: $s} + (if $r == [] then {} else {repositories: $r} end)' |
    fj -X POST "$FJ/api/v1/users/$1/tokens?sudo=$1" -d @- | jq -r .sha1
}
minted() { # <name> <user> <token name> <scopes json> [repositories json]: secret factory/<name> once
  kubectl -n factory get secret "$1" >/dev/null 2>&1 && return
  n=$1; shift
  kubectl -n factory create secret generic "$n" --from-literal=token="$(token "$@")" >/dev/null
}

# <user> <dir> <git arguments>: with only this helper, as a configured
# one would store the trial's login
g() {
  u=$1 d=$2; shift 2
  v=FORGEJO_$(echo "$u" | tr a-z- A-Z_)_PASSWORD
  git -C "$d" -c credential.helper= -c "credential.helper=!f() { echo username=$u; sed -n 's/^$v=/password=/p' '$SEED_ENV' | tail -1; }; f" "$@"
}
# as factory-admin until main is protected (logins), then as the
# controller, as on the live base
protected() { [ "$(status "$FJ/api/v1/repos/$1/branch_protections/main")" = 200 ]; }
push() {
  if protected "$2"; then u=controller; else u=factory-admin; fi
  g $u "$1" push -q --no-verify "$FJ/$2.git" "$3:refs/heads/main"
}

moves_nodes() { grep -qsx 'template: demo' "$repo/factory/projects/canary.yaml"; }

# org sf's repositories: the live factory's code at its commit, once, and
# this tree, where the demo project takes the load test's place, at every
# run; then the document repository
repos() {
  [ "$(status "$FJ/api/v1/orgs/sf")" = 200 ] || fj -o /dev/null -X POST "$FJ/api/v1/orgs" -d '{"username":"sf","visibility":"private"}'
  for r in ai-software-factory-code:main:false ai-software-factory-infra:main:false ai-software-factory:master:true; do
    n=${r%%:*} b=${r#*:}
    b=${b%:*}
    [ "$(status "$FJ/api/v1/repos/sf/$n")" = 200 ] ||
      fj -o /dev/null -X POST "$FJ/api/v1/orgs/sf/repos" -d "{\"name\":\"$n\",\"private\":true,\"auto_init\":${r##*:},\"default_branch\":\"$b\"}"
  done
  protected sf/ai-software-factory-code ||
    push "$code" sf/ai-software-factory-code "$(cat "$R/code-commit")"
  idx=$R/index
  rm -f "$idx"
  GIT_INDEX_FILE=$idx git -C "$repo" add -A
  if [ -n "${FACTORY_CONFIG:-}" ]; then
    GIT_INDEX_FILE=$idx git -C "$repo" rm -r -q --cached factory
    GIT_INDEX_FILE=$idx git -C "$repo" read-tree --prefix=factory/ "$FACTORY_CONFIG:factory"
  fi
  for f in $(cd "$repo" && "$here/trial-projects"); do GIT_INDEX_FILE=$idx git -C "$repo" update-index --force-remove "$f"; done
  add() { GIT_INDEX_FILE=$idx git -C "$repo" update-index --add --cacheinfo "$3,$(git -C "$repo" hash-object -w "$1"),$2"; }
  add "$here/demo/project.yaml" factory/projects/demo.yaml 100644
  # the live factory moves the parts of its cluster by the routine update and
  # tests each move by a card of the project canary; a trial has both only in the
  # tree that node-tree made
  f=factory/projects/ai-software-factory-infra.yaml
  moves_nodes || GIT_INDEX_FILE=$idx git -C "$repo" show ":$f" | python3 -c '
import sys, yaml
schema = sys.stdin.readline()
p = yaml.safe_load(sys.stdin)
if p.pop("parts", None):
    p["routines"] = [r for r in p.get("routines", []) if r.get("pass") != "update"]
print(schema + yaml.safe_dump(p), end="")' >"$R/infra-project.yaml"
  moves_nodes || add "$R/infra-project.yaml" "$f" 100644
  (cd "$here/demo/template" && find . -type f | sed 's|^\./||') | while read -r f; do
    mode=100644
    [ ! -x "$here/demo/template/$f" ] || mode=100755
    add "$here/demo/template/$f" "factory/templates/demo/$f" $mode
  done
  tree=$(GIT_INDEX_FILE=$idx git -C "$repo" write-tree)
  rm -f "$idx"
  # main is protected: a new tree goes on top of the trial's main
  parent=HEAD
  if [ "$(status "$FJ/api/v1/repos/sf/ai-software-factory-infra/branches/main")" = 200 ]; then
    g factory-admin "$repo" fetch -q "$FJ/sf/ai-software-factory-infra.git" main
    parent=FETCH_HEAD
  fi
  [ "$(git -C "$repo" rev-parse "$parent^{tree}")" = "$tree" ] ||
    push "$repo" sf/ai-software-factory-infra "$(git -C "$repo" commit-tree "$tree" -p "$parent" -m "trial: this tree with the demo project")"
}

# what a rebuild's restore and its hand-minted tokens hold on the live base
logins() {
  for r in sf/ai-software-factory-code sf/ai-software-factory-infra; do
    [ "$(status "$FJ/api/v1/repos/$r/branch_protections/main")" = 200 ] ||
      fj -o /dev/null -X POST "$FJ/api/v1/repos/$r/branch_protections" \
        -d '{"rule_name":"main","enable_push":true,"enable_push_whitelist":true,"push_whitelist_usernames":["controller"]}'
  done
  account factory-agent FORGEJO_BOT_PASSWORD
  account factory-projects
  account factory-ci
  fj -o /dev/null -X PUT "$FJ/api/v1/repos/sf/ai-software-factory-code/collaborators/factory-agent" -d '{"permission":"write"}'
  owners=$(fj "$FJ/api/v1/orgs/sf/teams" | jq -r '.[] | select(.name == "Owners") | .id')
  # the human of the live base owns org sf; factory-ci's runner API demands the owner
  for u in sebastian factory-ci; do fj -o /dev/null -X PUT "$FJ/api/v1/teams/$owners/members/$u"; done
  minted forgejo-projects factory-projects factory-projects '["write:repository"]'
  minted forgejo-ci-registrar factory-ci forgejo-ci-registrar '["write:repository"]' '[{"owner":"sf","name":"ai-software-factory-code"}]'
  minted forgejo-ci-org-read factory-ci forgejo-ci-org-read '["read:organization"]'
  # the trial's build machines are its container's agent, as on the live base;
  # trial3 has none
  machines=none
  [ ! -s "$STATE/build-machines.token" ] || machines=local
  kubectl -n factory create configmap cluster-facts --from-literal=node_public_ips=10.0.1.10/32 \
    --from-literal=build_machines=$machines --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  [ $machines = none ] || kubectl -n factory create secret generic local-build-machines --from-file=token="$STATE/build-machines.token" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

# the logins of the two stores: the trial's own and the live one's read login
store_login() {
  export DOCKER_CONFIG="$STATE/trial-docker"
  mkdir -p "$DOCKER_CONFIG" "$STATE/live" "$STATE/store"
  var FORGEJO_FACTORY_ADMIN_PASSWORD | "$crane" auth login git.aisoftwarefactory.world -u factory-admin --password-stdin >/dev/null 2>&1
  (
    umask 077
    lk -n factory get secret forgejo-registry-read -o 'jsonpath={.data.token}' | base64 -d |
      jq -Rn '{auths: {"git.aisoftwarefactory.world": {auth: ("factory-registry-read:" + input | @base64)}}}' >"$STATE/live/config.json"
  )
}
store_logout() {
  rm -rf "${STATE:?}/live" "${STATE:?}/store" "${STATE:?}/trial-docker"
  unset DOCKER_CONFIG
}
# <path> <digest>: from the live store into the trial's, or from the maker for
# an outside image that the live store lacks; fails when neither has it
copy_image() {
  ref=git.aisoftwarefactory.world/$1 out=$STATE/store/$(echo "$1" | tr / _)
  [ "$("$crane" digest "$ref@$2" 2>/dev/null)" != "$2" ] || return 0
  from=$ref@$2
  if ! live crane manifest "$from" >/dev/null 2>&1; then
    from=${1#upstream/}@$2
    if [ "$from" = "$1@$2" ] || ! live crane manifest "$from" >/dev/null 2>&1; then
      echo "not in the live store: $1@$2"
      return 1
    fi
  fi
  rm -rf "${out:?}"
  live crane pull --format oci "$from" "$out" 2>>"$R/crane.log"
  "$crane" push "$out" "$ref:trial-$(echo "${2#sha256:}" | cut -c1-12)" >/dev/null 2>>"$R/crane.log"
  rm -rf "${out:?}"
  [ "$("$crane" digest "$ref@$2")" = "$2" ] || die "$ref@$2: the copy's digest differs"
  echo "copied $1@$2"
}

# <file>: a chart archive, as copy_image copies an image
copy_chart() {
  [ "$(status "$FJ/api/packages/upstream/helm/$1")" != 200 ] || return 0
  out=$STATE/store/$1
  live curl -fsS -o "$out" "$FJ/api/packages/upstream/helm/$1" || case $1 in
    temporal-*) live curl -fsSL -o "$out" "https://github.com/temporalio/helm-charts/releases/download/${1%.tgz}/$1" ;;
    *) false ;;
  esac || die "neither the live store nor the maker has the chart $1"
  fj -o /dev/null -X POST --upload-file "$out" "$FJ/api/packages/upstream/helm/api/charts"
  rm -f "$out"
  echo "copied chart $1"
}

# The trial's store gets what its renderings name, copied by digest from the
# live store with its read login: the outside images and charts by their pin
# markers, the factory's own images of the live commit, and the charts of
# the store's Helm repository, and the two files the build VMs read. A digest
# the live store lacks is left to the node's pull at its upstream.
store() {
  python3 - "$R" "$repo/k8s/platform" "$repo/clusters" >"$R/store.txt" <<'PY'
import pathlib, re, sys, yaml
pins = {}
for root in sys.argv[2:]:
    for p in pathlib.Path(root).rglob('*.yaml'):
        name = None
        for line in p.read_text().splitlines():
            m = re.search(r'# pin (\S+)', line)
            d = re.search(r'sha256:[0-9a-f]{64}', line)
            if m:
                name = m.group(1)
            elif d and name:
                pins[d.group(0)] = name
            elif not line.lstrip().startswith('#'):
                name = None
text = ''.join(open(f'{sys.argv[1]}/{f}.yaml').read() for f in ('platform', 'code'))
for d in sorted(set(re.findall(r'sha256:[0-9a-f]{64}', text))):
    sf = re.findall(r'git\.aisoftwarefactory\.world/(sf/[a-z0-9-]+)@' + d, text)
    if d in pins:
        print('image', f'upstream/{pins[d]}', d)
    elif sf:
        print('image', sf[0], d)
for doc in yaml.safe_load_all(open(f'{sys.argv[1]}/platform.yaml')):
    c = doc and doc['kind'] == 'HelmRelease' and doc['spec'].get('chart', {}).get('spec')
    if c and c['sourceRef'] == {'kind': 'HelmRepository', 'name': 'upstream', 'namespace': 'flux-system'}:
        print('chart', f"{c['chart']}-{c['version']}.tgz", '-')
PY
  # what the nodes and Cilium are to move to: a card opens only for what the store holds, and
  # the nodes pull by tag
  ! moves_nodes || sed -nE 's#^((factory.talos.dev/installer|ghcr.io/siderolabs|registry.k8s.io|quay.io/cilium)/?[^:]*):([^@]*)@(sha256:[0-9a-f]+) .*#image upstream/\1 \4 \3#p' \
    "$repo/upstream-images.txt" >>"$R/store.txt"
  store_login
  while read -r kind path digest tag; do
    out=$STATE/store/$(echo "$path" | tr / _)
    case $kind in
      image)
        copy_image "$path" "$digest" || continue
        [ -z "$tag" ] || "$crane" tag "git.aisoftwarefactory.world/$path@$digest" "$tag" 2>>"$R/crane.log"
        ;;
      chart)
        copy_chart "$path"
        ;;
    esac
  done <"$R/store.txt"
  [ -s "$STATE/build-machines.token" ] || {
    store_logout
    return 0
  }
  # the files the build VMs read: buildkit, which a VM's cloud-init
  # installs, and the image the agent boots
  for pkg in buildkit debian-cloud; do
    path=$(awk -v p=$pkg '$1 == p {print $1 "/" $2 "/" $3}' "$repo/upstream-files.txt")
    [ "$(status "$FJ/api/packages/upstream/generic/$path")" = 200 ] && continue
    live curl -fsS -o "$STATE/store/$pkg" "$FJ/api/packages/upstream/generic/$path"
    fj -o /dev/null -X PUT --upload-file "$STATE/store/$pkg" "$FJ/api/packages/upstream/generic/$path"
    rm -f "$STATE/store/$pkg"
    echo "copied file $path"
  done
  store_logout
}

# OpenBao with its key in one part per node, and the parts on the nodes
unseal() {
  until kubectl -n platform get pod openbao-0 >/dev/null 2>&1; do sleep 5; done
  kubectl -n platform wait --for=jsonpath='{.status.phase}'=Running pod/openbao-0 --timeout=15m >/dev/null
  st() { kubectl -n platform exec openbao-0 -- bao status -format=json 2>/dev/null | jq -r ".$1"; }
  until [ "$(st initialized)" = true ] || [ "$(st initialized)" = false ]; do sleep 5; done
  if [ "$(st initialized)" = false ]; then
    kubectl -n platform exec openbao-0 -- bao operator init -key-shares=1 -key-threshold=1 -format=json |
      jq -r '"OPENBAO_UNSEAL_KEY=" + .unseal_keys_b64[0], "OPENBAO_ROOT_TOKEN=" + .root_token' >>"$SEED_ENV"
  fi
  until kubectl -n openbao-unseal get daemonset unseal >/dev/null 2>&1; do sleep 5; done
  moves_nodes || "$repo/scripts/openbao-parts" place
  "$repo/scripts/openbao-parts" wait
  # the first key has one part, which opens OpenBao from the seed file alone
  ! moves_nodes || "$repo/scripts/openbao-parts" split
}

# The trial's own place for backups: bucket backups of its S3 server, which the
# database cluster archives to from here on and Forgejo's dump goes to.
backups() {
  kubectl -n factory rollout status deploy/s3 --timeout=5m
  kubectl -n factory exec deploy/s3 -- mkdir -p /data/backups
  address=$(kubectl -n factory get service s3 -o jsonpath='{.spec.clusterIP}')
  kubectl kustomize --load-restrictor LoadRestrictionsNone "$here/backups" | sed "s/S3_ADDRESS/$address/" >"$R/backups.yaml"
  refuse "$R/backups.yaml"
  kubectl apply --server-side --force-conflicts -f "$R/backups.yaml" >/dev/null
  kubectl -n platform patch cluster sf-cluster --type merge --field-manager=local-base -p '{"spec": {"plugins": [
    {"name": "barman-cloud.cloudnative-pg.io", "isWALArchiver": true, "parameters": {"barmanObjectName": "trial-backups", "serverName": "trial"}}]}}' >/dev/null
  t0=$(date +%s)
  until psql -c "SELECT pg_switch_wal()" >/dev/null 2>&1 &&
    [ "$(psql -c "SELECT last_archived_wal IS NOT NULL AND (last_failed_time IS NULL OR last_archived_time > last_failed_time) FROM pg_stat_archiver")" = t ] &&
    kubectl -n platform get pod sf-cluster-1 -o json | jq -e 'any(.spec.containers[], .spec.initContainers[]; .name == "plugin-barman-cloud")' >/dev/null; do
    [ $(($(date +%s) - t0)) -lt 900 ] || die "the database cluster does not archive to the trial's S3 after 15 minutes: kubectl -n platform logs sf-cluster-1 -c plugin-barman-cloud"
    sleep 10
  done
  kubectl -n platform wait --for=condition=Ready cluster/sf-cluster --timeout=15m >/dev/null
}

# once: every move of the nodes and of Flux waits for a fresh backup
place() { kubectl -n platform get objectstores.barmancloud.cnpg.io trial-backups >/dev/null 2>&1 || backups; }

# the job of this tree, each minute, as Flux and with the mark of its part,
# which its admission policy asks for
guard() {
  ! kubectl -n flux-system get kustomization part-guard >/dev/null 2>&1 ||
    kubectl -n flux-system patch kustomization part-guard --type merge --field-manager=local-base -p '{"spec":{"suspend":true}}' >/dev/null
  kubectl -n factory get configmap part-move >/dev/null 2>&1 || kubectl -n factory create configmap part-move >/dev/null
  mkdir -p "$R/part-guard"
  kubectl kustomize "$repo/k8s/platform/part-guard" | sed -E "s|^( *schedule): .*|\1: '* * * * *'|" >"$R/part-guard/all.yaml"
  cat >"$R/part-guard/kustomization.yaml" <<EOF
resources: [all.yaml]
labels: [{pairs: {kustomize.toolkit.fluxcd.io/name: part-guard, kustomize.toolkit.fluxcd.io/namespace: flux-system}}]
EOF
  kubectl kustomize "$R/part-guard" |
    kubectl apply --server-side --force-conflicts --as system:serviceaccount:flux-system:kustomize-controller -f - >/dev/null
  BAO_TOKEN=$(var OPENBAO_ROOT_TOKEN) bash "$repo/scripts/openbao-config-bootstrap.sh"
}
# factoryd's side of the protocol
ask() { # <phase> <seconds until its deadline>
  deadline=$(date -u -d "+$2 seconds" +%FT%TZ)
  kubectl -n factory patch configmap part-move --type merge -p \
    "{\"data\": {\"id\": \"$id\", \"part\": \"$part\", \"phase\": \"$1\", \"deadline\": \"$deadline\"}}" >/dev/null
  say "asked: $1 of $part, id $id, deadline $deadline"
}
answered() { # <wanted phase of the answer>
  t0=$(date +%s) seen=""
  while :; do
    st=$(kubectl -n part-guard get configmap state -o json)
    now=$(printf '%s' "$st" | jq -r '.data // {} | select((.job // "") != "") | "\(.job): \(.step), try \(.tries) \(.last // "")"')
    [ "$now" = "$seen" ] || echo "$(date +%T) $now"
    seen=$now
    got=$(printf '%s' "$st" | jq -r --arg i "$id" --arg d "$deadline" '.data // {} | select(.id == $i and .deadline == $d and (.job // "") == "") | .phase')
    [ -z "$got" ] || break
    [ $(($(date +%s) - t0)) -lt 5400 ] || die "no answer after 90 minutes: kubectl -n part-guard logs -l app.kubernetes.io/name=part-guard --prefix"
    sleep 5
  done
  echo "answered: $got: $(printf '%s' "$st" | jq -r .data.why)"
  [ "$got" = "$1" ] || die "the guard answered $got, not $1"
}
bao() { # <script>: with the trial's root token
  var OPENBAO_ROOT_TOKEN | kubectl -n platform exec -i openbao-0 -- sh -c "IFS= read -r BAO_TOKEN; export BAO_TOKEN; $1"
}
# the part's databases, each with a table of its own to drop
tables() {
  case $part in
    forgejo) echo "forgejo issue" ;;
    litellm) echo 'litellm "LiteLLM_VerificationToken"' ;;
    temporal) printf 'temporal executions\ntemporal_visibility executions_visibility\n' ;;
  esac
}
# the word in the part's data: before the backup "before", then "after"
mark() { # <word>
  [ "$part" != openbao ] || bao "bao kv put -mount=factory part-guard-proof word=$1" >/dev/null
  tables | while read -r db _; do
    psql -d "$db" -v ON_ERROR_STOP=1 -c "DROP TABLE IF EXISTS part_guard_proof" -c "CREATE TABLE part_guard_proof AS SELECT '$1' AS word" </dev/null
  done
  if [ "$part" = forgejo ]; then
    [ "$(status "$FJ/api/v1/repos/sf/part-guard-proof")" = 200 ] ||
      fj -o /dev/null -X POST "$FJ/api/v1/orgs/sf/repos" -d '{"name":"part-guard-proof","private":true,"auto_init":true,"default_branch":"main"}'
    [ "$(status "$FJ/api/v1/repos/sf/part-guard-proof/raw/$1")" = 200 ] ||
      fj -o /dev/null -X POST "$FJ/api/v1/repos/sf/part-guard-proof/contents/$1" -d '{"content":"eA==","message":"proof"}'
  fi
}
# the data is the one of the backup, and the part answers
proven() {
  if [ "$part" = openbao ]; then
    word=$(bao "bao kv get -mount=factory -field=word part-guard-proof")
    [ "$word" = before ] || die "OpenBao holds '$word', not the data of the backup"
  fi
  tables | while read -r db table; do
    seen=$(psql -d "$db" -c "SELECT word || ' ' || (to_regclass('$table') IS NOT NULL) FROM part_guard_proof" </dev/null)
    [ "$seen" = "before true" ] || die "the database $db holds '$seen': want the word of the backup and the dropped table $table"
    echo "$db: the word and the table $table are the backup's"
  done || exit 1
  t0=$(date +%s)
  case $part in
    forgejo)
      until [ "$(status "$FJ/api/v1/user")" = 200 ]; do
        [ $(($(date +%s) - t0)) -lt 300 ] || die "Forgejo does not answer after 5 minutes"
        sleep 5
      done
      seen="$(status "$FJ/api/v1/repos/sf/part-guard-proof/raw/before") $(status "$FJ/api/v1/repos/sf/part-guard-proof/raw/after")"
      [ "$seen" = "200 404" ] || die "the repository part-guard-proof answers '$seen' for the files before and after, not '200 404'"
      ;;
    litellm)
      kubectl get --raw /api/v1/namespaces/platform/services/litellm:4000/proxy/health/readiness | jq -e '.db == "connected"' >/dev/null ||
        die "LiteLLM does not reach its database"
      ;;
    temporal)
      # factoryd stops at its start without Temporal
      kubectl -n factory rollout restart deploy/factoryd >/dev/null
      kubectl -n factory rollout status deploy/factoryd --timeout=10m
      ;;
    openbao) [ "$(kubectl -n platform exec openbao-0 -- bao status -format=json | jq -r .sealed)" = false ] || die "OpenBao is sealed" ;;
  esac
  say "$part answers, with the data of the backup"
}
# the images of the part's data plane, which its migrations come with
images() {
  case $part in
    forgejo) echo code.forgejo.org/forgejo/forgejo ;;
    temporal) echo docker.io/temporalio/server docker.io/temporalio/admin-tools ;;
    litellm) echo ghcr.io/berriai/litellm ;;
    openbao) echo quay.io/openbao/openbao ;;
    cnpg-operator) echo ghcr.io/cloudnative-pg/cloudnative-pg ;;
    barman-plugin) echo ghcr.io/cloudnative-pg/plugin-barman-cloud ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar ;;
    postgres) echo ghcr.io/cloudnative-pg/postgresql ;;
  esac
}
# the tags that the part's Deployments and StatefulSets run
running() {
  $data && of=app.kubernetes.io/instance=$part || of=""
  kubectl get pods -A -l "$of" -o json | jq -r --arg image "$(images | cut -d' ' -f1)" '
    [.items[] | select(all(.metadata.ownerReferences[]?; .kind != "Job")) | .spec.containers[].image | select(contains($image + ":"))
      | split("@")[0] | split(":") | last] | unique | join(",")'
}
runs() { [ "$(running)" = "$1" ]; }
# the chart of the part in the factory's store; Temporal's is an archive
chart_image() {
  case $part in
    forgejo) echo code.forgejo.org/forgejo-helm/forgejo ;;
    litellm) echo ghcr.io/berriai/litellm-helm ;;
    openbao) echo ghcr.io/openbao/charts/openbao ;;
  esac
}
# <image> <tag>: the image's line in $work/file at this tag, with the digest
# that the live store has for it, or its maker, and copied into the trial's store
pin() {
  image=$1 tag=$2
  if $data; then
    digest=$(live crane digest --platform linux/amd64 "git.aisoftwarefactory.world/upstream/$image:$tag" 2>/dev/null) ||
      digest=$(live crane digest --platform linux/amd64 "$image:$tag") ||
      die "neither the live store nor the maker has $image:$tag"
    copy_image "upstream/$image" "$digest" || die "$image:$tag was not copied"
  else
    # the node pulls the database's images from their maker
    digest=$(sed -n "s|^$image:$tag@\(sha256:[0-9a-f]*\).*|\1|p" "$repo/upstream-images.txt")
    [ -n "$digest" ] || die "upstream-images.txt does not name $image:$tag"
  fi
  # the lines after the image's own pin marker, up to the first that is none
  awk -v pin="# pin $image" -v tag="$tag" -v digest="$digest" '
    { line = $0; sub(/^ */, "", line) }
    line == pin { hit = 1; print; next }
    hit && line !~ /^#/ {
      gsub(/sha256:[0-9a-f][0-9a-f]*/, digest)
      if ($0 ~ /tag: "[^"@]*"/) { short = tag; sub(/-rootless$/, "", short); sub(/tag: "[^"]*"/, "tag: \"" short "\"") }
      else if ($0 ~ /[tT]ag: "/) sub(/ag: "[^@]*@/, "ag: \"" tag "@")
      else sub(/:[^:@]*@sha256/, ":" tag "@sha256")
      hit = 0
    }
    { print }' "$work/file" >"$work/next"
  grep -q "$digest" "$work/next" || die "$file names no $image after its pin marker"
  mv "$work/next" "$work/file"
}
# <tree>: the next commit of the trial's main, which Flux reads at once
commit_tree() {
  push "$repo" sf/ai-software-factory-infra "$(git -C "$repo" commit-tree "$1" -p "$parent" -m "trial: $part")"
  kubectl -n flux-system annotate gitrepository flux-system reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite --field-manager=local-base >/dev/null
}
# sets $parent to the trial's main
fetch_main() {
  g factory-admin "$repo" fetch -q "$FJ/sf/ai-software-factory-infra.git" main
  parent=$(git -C "$repo" rev-parse FETCH_HEAD)
}
# <package>: the maker's manifest that upstream-files.txt names, in $work/copy
copy_manifest() {
  read -r _ version _ url sum _ <<EOF
$(grep "^$1 " "$repo/upstream-files.txt")
EOF
  live curl -fsSL "$url" >"$work/copy"
  echo "$sum  $work/copy" | sha256sum -c >/dev/null || die "$url is not the file of upstream-files.txt"
  echo "copied the manifest $1 $version"
}
# <tag> [<chart version>]: the part's images, and its chart or its maker's
# manifest, in the files of the trial's main
commit_version() {
  copy=""
  case $part in
    cnpg-operator) file=k8s/platform/cnpg/operator/kustomization.yaml copy=cnpg-operator ;;
    barman-plugin) file=k8s/platform/cnpg/barman/kustomization.yaml copy=barman-cloud-plugin ;;
    postgres) file=k8s/platform/cnpg/cluster.yaml ;;
    *) file=k8s/platform/$part/helmrelease.yaml ;;
  esac
  work=$(mktemp -d) && [ -d "$work" ] || die "no directory for the change"
  fetch_main
  git -C "$repo" show "$parent:$file" >"$work/file"
  store_login
  for i in $(images); do pin "$i" "$1"; done
  if [ -n "${2:-}" ]; then
    if [ "$part" = temporal ]; then
      copy_chart "temporal-$2.tgz"
      # Flux keeps the repository's index for its interval
      kubectl -n flux-system annotate helmrepository upstream reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite --field-manager=local-base >/dev/null
      sed -i "/# pin chart temporal/{n;s/version: .*/version: $2/}" "$work/file"
    else
      pin "$(chart_image)" "$2"
    fi
  fi
  store_logout
  blob=$(git -C "$repo" hash-object -w "$work/file")
  GIT_INDEX_FILE=$work/index git -C "$repo" read-tree "$parent"
  if [ -n "$copy" ]; then
    copy_manifest "$copy"
    GIT_INDEX_FILE=$work/index git -C "$repo" update-index --cacheinfo "100644,$(git -C "$repo" hash-object -w "$work/copy"),${file%/*}/manifest.yaml"
  fi
  GIT_INDEX_FILE=$work/index git -C "$repo" update-index --cacheinfo "100644,$blob,$file"
  tree=$(GIT_INDEX_FILE=$work/index git -C "$repo" write-tree)
  rm -rf "${work:?}"
  commit_tree "$tree"
}
# the version of the part's schema, which a migration moves
schema() {
  case $part in
    forgejo) psql -d forgejo -c "SELECT 'forgejo ' || (SELECT max(version) FROM version) || ' ' || (SELECT max(version) FROM forgejo_version)" ;;
    litellm) psql -d litellm -c "SELECT count(*) || ' migrations, the last ' || max(migration_name) FROM \"_prisma_migrations\" WHERE finished_at IS NOT NULL" ;;
    temporal) for db in temporal temporal_visibility; do psql -d $db -c "SELECT '$db ' || curr_version FROM schema_version"; done | paste -sd ' ' ;;
    openbao) echo none ;;
  esac
}
# Flux has brought the part's release to what the HelmRelease wants
released() { # [<chart version>]
  kubectl get helmrelease -A -o json | jq -e --arg p "$part" --arg c "${1:-}" '.items[] | select(.metadata.name == $p)
    | .status.observedGeneration == .metadata.generation and ($c == "" or (.status.history[0].chartVersion | split("+")[0]) == $c) and any(.status.conditions[]; .type == "Ready" and .status == "True")' >/dev/null
}
# <tag> [<chart version>]: until the part runs it on its own migrated data
move() {
  commit_version "$@"
  t0=$(date +%s)
  until runs "$1" && released "${2:-}"; do
    [ $(($(date +%s) - t0)) -lt 1800 ] || die "$part does not run $1 after 30 minutes, but $(running)"
    sleep 20
  done
  say "$part runs $1"
}
# the part's own CronJobs, one run of each: a new version can refuse what they
# write, and neither Flux nor the part's health shows that
cronjobs() {
  case $part in
    forgejo) echo forgejo console-oauth ;;
    openbao) echo platform openbao-config ;;
  esac | while read -r ns cron; do
    job=$cron-proof-$(date +%s)
    kubectl -n "$ns" create job "$job" --from="cronjob/$cron" >/dev/null
    until end=$(kubectl -n "$ns" get job "$job" -o json | jq -er '[.status.conditions[]? | select(.status == "True") | .type] | if index("Failed") then "failed" elif index("Complete") then "complete" else empty end'); do
      sleep 3
    done
    kubectl -n "$ns" logs "job/$job" --tail=20
    [ "$end" = complete ] || die "a run of the CronJob $ns/$cron failed"
    echo "a run of the CronJob $ns/$cron completed"
  done
}
# <cron>: the routine that files the parts' cards, in the trial's main. A card
# needs its routine until it ends, so between the rounds the routine stays
# and waits for a day in July. A version that a routine dropped stays dropped for
# this routine alone, so each round has its own.
routine() {
  part=nodes
  fetch_main
  f=factory/projects/ai-software-factory-infra.yaml
  git -C "$repo" show "$parent:$f" | python3 -c '
import sys, yaml
schema = sys.stdin.readline()
p = yaml.safe_load(sys.stdin)
p["routines"] = [r for r in p["routines"] if r.get("pass") != "update"] + [{
    "name": sys.argv[1], "title": "Move a part", "why": "The trial proves the move of a part by a card.",
    "schedule": [{"cron": sys.argv[2]}], "files": "pull-request", "pass": "update"}]
print(schema + yaml.safe_dump(p, sort_keys=False), end="")' "update-$round" "$1" >"$R/routine.yaml"
  rm -f "$R/index"
  GIT_INDEX_FILE=$R/index git -C "$repo" read-tree "$parent"
  GIT_INDEX_FILE=$R/index git -C "$repo" update-index --cacheinfo "100644,$(git -C "$repo" hash-object -w "$R/routine.yaml"),$f"
  tree=$(GIT_INDEX_FILE=$R/index git -C "$repo" write-tree)
  rm -f "$R/index"
  commit_tree "$tree"
}
# a read of the factory's database, empty while its node restarts
ask_db() {
  primary=$(kubectl -n platform get pods -l cnpg.io/cluster=sf-cluster,cnpg.io/instanceRole=primary -o jsonpath='{.items[0].metadata.name}' 2>/dev/null) &&
    kubectl -n platform exec "$primary" -c postgres -- psql -qtA -d gateway -c "$1" 2>/dev/null </dev/null || true
}
job_state() { kubectl -n node-update get configmap state -o json 2>/dev/null | jq -r --arg k "$1" '.data[$k] // ""' || true; }
nodes_run() { kubectl get nodes -o json 2>/dev/null | jq -r '[.items[] | "\(.metadata.name) \(.status.nodeInfo.osImage) \(.status.nodeInfo.kubeletVersion)" + (if .spec.unschedulable then " cordoned" else "" end)] | join(", ")' || true; }
guard_state() { kubectl -n part-guard get configmap state -o json 2>/dev/null | jq -r --arg k "$1" '.data[$k] // ""' || true; }
flux_runs() {
  kubectl -n flux-system get deployments -o json 2>/dev/null |
    jq -r '[.items[] | "\(.metadata.name) \(.spec.template.spec.containers[0].image | split("@")[1])"] | sort | join(", ")' || true
}
# <version> [<controller> <flag>]: the lists on the trial's main name this Flux,
# and the store holds it. listed: its digests. The controller that is named gets
# the flag at its entrypoint, under a digest of its own: the maker's file stays.
flux_list() {
  part=flux listed=""
  work=$(mktemp -d) && [ -d "$work" ] || die "no directory for the change"
  fetch_main
  store_login
  url=https://github.com/fluxcd/flux2/releases/download/$1/install.yaml
  live curl -fsSL "$url" >"$work/install.yaml"
  file=$FJ/api/packages/upstream/generic/flux2/$1/install.yaml
  [ "$(status "$file")" = 200 ] || fj -o /dev/null -X PUT --upload-file "$work/install.yaml" "$file"
  # factoryd copies its own lists to main once at its start, so the line may be gone
  {
    git -C "$repo" show "$parent:upstream-files.txt" | grep -v '^flux2 '
    echo "flux2 $1 install.yaml $url $(sha256sum "$work/install.yaml" | cut -d' ' -f1)"
  } >"$work/files"
  git -C "$repo" show "$parent:upstream-images.txt" >"$work/images"
  for c in source-controller kustomize-controller helm-controller notification-controller; do
    name=ghcr.io/fluxcd/$c
    tag=$(sed -n "s|^ *image: $name:||p" "$work/install.yaml")
    digest=$(live crane digest --platform linux/amd64 "$name:$tag")
    copy_image "upstream/$name" "$digest"
    if [ "$c" = "${2:-}" ]; then
      copy=git.aisoftwarefactory.world/upstream/$name
      entry=$("$crane" config "$copy@$digest" | jq -r --arg flag "$3" '.config.Entrypoint + [$flag] | join(",")')
      "$crane" mutate "$copy@$digest" --entrypoint "$entry" -t "$copy:trial-$round" >/dev/null 2>>"$R/crane.log"
      digest=$("$crane" digest "$copy:trial-$round")
      echo "$name $tag starts as $entry: $digest"
    fi
    sed -i "s|^$name:[^ ]*|$name:$tag@$digest|" "$work/images"
    grep -q "^$name:$tag@$digest " "$work/images" || die "upstream-images.txt has no line $name"
    listed="$listed $digest"
  done
  store_logout
  rm -f "$R/index"
  GIT_INDEX_FILE=$R/index git -C "$repo" read-tree "$parent"
  for f in files images; do
    GIT_INDEX_FILE=$R/index git -C "$repo" update-index --cacheinfo "100644,$(git -C "$repo" hash-object -w "$work/$f"),upstream-$f.txt"
  done
  tree=$(GIT_INDEX_FILE=$R/index git -C "$repo" write-tree)
  rm -f "$R/index"
  rm -r "$work"
  commit_tree "$tree"
  say "the trial's lists name Flux $1"
}
# <part> <end of its card, or asks for one that asks a human>: the routine files the card, and every new line of the
# card, the pause, the job and the nodes is printed until the card ends
card_moves() {
  # the clock of the database, since the card is the first one after it
  from=$(ask_db "SELECT now()") card="" printed=$R/nodes-seen.txt t0=$(date +%s)
  [ -n "$from" ] || die "the factory's database does not answer"
  : >"$printed"
  say "round $round: the card of $1"
  routine "*/5 * * * *"
  while :; do
    [ $(($(date +%s) - t0)) -lt 25200 ] || die "the card of $1 did not end in 7 hours"
    if [ -z "$card" ]; then
      card=$(ask_db "SELECT t.id FROM tasks t JOIN events e ON e.task_id = t.id AND e.kind = 'bump_filed'
        WHERE t.source = 'part' AND t.created_at > '$from' AND e.detail->'filed'->'Move'->>'group' = '$1' ORDER BY t.created_at LIMIT 1")
      [ -z "$card" ] || routine "0 0 1 7 *"
    fi
    {
      [ -z "$card" ] || ask_db "SELECT 'card ' || id || ' #' || issue_number || ' ' || status || ' pull request ' || pr_number || ' ' || closing_reason FROM tasks WHERE id = '$card'
        UNION ALL SELECT 'step: ' || (detail->>'step') FROM events WHERE task_id = '$card' AND kind = 'part_step'
        UNION ALL SELECT 'end ' || (detail->>'state') || ': ' || (detail->>'reason') FROM events WHERE task_id = '$card' AND kind = 'task_ended'
        UNION ALL SELECT 'pause ' || CASE WHEN p.ended IS NULL AND t.finished_at IS NULL THEN 'stands' ELSE 'ended' END FROM factory_pause p JOIN tasks t ON t.id = p.card_id WHERE card_id = '$card'
        UNION ALL SELECT 'canary ' || t.id || ' ' || t.status || ' ' || COALESCE((SELECT string_agg(DISTINCT e.detail->>'node', ' ') FROM events e WHERE e.task_id = t.id AND e.kind = 'canary_ran'), '-') FROM tasks t WHERE t.source = 'canary' AND t.created_at > '$from'"
      kubectl -n node-update get configmap state -o json 2>/dev/null | jq -r '.data // {} | "job: " + ([to_entries[] | select(.key | test("^(phase|node|goal|stopped|(seen|done|failed)_.*)$")) | "\(.key)=\(.value)"] | join(" "))' || true
      echo "nodes: $(nodes_run)"
      [ "$1" != flux ] || {
        echo "flux: $(flux_runs)"
        echo "guard: $(guard_state job) $(guard_state step) answer=$(guard_state phase) touched=$(guard_state touched) held=$(guard_state held) $(guard_state stopped)"
      }
    } | while read -r line; do
      grep -qxF -- "$line" "$printed" || {
        echo "$line" >>"$printed"
        echo "$(date +%T) $line"
      }
    done
    if [ "$round" = bad ]; then
      # its canary ends without a merge
      n=$(ask_db "SELECT issue_number FROM tasks WHERE source = 'canary' AND created_at > '$from' AND status IN ('running', 'in-review') AND issue_number > 0")
      # by a writer of the project: the factory opens again what another closes
      [ -z "$n" ] || curl -fsS -o /dev/null -u "sebastian:$(var FORGEJO_ADMIN_PASSWORD)" -H 'Content-Type: application/json' \
        -X PATCH "$FJ/api/v1/repos/canary/canary/issues/$n" -d '{"state":"closed"}' || true
    else
      # the canary has no reproduction, so its merge asks. On the live base the
      # project agent answers, which the fake provider cannot
      n=$(ask_db "SELECT pr_number FROM tasks WHERE source = 'canary' AND created_at > '$from' AND status = 'in-review' AND gate = 'approval'")
      [ -z "$n" ] || curl -fsS -o /dev/null -u "sebastian:$(var FORGEJO_ADMIN_PASSWORD)" -H 'Content-Type: application/json' \
        -X POST "$FJ/api/v1/repos/canary/canary/pulls/$n/merge" -d '{"Do":"merge"}' || true
    fi
    # a card that failed reads closed right after, once its issue is closed
    end=$(ask_db "SELECT detail->>'state' FROM events WHERE task_id = '$card' AND kind = 'task_ended' ORDER BY id DESC LIMIT 1")
    if [ -z "$end" ] && [ "$2" = asks ]; then
      asked=$(ask_db "SELECT problem FROM cases WHERE task_id = '$card' AND status = 'at_human' ORDER BY id DESC LIMIT 1")
      [ -z "$asked" ] || {
        say "the card asks a human: $asked"
        return 0
      }
    fi
    [ -z "$end" ] || break
    sleep 10
  done
  [ "$end" = "$2" ] || die "the card of $1 ended $end, not $2"
  # as factoryd reads it: the card's end ends the pause of a guarded move too
  [ "$(ask_db "SELECT count(*) FROM factory_pause p JOIN tasks t ON t.id = p.card_id WHERE p.ended IS NULL AND t.status NOT IN ('done', 'closed', 'failed')")" = 0 ] || die "the pause still stands after the card's end"
}
# <versions file> <version>: what the trial's main pins
pinned() {
  fetch_main
  git -C "$repo" show "$parent:k8s/platform/node-update/versions-$1.env" | grep -Eq "^(TALOS|KUBERNETES)=(.*:)?$2(@.*)?$" || die "main does not name $1 $2"
}
# <Talos> <Kubernetes>: every node runs them, and none is cordoned
all_run() {
  kubectl get nodes -o json | jq -e --arg t "Talos ($1)" --arg k "$2" 'all(.items[]; .status.nodeInfo.osImage == $t and .status.nodeInfo.kubeletVersion == $k and (.spec.unschedulable // false | not))' >/dev/null ||
    die "not every node runs Talos $1 and Kubernetes $2 uncordoned: $(nodes_run)"
}
# the words written into a database of the cluster, which nothing may take back
word() { # <word>
  psql -d app -v ON_ERROR_STOP=1 -c "CREATE TABLE IF NOT EXISTS part_guard_words (word text)" -c "INSERT INTO part_guard_words VALUES ('$1')"
}
words() { # <the words that must be there>
  seen=$(psql -d app -c "SELECT string_agg(word, ' ') FROM part_guard_words")
  [ "$seen" = "$1" ] || die "the database app holds the words '$seen', not '$1'"
  echo "the database app holds the words: $seen"
}
# <tag>: until Flux applied main, the part runs the tag and the cluster is
# healthy, a whole minute long: the operator touches the instances only after
# it took over
settled() {
  fetch_main
  t0=$(date +%s) good=0
  while [ $good -lt 6 ]; do
    [ $(($(date +%s) - t0)) -lt 1800 ] || die "after 30 minutes $part runs $(running), and the cluster is: $(kubectl -n platform get cluster sf-cluster -o jsonpath='{.status.phase}')"
    if runs "$1" && kubectl -n flux-system get kustomization platform -o json | jq -e --arg r "$parent" '(.status.lastAppliedRevision // "") | endswith($r)' >/dev/null &&
      kubectl -n cnpg-system get deploy -o json | jq -e 'all(.items[]; .status.observedGeneration == .metadata.generation and .status.updatedReplicas == .spec.replicas and .status.readyReplicas == .spec.replicas and .status.replicas == .spec.replicas)' >/dev/null &&
      kubectl -n platform get cluster sf-cluster -o json | jq -e '.status.phase == "Cluster in healthy state" and .status.readyInstances == .spec.instances' >/dev/null; then
      good=$((good + 1))
    else
      good=0
    fi
    sleep 10
  done
  say "$part runs $1, and the cluster is healthy"
  kubectl -n platform get pod sf-cluster-1 -o json | jq -r '"instance sf-cluster-1: made \(.metadata.creationTimestamp), \([.spec.initContainers[], .spec.containers[] | "\(.name) \(.image | split("@")[0] | split("/") | last)"] | join(", "))"'
  psql -c "SELECT 'the server started at ' || pg_postmaster_start_time() || ', ' || split_part(version(), ' ', 2)"
  kubectl -n factory rollout status deploy/factoryd --timeout=10m
}
# the WAL reaches the archive, and the plugin makes a base backup
archives() {
  from=$(psql -c "SELECT now()")
  psql -c "SELECT pg_switch_wal()" >/dev/null
  t0=$(date +%s)
  until [ "$(psql -c "CREATE TABLE IF NOT EXISTS part_guard_wal (); DROP TABLE part_guard_wal; SELECT pg_switch_wal()" >/dev/null && psql -c "SELECT last_archived_time > '$from' AND last_archived_time > coalesce(last_failed_time, '-infinity') FROM pg_stat_archiver")" = t ]; do
    [ $(($(date +%s) - t0)) -lt 600 ] || die "no WAL file reached the archive in 10 minutes"
    sleep 5
  done
  name=part-guard-proof-$(date +%s)
  kubectl create -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: $name, namespace: platform}
spec:
  cluster: {name: sf-cluster}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
EOF
  kubectl -n platform wait --for=jsonpath='{.status.phase}'=completed "backups.postgresql.cnpg.io/$name" --timeout=10m >/dev/null
  echo "the WAL reaches the archive, and the Backup $name completed"
}
flux_held() { # <true or false>
  held=$(kubectl -n flux-system get kustomization platform -o json | jq '.spec.suspend // false')/$(kubectl get helmrelease -A -o json | jq --arg p "$part" '.items[] | select(.metadata.name == $p) | .spec.suspend // false')
  [ "$held" = "$1/$1" ]
}

case $1 in
  nodes)
    round=${2:-}
    moves_nodes || die "this tree holds no project canary and no parts of the nodes: base trial3 up factory"
    place
    # node-tree wrote the old versions into this tree
    pin_of() { sed -nE "s/^(TALOS|KUBERNETES)=(.*:)?(v[0-9.]+).*/\3/p" "$repo/k8s/platform/node-update/versions-$1.env"; }
    line_of() { sed -nE "s#^$1[^:]*:(v[0-9.]+)@.*#\1#p" "$repo/upstream-images.txt"; }
    old_talos=$(pin_of talos) old_k8s=$(pin_of kubernetes)
    talos=$(line_of factory.talos.dev/installer) k8s=$(line_of registry.k8s.io/kube-apiserver)
    case $round in
      stop)
        # a stop of the job is no fault of the version: the pin goes back, and
        # the next run tries it again
        kubectl cordon sf-1
        card_moves talos failed
        [ "$(job_state stopped)" = "" ] || say "the job's state still names the stop: $(job_state stopped)"
        kubectl uncordon sf-1
        pinned talos "$old_talos"
        all_run "$old_talos" "$old_k8s"
        [ "$(ask_db "SELECT count(*) FROM bump_drops WHERE routine = 'update-stop'")" = 0 ] || die "the factory dropped Talos $talos for a stop of the job"
        ;;
      bad)
        card_moves talos failed
        pinned talos "$old_talos"
        all_run "$old_talos" "$old_k8s"
        [ "$(job_state failed_talos)" = "$talos" ] || die "the job did not mark Talos $talos as failed"
        [ "$(ask_db "SELECT count(*) FROM bump_drops WHERE routine = 'update-bad' AND grp = 'talos'")" = 1 ] || die "the factory did not drop Talos $talos"
        # as talos/README.md tells for one more try
        kubectl --as system:serviceaccount:flux-system:kustomize-controller -n node-update patch configmap state --type merge \
          -p '{"data":{"failed_talos":null,"stopped":null}}' >/dev/null
        ;;
      good)
        card_moves talos "done"
        pinned talos "$talos"
        all_run "$talos" "$old_k8s"
        card_moves kubernetes "done"
        pinned kubernetes "$k8s"
        all_run "$talos" "$k8s"
        ;;
      *) die "usage: nodes stop|bad|good" ;;
    esac
    say "round $round: as expected. $(nodes_run)"
    ;;
  flux)
    round=${2:-}
    { [ -s "$repo/k8s/platform/flux-probe/helmrelease.yaml" ] && moves_nodes; } || die "this tree is not the one of FLUX=VERSION base trial3 up factory"
    to=$(awk '$1 == "flux2" {print $2}' "$repo/upstream-files.txt")
    [ -n "$to" ] || die "upstream-files.txt has no line flux2"
    place
    before=$(flux_runs)
    idle=--watch-label-selector=trial/none=none
    case $round in
      kustomize | helm)
        flux_list "$to" "$round-controller" $idle
        card_moves flux failed
        [ "$(flux_runs)" = "$before" ] || die "Flux does not run what it ran before: $(flux_runs)"
        ;;
      good)
        flux_list "$to"
        card_moves flux "done"
        for d in $listed; do case $(flux_runs) in *"$d"*) ;; *) die "Flux does not run $d: $(flux_runs)" ;; esac; done
        ;;
      kinds)
        # v1 of Alert and Provider: Kubernetes takes no definition back that
        # lacks a stored version
        flux_list v2.10.2 helm-controller --no-such-flag
        card_moves flux asks
        [ "$(flux_runs)" = "$before" ] || die "Flux does not run what it ran before: $(flux_runs)"
        kubectl -n flux-system get kustomization flux-system -o json | jq -r '.status.conditions[] | select(.type == "Ready") | .message'
        say "part-guard/README.md, By hand: the kinds store the old version again"
        for kind in alerts providers; do
          crd=$kind.notification.toolkit.fluxcd.io
          kubectl get crd $crd -o json | jq '.spec.versions[] |= (.storage = (.name == "v1beta3"))' | kubectl replace -f -
          kubectl get $kind.v1beta3.notification.toolkit.fluxcd.io -A -o json | kubectl replace -f -
          kubectl patch crd $crd --subresource status --type merge -p '{"status": {"storedVersions": ["v1beta3"]}}'
        done
        kubectl -n flux-system annotate kustomization flux-system reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite
        ;;
      *) die "usage: flux kustomize|helm|good|kinds" ;;
    esac
    kubectl -n flux-system wait kustomization --all --for=condition=Ready --timeout=15m
    [ "$(guard_state held)$(guard_state stopped)" = "" ] || die "part-guard still holds Flux or stopped"
    say "round $round: as expected. $(flux_runs)"
    ;;
  part-guard)
    part=${2:-} old=${3:-} new=${4:-} chart=${5:-}
    usage="usage: part-guard forgejo|temporal|litellm|openbao [OLD NEW [CHART]], or part-guard postgres|cnpg-operator|barman-plugin [OLD NEW], or part-guard base-layer"
    case $part in
      forgejo | temporal | litellm | openbao) data=true ;;
      postgres | cnpg-operator | barman-plugin | base-layer) data=false ;;
      *) die "$usage" ;;
    esac
    if [ -n "$old" ]; then
      [ -n "$new" ] || die "$usage"
      runs "$old" || die "$part runs $(running), not $old. A downgrade on migrated data proves nothing: set $old in this tree's k8s/platform, then build the trial again"
    fi
    say "the trial's own place for backups"
    backups
    say "the job of this tree"
    guard
    id=proof-$(date +%s)
    if [ "$part" = base-layer ]; then
      began=$(date +%s)
      ask backup 4500
      answered backed-up
      echo "the backup took $((($(date +%s) - began) / 60)) minutes"
      ask ended 0
      why=$(printf '%s' "$st" | jq -r .data.why)
      dump=$(printf '%s' "$why" | grep -oE 'forgejo-dumps/[a-z0-9-]+[.]zip')
      base=$(printf '%s' "$why" | grep -oE 'base backup [a-z0-9-]+' | cut -d' ' -f3)
      snapshot=$(kubectl -n node-update get configmap state -o jsonpath='{.data.snapshot}')
      backup=$(kubectl -n platform get backups.postgresql.cnpg.io "$base" -o jsonpath='{.status.backupId}')
      kubectl -n factory exec deploy/s3 -- ls -l "/data/backups/$dump" "/data/backups/cnpg/trial/base/$backup/backup.info"
      # the file on the node, in the directory of the claim's volume
      node=$(kubectl -n node-update get persistentvolumeclaim etcd-snapshots -o json | jq -r '.metadata.annotations["volume.kubernetes.io/selected-node"]')
      address=$(kubectl get node "$node" -o json | jq -r '.status.addresses[] | select(.type == "InternalIP") | .address')
      volume=$(kubectl -n node-update get persistentvolumeclaim etcd-snapshots -o jsonpath='{.spec.volumeName}')
      talosctl -e "$address" -n "$address" ls -l "/var/mnt/local-path-provisioner/${volume}_node-update_etcd-snapshots/$snapshot"
      kubectl -n flux-system patch kustomization part-guard --type merge --field-manager=local-base -p '{"spec":{"suspend":false}}' >/dev/null
      say "the three pieces of the backup stand"
      exit 0
    fi
    if ! $data; then
      psql -d app -c "DROP TABLE IF EXISTS part_guard_words" >/dev/null
      word before
      archives
    fi
    if [ "$part" = postgres ] && [ -n "$old" ]; then
      say "a patch of Postgres is a plain move: no guard, and the way back is the revert"
      fetch_main
      main=$parent
      commit_version "$new"
      settled "$new"
      words before
      word after
      archives
      say "main names $old again"
      fetch_main
      commit_tree "$main^{tree}"
      settled "$old"
      words "before after"
      archives
      exit 0
    fi
    mark before
    before=$(running)
    ! $data || schema_before=$(schema)
    ask backup 3600
    answered backed-up
    if ! $data && [ "$part" != postgres ]; then
      fetch_main
      main=$parent
      ask merge 10800
      if [ -n "$old" ]; then
        say "$part from $old to $new, by a commit on the trial's main"
        commit_version "$new"
        settled "$new"
      fi
      words before
      word after
      archives
      say "the way back: nothing is restored, the revert of the merge is all"
      ask restore 3600
      answered restored
      [ "$(kubectl -n flux-system get kustomization platform -o json | jq '.spec.suspend // false')" = false ] || die "Flux is held, so it cannot apply the revert"
      if [ -n "$old" ]; then
        fetch_main
        commit_tree "$main^{tree}"
      fi
      ask reverted 0
      settled "${old:-$before}"
      words "before after"
      archives
      kubectl -n part-guard get configmap state -o json | jq -e '[.data | .held, .touched, .stopped] | all(. == null or . == "")' >/dev/null || die "the guard still holds the move"
      kubectl -n flux-system patch kustomization part-guard --type merge --field-manager=local-base -p '{"spec":{"suspend":false}}' >/dev/null
      exit 0
    fi
    if ! $data; then
      ask restore 3600
      answered failed
      ask ended 0
      kubectl -n flux-system patch kustomization part-guard --type merge --field-manager=local-base -p '{"spec":{"suspend":false}}' >/dev/null
      say "the backup of the database cluster stands, and its restore stays a human's"
      exit 0
    fi
    main=$(fj "$FJ/api/v1/repos/sf/ai-software-factory-infra/branches/main" | jq -r .commit.id)
    # the guard restores without a verdict at this deadline
    ask merge 10800
    if [ -n "$old" ]; then
      say "$part from $old to $new, by a commit on the trial's main"
      move "$new" "$chart"
      echo "schema of $part: before the move '$schema_before', after it '$(schema)'"
    fi
    cronjobs
    say "the data of $part, broken"
    mark after
    tables | while read -r db table; do psql -d "$db" -v ON_ERROR_STOP=1 -c "DROP TABLE $table CASCADE" </dev/null; done
    say "no verdict: the guard restores by itself"
    ask merge 60
    answered restored
    flux_held true || die "Flux is not held after the restore: $held"
    [ "$(running)" = "$before" ] || die "$part runs $(running) after the restore, not $before"
    [ "$(schema)" = "$schema_before" ] || die "the schema is '$(schema)' after the restore, not '$schema_before'"
    echo "schema of $part after the restore: '$schema_before'"
    proven
    since=$(kubectl -n part-guard get configmap state -o jsonpath='{.data.held_since}')
    say "factoryd's own ask for it, which must not restore twice"
    ask restore 3600
    answered restored
    [ "$(kubectl -n part-guard get configmap state -o jsonpath='{.data.held_since}')" = "$since" ] || die "the guard restored twice"
    if [ -n "$old" ]; then
      # Forgejo's own restore brought back the main from before the move
      if [ "$part" = forgejo ]; then
        [ "$(fj "$FJ/api/v1/repos/sf/ai-software-factory-infra/branches/main" | jq -r .commit.id)" = "$main" ] || die "main of the trial is not the one from before the move"
      else
        say "main names $old again"
        fetch_main
        commit_tree "$main^{tree}"
      fi
    fi
    ask reverted 0
    t0=$(date +%s)
    until flux_held false && released; do
      [ $(($(date +%s) - t0)) -lt 2400 ] || die "Flux did not go on in 40 minutes (held, platform/$part: $held)"
      sleep 5
    done
    kubectl -n flux-system patch kustomization part-guard --type merge --field-manager=local-base -p '{"spec":{"suspend":false}}' >/dev/null
    kubectl -n flux-system wait --for=condition=Ready kustomization/platform --timeout=30m
    [ "$(running)" = "$before" ] || die "Flux brought $(running), not $before"
    proven
    ;;
  factory)
    say "render clusters/trial and the live factory's code; refuse the live factory's storage"
    render
    envs
    say "namespaces, priority classes, local-path, the CNPG operator, coredns"
    kubectl apply -f "$repo/k8s/platform/namespaces.yaml" -f "$repo/k8s/platform/priority-classes.yaml" >/dev/null
    kubectl apply --server-side --force-conflicts -k "$repo/k8s/platform/local-path" >/dev/null
    kubectl apply --server-side --force-conflicts -k "$repo/k8s/platform/cnpg/operator" >/dev/null
    kubectl apply -f "$repo/k8s/platform/coredns.yaml" >/dev/null
    kubectl -n kube-system delete pod -l k8s-app=kube-dns >/dev/null
    kubectl -n cnpg-system wait --for=condition=Available deploy --all --timeout=10m >/dev/null
    kubectl -n local-path-storage wait --for=condition=Available deploy/local-path-provisioner --timeout=10m >/dev/null
    say "secrets, first pass"
    seed
    dummies
    say "Postgres"
    pick "$R/platform.yaml" ServiceAccount sf-cluster | kubectl apply -f - >/dev/null
    pick "$R/platform.yaml" 'Cluster|Database' '.*' | kubectl apply -f - >/dev/null
    until kubectl -n platform wait --for=condition=Ready cluster/sf-cluster --timeout=15m >/dev/null 2>&1; do sleep 10; done
    # the read-only role factory_reader before factoryd boots: its grant migration
    # applies once, and only when the role is there
    role gateway SF_PG_GATEWAY_PASSWORD | psql -v ON_ERROR_STOP=1
    role factory_reader SF_PG_FACTORY_READER_PASSWORD "SET statement_timeout = '30s'" | psql -v ON_ERROR_STOP=1
    say "the edge and Forgejo"
    certs
    pick "$R/platform.yaml" 'Gateway|HTTPRoute' '.*' | kubectl apply -f - >/dev/null
    release forgejo
    until [ "$(status "$FJ/api/v1/user")" = 200 ]; do sleep 5; done
    say "Forgejo's organisation, repositories and accounts"
    repos
    seed
    logins
    say "the store, from the live store"
    store
    if moves_nodes; then
      say "the nodes pull through the store, with its login"
      cp "$STATE/talos/talosconfig" "$repo/talos/talosconfig"
      (cd "$repo" && sh talos/registry-mirrors.sh 10.0.1.10 10.0.1.11 10.0.1.12)
    fi
    say "cert-manager, whose resources the platform holds"
    release cert-manager
    say "Flux on clusters/trial"
    kubectl apply --server-side --force-conflicts -f "$R/flux.yaml" >/dev/null
    say "OpenBao"
    unseal
    BAO_TOKEN=$(var OPENBAO_ROOT_TOKEN) bash "$repo/scripts/openbao-config-bootstrap.sh"
    # Flux applies the factory's gate namespace once the platform is ready; its
    # pod needs Secret gate-keys, which the seed writes only into an existing
    # namespace, and the wait on the factory's Kustomization fails without it
    until kubectl get namespace factory-agents-gate-factory >/dev/null 2>&1; do sleep 5; done
    seed
    FORGEJO_URL=$FJ bash "$repo/scripts/setup-factory-merge.sh"
    until kubectl -n forgejo get cronjob console-oauth >/dev/null 2>&1; do sleep 5; done
    kubectl -n factory get secret console-oauth >/dev/null 2>&1 ||
      kubectl -n forgejo create job "console-oauth-trial-$(date +%s)" --from=cronjob/console-oauth >/dev/null
    ;;
  card)
    say "the demo project, registered by factoryd"
    t0=$(date +%s)
    until [ "$(status "$FJ/api/v1/repos/demo/demo/branches/main")" = 200 ] &&
      fj "$FJ/api/v1/repos/demo/demo/labels" | jq -e 'any(.[]; .name == "agent")' >/dev/null; do
      [ $(($(date +%s) - t0)) -lt 900 ] || die "demo/demo is not registered after 15 minutes: kubectl -n factory logs deploy/factoryd"
      sleep 10
    done
    mem() { kubectl get --raw /api/v1/nodes/sf-0/proxy/stats/summary | jq '.node.memory.workingSetBytes / 1048576 | floor'; }
    echo "node working set before the card: $(mem) MiB"
    # sebastian, a writer and an assignee of every factory project, files it;
    # its reproduction fails at the base and passes once a line is added
    lines=$( (fj "$FJ/api/v1/repos/demo/demo/raw/load.txt" 2>/dev/null || true) | wc -l)
    tok=$(token sebastian trial-card '["write:issue","read:repository","read:user"]')
    agent=$(fj "$FJ/api/v1/repos/demo/demo/labels" | jq '.[] | select(.name == "agent") | .id')
    n=$(jq -n --argjson l "$agent" --arg r "test \"\$(cat load.txt 2>/dev/null | wc -l)\" -gt $lines" '{title: "Add a timestamp line to load.txt", labels: [$l],
      body: ("Append one timestamp line, the output of the date command, to load.txt at the root of the repository. Keep the lines that are there. It changes no code.\n\n```repro\n" + $r + "\n```\n")}' |
      curl -fsS -H "Authorization: token $tok" -H 'Content-Type: application/json' -X POST "$FJ/api/v1/repos/demo/demo/issues" -d @- | jq .number)
    say "filed: demo/demo#$n, by sebastian, label agent"
    peak=0 pods=$R/card-pods.txt
    : >"$pods"
    t0=$(date +%s)
    while :; do
      m=$(mem)
      [ "${m:-0}" -le "$peak" ] || peak=$m
      kubectl get pods -A -o json | jq -r '.items[] | select(.spec.runtimeClassName == "gvisor" and (.metadata.namespace | startswith("factory-agents-")))
      | "\(.metadata.namespace)/\(.metadata.name) runtimeClass \(.spec.runtimeClassName), image \(.spec.containers[0].image | split("@")[0]), \(.spec.containers[0].resources.requests.memory) requested"' |
        while read -r line; do grep -qxF "$line" "$pods" || {
          echo "$line" >>"$pods"
          echo "sandbox pod: $line"
        }; done
      row=$(psql -d gateway -F ' ' -c "SELECT id, coalesce(nullif(track, ''), '-'), status, pr_number, coalesce(nullif(merge_commit, ''), '-'), coalesce(nullif(gate, ''), '-') FROM tasks WHERE repository = 'demo/demo' AND issue_number = $n")
      [ "$row" = "${last:-}" ] || {
        echo "card: $row"
        last=$row since=$(date +%s)
      }
      read -r id track _ pull merge gate <<EOF
$row
EOF
      [ "$merge" = - ] || [ -z "$merge" ] || break
      # a card that waits for a human's approval does not merge by itself
      if [ "$gate" = approval ] && [ $(($(date +%s) - since)) -gt 120 ]; then
        fj "$FJ/api/v1/repos/demo/demo/issues/$pull/comments" | jq -r '.[].body' | tail -40
        die "card $id waits for a human's approval of pull request #$pull (the comments above say why)"
      fi
      [ $(($(date +%s) - t0)) -lt 3600 ] || die "no merge after an hour; the card: $row"
      sleep 5
    done
    pr=$(fj "$FJ/api/v1/repos/demo/demo/pulls/$pull")
    head=$(printf "%s" "$pr" | jq -r .head.sha)
    echo "== the card's path"
    echo "filed:   demo/demo#$n by sebastian"
    echo "track:   $track (card $id)"
    sed 's/^/session: /' "$pods"
    [ -s "$pods" ] || die "no sandbox pod under gVisor was seen"
    echo "handler: RuntimeClass gvisor runs $(kubectl get runtimeclass gvisor -o jsonpath='{.handler}')"
    echo "checks:  $(fj "$FJ/api/v1/repos/demo/demo/commits/$head/status" | jq -r '"\(.state): " + ([.statuses[] | "\(.context) \(.status)"] | join(", "))')"
    echo "merged:  pull request #$pull $(printf "%s" "$pr" | jq -r '"\(.title) from \(.head.repo.full_name // .head.label), merged \(.merged) by \(.merged_by.login) at \(.merged_at), merge commit \(.merge_commit_sha)"')"
    echo "main:    $(fj "$FJ/api/v1/repos/demo/demo/branches/main" | jq -r .commit.id), load.txt: $(fj "$FJ/api/v1/repos/demo/demo/raw/load.txt" | tr '\n' ' ')"
    echo "memory:  node working set peaked at $peak MiB during the card"
    [ "$(printf "%s" "$pr" | jq -r .merged)" = true ] || die "pull request #$pull is not merged"
    ;;
  check)
    say "every part healthy"
    kubectl get helmrelease -A
    kubectl -n platform get cluster sf-cluster
    [ "$(kubectl -n platform exec openbao-0 -- bao status -format=json | jq -r .sealed)" = false ] || die "OpenBao is sealed"
    echo "OpenBao: unsealed"
    for d in factoryd factory-gateway fake-provider s3; do kubectl -n factory rollout status "deploy/$d" --timeout=2m; done
    dummies
    refuse "$R/platform.yaml" "$R/flux.yaml" "$R/code.yaml"
    kubectl get deploy,statefulset,cronjob,helmrelease,cluster -A -o yaml >"$R/running.yaml"
    refuse "$R/running.yaml"
    echo "no live bucket, archive, mirror or provider key, rendered or running"
    ;;
  *) die "unknown command $1" ;;
esac
