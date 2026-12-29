#!/usr/bin/env bash
# Creates every missing imperative secret of the rebuild recipe from .env.tools/.env.seed and leaves
# an existing one as it is (to replace one, delete it first). Prints names, no values.
set -euo pipefail
TOOLS_ENV=${TOOLS_ENV:-$HOME/repos/ai-software-factory/.env.tools}
SEED_ENV=${SEED_ENV:-$HOME/repos/ai-software-factory/.env.seed}
set -a
source "$TOOLS_ENV"
source "$SEED_ENV"
set +a
# The machine accounts' passwords are generated into the seed env
# once, never printed.
for key in FORGEJO_FACTORY_ADMIN_PASSWORD FORGEJO_CONTROLLER_PASSWORD SF_PG_FACTORY_READER_PASSWORD; do
  if [ -z "${!key:-}" ]; then
    v=$(openssl rand -hex 16)
    printf -v "$key" '%s' "$v"
    printf '\n%s=%s\n' "$key" "${!key}" >>"$SEED_ENV"
    echo "$SEED_ENV: $key generated"
  fi
done
unset v
kubectl apply -f "$(dirname "$0")/../k8s/platform/namespaces.yaml" >/dev/null
k() { # -n <namespace> create secret <type> <name> ...
  if kubectl -n "$2" get secret "$6" >/dev/null 2>&1; then
    echo "$2/$6: exists"
  else
    kubectl "$@" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    echo "$2/$6: created"
  fi
}
P=platform
k -n $P create secret generic app-secret --type=kubernetes.io/basic-auth --from-literal=username=app --from-literal=password="$SF_PG_APP_PASSWORD"
for r in forgejo litellm temporal; do
  v=SF_PG_${r^^}_PASSWORD
  k -n $P create secret generic pg-$r --type=kubernetes.io/basic-auth --from-literal=username=$r --from-literal=password="${!v}"
  kubectl -n $P label secret pg-$r cnpg.io/reload=true --overwrite >/dev/null
done
k -n $P create secret generic cnpg-s3-creds --from-literal=ACCESS_KEY_ID="$HETZNER_S3_ACCESS_KEY_ID" --from-literal=ACCESS_SECRET_KEY="$HETZNER_S3_SECRET_ACCESS_KEY"
# Athens's key belongs to a second Hetzner project that holds no bucket, so
# the cache bucket's policy is all it reaches. The bucket's own project
# sets the policy, which also shuts every other key out of the objects.
# A base without Athens (the trial) has no Athens key and sets no policy.
if [ -n "${ATHENS_S3_PROJECT_ID:-}" ]; then
  k -n $P create secret generic athens-s3-creds --from-literal=ACCESS_KEY_ID="$ATHENS_S3_ACCESS_KEY_ID" --from-literal=ACCESS_SECRET_KEY="$ATHENS_S3_SECRET_ACCESS_KEY"
  AWS_ACCESS_KEY_ID=$HETZNER_S3_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY=$HETZNER_S3_SECRET_ACCESS_KEY \
    aws --endpoint-url https://fsn1.your-objectstorage.com --region fsn1 s3api put-bucket-policy --bucket aisoftwarefactory-gomod \
    --policy "$(envsubst '$ATHENS_S3_PROJECT_ID $ATHENS_S3_ACCESS_KEY_ID' <"$(dirname "$0")/../k8s/platform/athens/bucket-policy.json")" >/dev/null
  echo "aisoftwarefactory-gomod: bucket policy set"
else
  echo "athens: skipped, no ATHENS_S3_PROJECT_ID"
fi
k -n $P create secret generic litellm-master-key --from-literal=masterkey="$LITELLM_MASTER_KEY"
k -n $P create secret generic litellm-qwen --from-literal=ALIBABA_CLOUD_KEY="$ALIBABA_CLOUD_KEY"
# The GLM Coding Plan trial (roadmap 207): the subscription key. A dedicated
# ZAI_CODING_KEY once the console holds one; today the plan's only key (the
# probe's Z_AI_KEY) carries the trial.
k -n $P create secret generic litellm-zai --from-literal=ZAI_CODING_KEY="${ZAI_CODING_KEY:-$Z_AI_KEY}"
# The premium class: the OpenAI API key, OPENAI_API_TOKEN in
# .env.tools. Without one the secret holds an empty key, the premium
# deployment fails every call and LiteLLM's router serves it on big; to add
# the key, delete the secret, run this again and restart LiteLLM.
k -n $P create secret generic litellm-openai --from-literal=OPENAI_API_KEY="${OPENAI_API_TOKEN:-}"
F=forgejo
k -n $F create secret generic forgejo-secret-key --from-literal=SECRET_KEY="$FORGEJO_SECRET_KEY"
# The chart's site admin: the machine account factory-admin,
# which every tool of the factory logs in as; no tool uses sebastian's account.
k -n $F create secret generic forgejo-admin-secret --from-literal=username=factory-admin --from-literal=password="$FORGEJO_FACTORY_ADMIN_PASSWORD"
# factory/forgejo-admin in OpenBao: the same login, which factoryd's
# registration reads (role factoryd); the raft snapshot carries it
# across a rebuild. Root token and password go over stdin; an existing
# secret is left as it is unless it names another user: then its versions
# are destroyed and it is written anew. Needs OpenBao unsealed with the
# factory mount (Rebuild step 7): before that it is skipped.
bao_admin() {
  printf '%s\n%s\n' "$OPENBAO_ROOT_TOKEN" "$FORGEJO_FACTORY_ADMIN_PASSWORD" | kubectl -n $P exec -i openbao-0 -- sh -c '
    IFS= read -r BAO_TOKEN; IFS= read -r pw; export BAO_TOKEN
    if ! bao secrets list -format=json 2>/dev/null | grep -q "\"factory/\""; then
      echo "openbao factory/forgejo-admin: skipped, OpenBao is sealed, refuses OPENBAO_ROOT_TOKEN or has no mount factory yet; run this script again after step 7"
    else
      had=$(bao kv get -mount=factory -field=username forgejo-admin 2>/dev/null || true)
      if [ "$had" = factory-admin ]; then
        echo "openbao factory/forgejo-admin: exists"
      else
        [ -z "$had" ] || bao kv metadata delete -mount=factory forgejo-admin >/dev/null
        printf "%s" "$pw" | bao kv put -mount=factory forgejo-admin username=factory-admin password=- >/dev/null
        if [ -n "$had" ]; then echo "openbao factory/forgejo-admin: rewritten for factory-admin (it held $had)"; else echo "openbao factory/forgejo-admin: created"; fi
      fi
    fi'
}
if [ -z "${OPENBAO_ROOT_TOKEN:-}" ]; then
  echo "openbao factory/forgejo-admin: skipped, OPENBAO_ROOT_TOKEN is not in .env.seed"
else
  bao_admin || echo "openbao factory/forgejo-admin: skipped, openbao-0 does not answer; run this script again after step 7"
fi
k -n $F create secret generic forgejo-db-creds --from-literal=password="$SF_PG_FORGEJO_PASSWORD"
# The token's duty is a write (push branches, open pull requests on GitHub),
# so a rotation is verified by a write-shaped probe: a throwaway pull request,
# opened and closed (roadmap 190). A read-only token never passes. Runs at
# creation only: to replace the token, delete the secret and run again.
github_mirror() {
  if [ -n "${GITHUB_MIRROR_PAT:-}" ]; then
    if kubectl -n $F get secret github-mirror >/dev/null 2>&1; then
      echo "$F/github-mirror: exists"
    else
      GR=sebastianrueckerai/ai-software-factory-code
      gh() { curl -sS -H "Authorization: Bearer $GITHUB_MIRROR_PAT" -H 'Accept: application/vnd.github+json' "$@"; }
      body=$(mktemp)
      code=$(gh -o "$body" -w '%{http_code}' "https://api.github.com/repos/$GR")
      [ "$code" = 200 ] || {
        echo "github-mirror: GITHUB_MIRROR_PAT cannot read $GR (HTTP $code): the write probe cannot run; not stored"
        rm -f "$body"; return 1
      }
      db=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("default_branch", "main"))' "$body")
      rm -f "$body"
      # the first branch without an open pull request (such a head answers 422)
      hb=""
      for b in $(gh "https://api.github.com/repos/$GR/branches?per_page=100" |
        python3 -c 'import json,sys
try:
    bs = json.load(sys.stdin)
    print("\n".join(b["name"] for b in bs if isinstance(bs, list) and b["name"] != sys.argv[1]))
except ValueError:
    pass' "$db"); do
        open=$(gh "https://api.github.com/repos/$GR/pulls?state=open&head=sebastianrueckerai:$b" |
          python3 -c 'import json,sys
try: print(len(json.load(sys.stdin)))
except ValueError: print(0)')
        [ "$open" = 0 ] && {
          hb=$b; break
        }
      done
      [ -n "$hb" ] || {
        echo "github-mirror: no branch on $GR without an open pull request to probe from; not stored"; return 1
      }
      body=$(mktemp)
      code=$(gh -o "$body" -w '%{http_code}' -X POST -d "{\"title\":\"throwaway token probe (seed-secrets)\",\"head\":\"$hb\",\"base\":\"$db\"}" "https://api.github.com/repos/$GR/pulls")
      if [ "$code" != 201 ]; then
        rm -f "$body"
        echo "github-mirror: GITHUB_MIRROR_PAT cannot open a pull request on $GR (HTTP $code): a token with a write duty is verified by a write; not stored"
        return 1
      fi
      n=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["number"])' "$body")
      rm -f "$body"
      code=$(gh -o /dev/null -w '%{http_code}' -X PATCH -d '{"state":"closed"}' "https://api.github.com/repos/$GR/pulls/$n")
      [ "$code" = 200 ] || {
        echo "github-mirror: throwaway pull request #$n opened but would not close (HTTP $code); not stored"; return 1
      }
      echo "github-mirror: probe passed (throwaway pull request #$n on $GR opened and closed)"
      k -n $F create secret generic github-mirror --from-literal=token="$GITHUB_MIRROR_PAT"
      unset db hb b open body code n
    fi
  else
    echo "github-mirror: skipped, GITHUB_MIRROR_PAT is not in .env.tools (CronJob push-mirrors waits for it)"
  fi
}
github_mirror || echo "github-mirror: not stored; the rest of the seed goes on (CronJob push-mirrors waits for it)"
k -n $F create secret generic hetzner-s3-creds --from-literal=access-key="$HETZNER_S3_ACCESS_KEY_ID" --from-literal=secret-key="$HETZNER_S3_SECRET_ACCESS_KEY"
A=factory
k -n $A create secret generic factory-db-creds --from-literal=username=gateway --from-literal=password="$SF_PG_GATEWAY_PASSWORD"
# The read-only role the factory's gate reads the database as. bases/local/factory.sh
# creates it beside gateway, and the README's rebuild step names it for the rented
# base. gate-keys below copies its password as pg, which the gate's pgbouncer logs in with.
k -n $A create secret generic factory-reader-creds --from-literal=username=factory_reader --from-literal=password="$SF_PG_FACTORY_READER_PASSWORD"
k -n $A create secret generic litellm-master-key --from-literal=masterkey="$LITELLM_MASTER_KEY"
k -n $A create secret generic forgejo-bot-creds --from-literal=password="$FORGEJO_BOT_PASSWORD"
k -n $A create secret generic factory-s3-creds --from-literal=access-key-id="$HETZNER_S3_ACCESS_KEY_ID" --from-literal=secret-access-key="$HETZNER_S3_SECRET_ACCESS_KEY"
k -n $A create secret generic factoryd-webhook --from-literal=secret="$FORGEJO_WEBHOOK_SECRET"
k -n $A create secret generic factoryd-intake --from-literal=token="$(openssl rand -hex 32)"
k -n $A create secret generic gateway-factoryd --from-literal=token="$(openssl rand -hex 32)"
k -n $A create secret generic gateway-tool-keys --from-literal=FIRECRAWL_KEY="$FIRECRAWL_KEY" --from-literal=REPLICATE_KEY="$REPLICATE_KEY" --from-literal=FAL_AI_KEY="$FAL_AI_KEY" --from-literal=TYPESAFE_AI_KEY="$TYPESAFE_AI_KEY"
k -n $A create secret generic hetzner-ci --from-literal=token="$HETZNER_CI_KEY"
k -n $A create secret generic hetzner-agent --from-literal=token="$HETZNER_AGENT_KEY"
# The messengers' keys (roadmap 145): Telegram's bot and Discord's app and
# bot, all optional; a key left empty seats no messenger, and without any of
# them the secret stays away and notifications stay off.
if [ -n "${TELEGRAM_BOT_KEY:-}${DISCORD_CLIENT_ID:-}${DISCORD_CLIENT_SECRET:-}${DISCORD_BOT_TOKEN:-}" ]; then
  k -n $A create secret generic factoryd-messengers \
    --from-literal=telegram_bot_key="${TELEGRAM_BOT_KEY:-}" \
    --from-literal=discord_client_id="${DISCORD_CLIENT_ID:-}" \
    --from-literal=discord_client_secret="${DISCORD_CLIENT_SECRET:-}" \
    --from-literal=discord_bot_token="${DISCORD_BOT_TOKEN:-}"
else
  echo "$A/factoryd-messengers: skipped, no messenger key in .env.tools (notifications stay off)"
fi
# ClickHouse reads the cold-storage key pair as XML through include_from (config.d/storage.xml in the SigNoz HelmRelease).
k -n $P create secret generic signoz-s3 --from-literal=s3.xml="<clickhouse><signoz_s3_access_key_id>$HETZNER_S3_ACCESS_KEY_ID</signoz_s3_access_key_id><signoz_s3_secret_access_key>$HETZNER_S3_SECRET_ACCESS_KEY</signoz_s3_secret_access_key></clickhouse>"
k -n $P create secret generic signoz-root --from-literal=email=mail@sebastianruecker.com --from-literal=password="$SIGNOZ_ADMIN_PASSWORD"
k -n $P create secret generic cloudflare-dns-token --from-literal=api-token="$CLOUDFLARE_DNS_TOKEN"
# ClickHouse's user admin, as which SigNoz's server, collector and schema migrator log in (the SigNoz HelmRelease's
# post-renderer points their env and the installation at it); hex, since it stands in their DSNs.
k -n $P create secret generic signoz-clickhouse --from-literal=password="$(openssl rand -hex 32)"
# The operator's own ClickHouse user (the SigNoz HelmRelease's valuesFrom): the chart's default is public.
k -n $P create secret generic signoz-clickhouse-operator-password --from-literal=password="$(openssl rand -hex 32)"
# Secrets two namespaces read with one value: the value comes from the copy
# that exists, else it is minted, and the missing copy is created.
shared() { # <name> <key> <namespace>...: prints the value
  local name=$1 key=$2 n v=""; shift 2
  for n in "$@"; do
    v=$(kubectl -n "$n" get secret "$name" -o "jsonpath={.data.$key}" 2>/dev/null | base64 -d) && [ -n "$v" ] && break
  done
  # the suffix meets SigNoz's password rule (upper, lower, digit, symbol)
  printf '%s' "${v:-$(openssl rand -hex 30)Aa1-}"
}
# SigNoz's webhook channel factoryd authenticates to factoryd with it; the signoz-objects job writes the channel.
pw=$(shared signoz-webhook password $A $P)
for n in $A $P; do k -n "$n" create secret generic signoz-webhook --from-literal=password="$pw"; done
# factoryd's SigNoz viewer; the signoz-objects job creates the account from the platform copy.
pw=$(shared signoz-factoryd password $A $P)
for n in $A $P; do k -n "$n" create secret generic signoz-factoryd --from-literal=email=factoryd@aisoftwarefactory.world --from-literal=password="$pw"; done
unset pw
# The Forgejo pass, as factory-admin. Needs Forgejo up with factory-admin
# (the chart makes it at Forgejo's start from forgejo-admin-secret): before
# that it is skipped, run again after step 6.
FJ=${FORGEJO_URL:-https://git.aisoftwarefactory.world}/api/v1
IR=sf/ai-software-factory-infra
fj() { curl -sS -u "factory-admin:$FORGEJO_FACTORY_ADMIN_PASSWORD" -H 'Content-Type: application/json' "$@"; }
# <login> <email> <variable holding the password> <site admin true|false>:
# created when missing, never touched when it exists
account() {
  if [ "$(fj -o /dev/null -w '%{http_code}' "$FJ/users/$1")" = 200 ]; then
    echo "user $1: exists"
    return
  fi
  V=${!3} jq -n --arg u "$1" --arg e "$2" '{username: $u, email: $e, password: $ENV.V, must_change_password: false}' |
    fj -o /dev/null -w "user $1: %{http_code}\n" -X POST "$FJ/admin/users" -d @-
  [ "$4" = false ] || fj -o /dev/null -w "user $1 site admin: %{http_code}\n" -X PATCH "$FJ/admin/users/$1" -d '{"admin":true}'
}
if [ "$(fj -o /dev/null -w '%{http_code}' "$FJ/repos/$IR")" != 200 ]; then
  echo "forgejo: skipped, Forgejo does not answer for $IR as factory-admin yet; run this script again after step 6"
else
  # the human (no tool logs in as him) and the controller's own account
  account sebastian admin@aisoftwarefactory.world FORGEJO_ADMIN_PASSWORD true
  account controller controller@aisoftwarefactory.world FORGEJO_CONTROLLER_PASSWORD false
  # idempotent: every run converges them
  for r in sf/ai-software-factory-code $IR sf/ai-software-factory; do
    fj -o /dev/null -w "controller write collaborator on $r: %{http_code}\n" -X PUT "$FJ/repos/$r/collaborators/controller" -d '{"permission":"write"}'
  done
  # forgejo-config (factory): factoryd reads the configuration tree factory/
  # of this repository with it. The user factory-config is a read
  # collaborator on this repository and nothing else, its token
  # read:repository limited to it. The same pass lets factory-agent file the
  # config_rejected issues here, and write: it merges the imager's pin pull
  # requests, which change a project file's images block and nothing else.
  if [ "$(fj -o /dev/null -w '%{http_code}' "$FJ/users/factory-config")" != 200 ]; then
    fj -o /dev/null -w 'factory-config user: %{http_code}\n' -X POST "$FJ/admin/users" \
      -d "{\"username\":\"factory-config\",\"email\":\"factory-config@factory.local\",\"password\":\"$(openssl rand -hex 24)\",\"must_change_password\":false,\"visibility\":\"private\"}"
  fi
  fj -o /dev/null -w 'factory-config read collaborator: %{http_code}\n' -X PUT "$FJ/repos/$IR/collaborators/factory-config" -d '{"permission":"read"}'
  fj -o /dev/null -w 'factory-agent write collaborator: %{http_code}\n' -X PUT "$FJ/repos/$IR/collaborators/factory-agent" -d '{"permission":"write"}'
  # the chain poller sees each project repository with the projects token
  # (factory-projects: its workflow list, RepoVisible; the run list reads
  # with the project file's tokens.actions); the grant holds without
  # factory-projects' membership in sf's Owners team
  for r in sf/ai-software-factory-code $IR; do
    fj -o /dev/null -w "factory-projects read collaborator on $r: %{http_code}\n" -X PUT "$FJ/repos/$r/collaborators/factory-projects" -d '{"permission":"read"}'
  done
  # <repository> <name> <value>: PUT an Actions secret; fails on any answer
  # but 201 or 204
  put_secret() {
    local code
    code=$(V=$3 jq -n '{data: $ENV.V}' | fj -o /dev/null -w '%{http_code}' -X PUT "$FJ/repos/$1/actions/secrets/$2" -d @-)
    echo "$1 Actions secret $2: $code"
    [ "$code" = 201 ] || [ "$code" = 204 ]
  }
  revoke() { # <user> <token name>
    for id in $(fj "$FJ/users/$1/tokens?sudo=$1&limit=50" | jq -r --arg n "$2" '.[] | select(.name == $n) | .id'); do
      fj -o /dev/null -w "$1 revoke token $2 $id: %{http_code}\n" -X DELETE "$FJ/users/$1/tokens/$id?sudo=$1"
    done
  }
  CR=sf/ai-software-factory-code
  # main CI signs every image it pushes with the factory's cosign key
  # (roadmap 46). OpenBao keeps the pair's private half as factory/cosign
  # (private_key, the encrypted PEM cosign generate-key-pair writes, and
  # password), and the raft snapshot carries it across a rebuild; every run
  # PUTs it into the code repository's Actions secrets COSIGN_PRIVATE_KEY
  # and COSIGN_PASSWORD, which only main CI's image jobs read. The images
  # key, factory/images-cosign, goes the same way into
  # IMAGES_COSIGN_PRIVATE_KEY and IMAGES_COSIGN_PASSWORD, which only
  # project-image.yml reads. Read with the root token over stdin, never
  # printed. No pair yet: scripts/cosign-keygen.sh [--images] makes one.
  for pair in cosign:COSIGN images-cosign:IMAGES_COSIGN; do
    kv=${pair%:*} var=${pair#*:}
    if [ -z "${OPENBAO_ROOT_TOKEN:-}" ]; then
      echo "$CR signing Actions secrets: skipped, OPENBAO_ROOT_TOKEN is not in .env.seed"
    elif ! cosign=$(printf '%s\n' "$OPENBAO_ROOT_TOKEN" | kubectl -n $P exec -i openbao-0 -- sh -c '
        IFS= read -r BAO_TOKEN; export BAO_TOKEN
        bao kv get -mount=factory -format=json '"$kv"' 2>/dev/null' |
      jq -ce '.data.data | select(.private_key != "" and .password != "")' 2>/dev/null); then
      echo "$CR signing Actions secrets: skipped, OpenBao holds no factory/$kv, is sealed or does not answer (scripts/cosign-keygen.sh makes the pair)"
    else
      put_secret "$CR" "${var}_PRIVATE_KEY" "$(printf '%s' "$cosign" | jq -r .private_key)" || exit 1
      put_secret "$CR" "${var}_PASSWORD" "$(printf '%s' "$cosign" | jq -r .password)" || exit 1
    fi
  done
  unset cosign
  if kubectl -n $A get secret forgejo-config >/dev/null 2>&1; then
    echo "$A/forgejo-config: exists"
  else
    for id in $(fj "$FJ/users/factory-config/tokens?sudo=factory-config" | python3 -c 'import json,sys; print(" ".join(str(t["id"]) for t in json.load(sys.stdin) if t["name"]=="factory-config"))'); do
      fj -o /dev/null -w "factory-config revoke token $id: %{http_code}\n" -X DELETE "$FJ/users/factory-config/tokens/$id?sudo=factory-config"
    done
    tok=$(fj -X POST "$FJ/users/factory-config/tokens?sudo=factory-config" \
      -d '{"name":"factory-config","scopes":["read:repository"],"repositories":[{"owner":"sf","name":"ai-software-factory-infra"}]}' |
      python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin).get("sha1", ""))' || true)
    [ -n "$tok" ] || {
      echo "$A/forgejo-config: mint failed, no secret written"; exit 1
    }
    kubectl -n $A create secret generic forgejo-config --from-literal=token="$tok" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    echo "$A/forgejo-config: created (${#tok} chars)"
    unset tok
  fi
  # forgejo-docs (factory): the chat's write_doc commits docs/ of the
  # document repository with it, straight to master (roadmap 239, the
  # 2026-10-13 plan). The user factory-docs is a write collaborator on
  # sf/ai-software-factory and nothing else, its token write:repository
  # limited to it. A new token passes a write probe before it is stored: a
  # file on a fresh branch, then the branch's delete; one that fails it is
  # revoked and no secret is written.
  DR=sf/ai-software-factory
  if [ "$(fj -o /dev/null -w '%{http_code}' "$FJ/users/factory-docs")" != 200 ]; then
    fj -o /dev/null -w 'factory-docs user: %{http_code}\n' -X POST "$FJ/admin/users" \
      -d "{\"username\":\"factory-docs\",\"email\":\"factory-docs@factory.local\",\"password\":\"$(openssl rand -hex 24)\",\"must_change_password\":false,\"visibility\":\"private\"}"
  fi
  fj -o /dev/null -w 'factory-docs write collaborator: %{http_code}\n' -X PUT "$FJ/repos/$DR/collaborators/factory-docs" -d '{"permission":"write"}'
  # an agent session of a project whose chat.doc_repo names it reads the
  # document repository's text files at /workspace/docs, through its read
  # token minted for factory-agent, so factory-agent reads it
  fj -o /dev/null -w 'factory-agent read collaborator: %{http_code}\n' -X PUT "$FJ/repos/$DR/collaborators/factory-agent" -d '{"permission":"read"}'
  if kubectl -n $A get secret forgejo-docs >/dev/null 2>&1; then
    echo "$A/forgejo-docs: exists"
  else
    revoke_docs() {
      for id in $(fj "$FJ/users/factory-docs/tokens?sudo=factory-docs" | jq -r '.[] | select(.name == "factory-docs") | .id'); do
        fj -o /dev/null -w "factory-docs revoke token $id: %{http_code}\n" -X DELETE "$FJ/users/factory-docs/tokens/$id?sudo=factory-docs"
      done
    }
    revoke_docs
    tok=$(fj -X POST "$FJ/users/factory-docs/tokens?sudo=factory-docs" \
      -d '{"name":"factory-docs","scopes":["write:repository"],"repositories":[{"owner":"sf","name":"ai-software-factory"}]}' | jq -r '.sha1 // empty' || true)
    [ -n "$tok" ] || {
      echo "$A/forgejo-docs: mint failed, no secret written"; exit 1
    }
    probe=docs-probe-$(date +%s)
    code=$(jq -n --arg b "$probe" --arg c "$(printf 'write probe of the docs token' | base64)" \
      '{branch: "master", new_branch: $b, message: "docs token write probe", files: [{operation: "create", path: "probe.md", content: $c}]}' |
      curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: token $tok" -H 'Content-Type: application/json' -X POST "$FJ/repos/$DR/contents" -d @-)
    del=$(curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: token $tok" -X DELETE "$FJ/repos/$DR/branches/$probe")
    if [ "$code" != 201 ] || [ "$del" != 204 ]; then
      echo "$A/forgejo-docs: the write probe failed (commit $code, branch delete $del): token revoked, no secret written"
      revoke_docs
      exit 1
    fi
    kubectl -n $A create secret generic forgejo-docs --from-literal=token="$tok" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    echo "$A/forgejo-docs: created (${#tok} chars), the write probe passed"
    unset tok probe code del
  fi
  # The infra repository is a seed project (agents none): the
  # seed owns its webhook to factoryd, so its issues reach the human lane;
  # factoryd reports it. factoryd keeps the labels itself, as the bot,
  # with the issues write of team factory-issues-infra below. Idempotent: an existing hook to factoryd is left alone.
  HOOK=http://factoryd.factory.svc.cluster.local:8080/webhooks/forgejo
  if fj "$FJ/repos/$IR/hooks" | python3 -c 'import json,sys; sys.exit(0 if any(h["config"]["url"]==sys.argv[1] for h in json.load(sys.stdin)) else 1)' "$HOOK"; then
    echo "$IR webhook to factoryd: exists"
  else
    V="$FORGEJO_WEBHOOK_SECRET" python3 -c 'import json,os,sys; print(json.dumps({"type":"forgejo","active":True,"branch_filter":"*",
      "events":["issues","issue_assign","issue_label","issue_milestone","issue_comment",
        "workflow_run_success","workflow_run_failure","workflow_run_cancelled","workflow_run_skipped"],
      "config":{"url":sys.argv[1],"content_type":"json","secret":os.environ["V"]}}))' "$HOOK" |
      fj -o /dev/null -w "$IR webhook to factoryd: %{http_code}\n" -X POST "$FJ/repos/$IR/hooks" -d @-
  fi
  # Team factory-issues-infra in org sf: issues write, code read, on this
  # repository only, member factory-agent. With it the bot creates this
  # repository's labels and sets the state labels on its human-lane issues;
  # code read and main's push whitelist (unchanged) keep it from pushing.
  # Forgejo 15's units_map sets each unit's access on its own; every run
  # sets the units again and reads them back.
  tid=$(fj "$FJ/orgs/sf/teams?limit=50" | python3 -c 'import json,sys; print(next((str(t["id"]) for t in json.load(sys.stdin) if t["name"]=="factory-issues-infra"), ""))')
  if [ -z "$tid" ]; then
    tid=$(fj -X POST "$FJ/orgs/sf/teams" -d '{"name":"factory-issues-infra","description":"factory-agent: issue labels on the infra repository","includes_all_repositories":false,"can_create_org_repo":false,"units":["repo.code","repo.issues"],"units_map":{"repo.code":"read","repo.issues":"write"}}' |
      python3 -c 'import json,sys; print(json.load(sys.stdin).get("id", ""))' || true)
    [ -n "$tid" ] || {
      echo "team factory-issues-infra: create failed"; exit 1
    }
    echo "team factory-issues-infra: created ($tid)"
  fi
  UNITS='{"name":"factory-issues-infra","includes_all_repositories":false,"can_create_org_repo":false,"units":["repo.code","repo.issues"],"units_map":{"repo.code":"read","repo.issues":"write"}}'
  fj -o /dev/null -w "team factory-issues-infra units: %{http_code}\n" -X PATCH "$FJ/teams/$tid" -d "$UNITS"
  fj "$FJ/teams/$tid" | python3 -c 'import json,sys
t = json.load(sys.stdin)
units = {k: v for k, v in (t.get("units_map") or {}).items() if v != "none"}
if units != {"repo.code": "read", "repo.issues": "write"} or t.get("includes_all_repositories"):
    sys.exit("team factory-issues-infra: units %s, all repositories %s: want repo.code read, repo.issues write, this repository only" % (units, t.get("includes_all_repositories")))
print("team factory-issues-infra units: repo.code read, repo.issues write")'
  fj -o /dev/null -w "team factory-issues-infra repository $IR: %{http_code}\n" -X PUT "$FJ/teams/$tid/repos/$IR"
  fj -o /dev/null -w "team factory-issues-infra member factory-agent: %{http_code}\n" -X PUT "$FJ/teams/$tid/members/factory-agent"
  # anyone or anything else in the team is a human's doing: logged, left alone
  fj "$FJ/teams/$tid/members?limit=50" | python3 -c 'import json,sys
for u in json.load(sys.stdin):
    if u["login"] != "factory-agent": print("team factory-issues-infra: other member %s (left alone)" % u["login"])'
  fj "$FJ/teams/$tid/repos?limit=50" | python3 -c 'import json,sys
for r in json.load(sys.stdin):
    if r["full_name"] != sys.argv[1]: print("team factory-issues-infra: other repository %s (left alone)" % r["full_name"])' "$IR"
  # forgejo-registry-read (factory): the roller reads main CI's images with
  # it (review-task75 m1). User factory-registry-read is a member of team
  # factory-registry-read in org sf, whose one unit is repo.packages read on
  # no repository (org sf is private: Forgejo 15 grants its packages to team
  # members only, services/packages/perm.go); its token has the single scope
  # read:package, so it can overwrite no tag.
  if [ "$(fj -o /dev/null -w '%{http_code}' "$FJ/users/factory-registry-read")" != 200 ]; then
    fj -o /dev/null -w 'factory-registry-read user: %{http_code}\n' -X POST "$FJ/admin/users" \
      -d "{\"username\":\"factory-registry-read\",\"email\":\"factory-registry-read@factory.local\",\"password\":\"$(openssl rand -hex 24)\",\"must_change_password\":false,\"visibility\":\"private\"}"
  fi
  RUNITS='{"name":"factory-registry-read","description":"factory-registry-read: the roller reads main CI images (read:package)","includes_all_repositories":false,"can_create_org_repo":false,"permission":"read","units":["repo.packages"],"units_map":{"repo.packages":"read"}}'
  rtid=$(fj "$FJ/orgs/sf/teams?limit=50" | python3 -c 'import json,sys; print(next((str(t["id"]) for t in json.load(sys.stdin) if t["name"]=="factory-registry-read"), ""))')
  if [ -z "$rtid" ]; then
    rtid=$(fj -X POST "$FJ/orgs/sf/teams" -d "$RUNITS" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("id", ""))' || true)
    [ -n "$rtid" ] || {
      echo "team factory-registry-read: create failed"; exit 1
    }
    echo "team factory-registry-read: created ($rtid)"
  fi
  fj -o /dev/null -w "team factory-registry-read units: %{http_code}\n" -X PATCH "$FJ/teams/$rtid" -d "$RUNITS"
  fj "$FJ/teams/$rtid" | python3 -c 'import json,sys
t = json.load(sys.stdin)
units = {k: v for k, v in (t.get("units_map") or {}).items() if v != "none"}
if units != {"repo.packages": "read"} or t.get("includes_all_repositories") or t.get("permission") not in ("none", "read"):
    sys.exit("team factory-registry-read: units %s, all repositories %s, permission %s: want repo.packages read only" % (units, t.get("includes_all_repositories"), t.get("permission")))
print("team factory-registry-read units: repo.packages read")'
  fj -o /dev/null -w "team factory-registry-read member factory-registry-read: %{http_code}\n" -X PUT "$FJ/teams/$rtid/members/factory-registry-read"
  fj "$FJ/teams/$rtid/members?limit=50" | python3 -c 'import json,sys
logins = [u["login"] for u in json.load(sys.stdin)]
for l in logins:
    if l != "factory-registry-read": print("team factory-registry-read: other member %s (left alone)" % l)
if "factory-registry-read" not in logins: sys.exit("team factory-registry-read: factory-registry-read is not a member")
print("team factory-registry-read member: factory-registry-read")'
  fj "$FJ/teams/$rtid/repos?limit=50" | python3 -c 'import json,sys
for r in json.load(sys.stdin): print("team factory-registry-read: repository %s (left alone; the team needs none)" % r["full_name"])'
  minted=
  if kubectl -n $A get secret forgejo-registry-read >/dev/null 2>&1; then
    echo "$A/forgejo-registry-read: exists"
  else
    minted=1
    for id in $(fj "$FJ/users/factory-registry-read/tokens?sudo=factory-registry-read" | python3 -c 'import json,sys; print(" ".join(str(t["id"]) for t in json.load(sys.stdin) if t["name"]=="factory-registry-read"))'); do
      fj -o /dev/null -w "factory-registry-read revoke token $id: %{http_code}\n" -X DELETE "$FJ/users/factory-registry-read/tokens/$id?sudo=factory-registry-read"
    done
    tok=$(fj -X POST "$FJ/users/factory-registry-read/tokens?sudo=factory-registry-read" -d '{"name":"factory-registry-read","scopes":["read:package"]}' |
      python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin).get("sha1", ""))' || true)
    [ -n "$tok" ] || {
      echo "$A/forgejo-registry-read: mint failed, no secret written"; exit 1
    }
    kubectl -n $A create secret generic forgejo-registry-read --from-literal=token="$tok" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    echo "$A/forgejo-registry-read: created (${#tok} chars)"
    unset tok
  fi
  # Image pulls (pull secret forgejo-registry: in factory, which factoryd
  # copies into every CI and agent namespace, in the namespaces whose pods
  # run the store's copies, and in flux-system, where the OCI charts come
  # from the store; forgejo-charts there is the same login as the username
  # and password the store's Helm repository takes) and the config check's
  # registry login (this repository's REGISTRY_USER and REGISTRY_PASSWORD)
  # and the image pull of main CI's copy job (the code
  # repository's STORE_READ_USER and STORE_READ_PASSWORD) only read: sf's
  # images and upstream's copies. They take the same read:package token, and
  # follow it when it is minted again.
  rtok=$(kubectl -n $A get secret forgejo-registry-read -o 'jsonpath={.data.token}' | base64 -d)
  # before flux bootstrap makes it, so Flux's first sync reads the charts
  kubectl get namespace flux-system >/dev/null 2>&1 || kubectl create namespace flux-system >/dev/null
  if [ "$(kubectl -n flux-system get secret forgejo-charts -o 'jsonpath={.data.password}' 2>/dev/null | base64 -d)" = "$rtok" ]; then
    echo "flux-system/forgejo-charts: exists"
  else
    kubectl -n flux-system create secret generic forgejo-charts --from-literal=username=factory-registry-read --from-literal=password="$rtok" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    echo "flux-system/forgejo-charts: written for factory-registry-read"
  fi
  # <namespace>: its pull secret forgejo-registry, written when it differs from the token's
  pull_secret() {
    local pull
    pull=$(kubectl -n "$1" get secret forgejo-registry -o 'jsonpath={.data.\.dockerconfigjson}' 2>/dev/null | base64 -d | jq -c '[.auths[] | .username, .password]' 2>/dev/null || true)
    if [ "$pull" = "$(jq -nc --arg t "$rtok" '["factory-registry-read", $t]')" ]; then
      echo "$1/forgejo-registry: exists"
    else
      kubectl -n "$1" create secret docker-registry forgejo-registry --docker-server=git.aisoftwarefactory.world --docker-username=factory-registry-read --docker-password="$rtok" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
      echo "$1/forgejo-registry: written for factory-registry-read"
    fi
  }
  for n in $A $P $F k8s-infra flux-system; do pull_secret "$n"; done
  # The factory's own gate (the code repository's k8s/gate-factory.yaml,
  # namespace factory-agents-gate-factory) pulls its image with
  # forgejo-registry and reads the factory's three repositories with a
  # read-only deploy key each, titled factory-read-gate as every gate's
  # (internal/projects/gate.go). Secret gate-keys holds the private halves
  # under owner_name and known_hosts, Forgejo's host key scanned in its own
  # pod and named as the gate reaches it. The Secret is written before
  # Forgejo gets a key, as factoryd writes a customer's, so a run cut
  # between the two leaves no key without its half. All of it waits for
  # Flux to have applied the namespace.
  GATE=factory-agents-gate-factory
  if ! kubectl get namespace $GATE >/dev/null 2>&1; then
    echo "$GATE: skipped, Flux has not applied the factory's gate yet; run this script again after it did"
  else
    pull_secret $GATE
    gate_data() { kubectl -n $GATE get secret gate-keys -o "jsonpath={.data.$1}" 2>/dev/null | base64 -d || true; }
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    # <key> <file>: gate-keys holds key with the file's content, by a patch that
    # leaves its other keys. The content goes through the file, never a command line.
    gate_key() {
      if kubectl -n $GATE get secret gate-keys >/dev/null 2>&1; then
        jq -nc --arg k "$1" --rawfile v "$2" '{stringData: {($k): $v}}' >"$work/patch"
        kubectl -n $GATE patch secret gate-keys --type merge --patch-file "$work/patch" >/dev/null
      else
        kubectl -n $GATE create secret generic gate-keys --from-file="$1=$2" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
      fi
    }
    gate_data known_hosts >"$work/known_hosts"
    if [ -s "$work/known_hosts" ]; then
      echo "$GATE/gate-keys known_hosts: exists"
    else
      # scanned in Forgejo's own pod, one line per key its server offers, named as the gate reaches it
      kubectl -n $F exec deploy/forgejo -c forgejo -- ssh-keyscan -T 10 -p 2222 127.0.0.1 2>/dev/null |
        awk '!/^#/ {print "forgejo-ssh.forgejo.svc.cluster.local", $2, $3}' >"$work/known_hosts" || true
      [ -s "$work/known_hosts" ] || {
        echo "$GATE/gate-keys: Forgejo's SSH answered no host key; nothing written"; exit 1
      }
      gate_key known_hosts "$work/known_hosts"
      echo "$GATE/gate-keys known_hosts: created"
    fi
    printf '%s' "$(kubectl -n $A get secret factory-reader-creds -o 'jsonpath={.data.password}' | base64 -d)" >"$work/pg"
    if [ "$(gate_data pg)" = "$(cat "$work/pg")" ]; then
      echo "$GATE/gate-keys pg: exists"
    else
      gate_key pg "$work/pg"
      echo "$GATE/gate-keys pg: written for factory_reader"
    fi
    for r in sf/ai-software-factory-code $IR sf/ai-software-factory; do
      key=${r%/*}_${r#*/}
      gate_data "$key" >"$work/$key"
      if [ -s "$work/$key" ]; then
        echo "$GATE/gate-keys $key: exists"
        chmod 600 "$work/$key" # ssh-keygen refuses a key file others may read
      else
        rm -f "$work/$key"
        ssh-keygen -q -t ed25519 -N '' -C 'factory read gate' -f "$work/$key"
        gate_key "$key" "$work/$key"
        echo "$GATE/gate-keys $key: created"
      fi
      public=$(ssh-keygen -y -f "$work/$key")
      # a key of the title that may write is junk: it goes
      for id in $(fj "$FJ/repos/$r/keys" | jq -r '.[] | select(.title == "factory-read-gate" and .read_only != true) | .id'); do
        fj -o /dev/null -w "$r deploy key factory-read-gate $id, writable, removed: %{http_code}\n" -X DELETE "$FJ/repos/$r/keys/$id"
      done
      if fj "$FJ/repos/$r/keys" | jq -e --arg p "$public" 'any(.[]; .title == "factory-read-gate" and .read_only == true and (.key | split(" ")[1]) == ($p | split(" ")[1]))' >/dev/null; then
        echo "$r deploy key factory-read-gate: exists"
      else
        V=$public jq -n '{title: "factory-read-gate", key: $ENV.V, read_only: true}' |
          fj -o /dev/null -w "$r deploy key factory-read-gate: %{http_code}\n" -X POST "$FJ/repos/$r/keys" -d @-
      fi
    done
  fi
  put_secret $CR STORE_READ_USER factory-registry-read || exit 1
  put_secret $CR STORE_READ_PASSWORD "$rtok" || exit 1
  put_secret $IR REGISTRY_USER factory-registry-read || exit 1
  put_secret $IR REGISTRY_PASSWORD "$rtok" || exit 1
  [ -z "$minted" ] || echo "factory-registry-read: minted anew; the nodes still hold the old login, run: sh talos/registry-mirrors.sh <node address>..."
  unset rtok pull minted
  # Org upstream is the store of the outside images (the code repository's
  # upstream-images.txt, roadmap 203): public, since a build's ADD and wget
  # carry no login (Sebastian, 2026-10-16); its copies hold only
  # digest-pinned public bytes. The code repository's main CI and factoryd's
  # copy pod write it as factory-upstream-copy.
  if [ "$(fj -o /dev/null -w '%{http_code}' "$FJ/orgs/upstream")" != 200 ]; then
    fj -o /dev/null -w 'org upstream: %{http_code}\n' -X POST "$FJ/orgs" \
      -d '{"username":"upstream","visibility":"public","description":"Copies of the outside images the factory uses (upstream-images.txt of the code repository)"}'
  fi
  vis=$(fj "$FJ/orgs/upstream" | jq -r .visibility)
  [ "$vis" = public ] || {
    echo "org upstream: visibility $vis, want public"; exit 1
  }
  echo "org upstream: public"
  unset vis
  # Main CI's other logins, one narrow account for each use, so a job's
  # secret opens that use alone. The store takes a deleted token for up to 24
  # hours more, so the account's rights are the bound.
  # <user> <org> <team>: the user is as factoryd's AdminEnsureUser makes one, no
  # admin, and in no team but this one; anyone else of that name is not adopted
  robot_ok() {
    local user teams
    user=$(fj "$FJ/users/$1") teams=$(fj "$FJ/user/teams?sudo=$1&limit=50")
    jq -ne --argjson u "$user" --argjson t "$teams" --arg n "$1" --arg want "$2/$3" \
      '$u.is_admin == false and $u.email == $n + "@factory.local" and all($t[]; .organization.name + "/" + .name == $want)' >/dev/null || {
      echo "user $1: an admin, with another email than $1@factory.local, or in another team than $2/$3: not used, look at it by hand"
      return 1
    }
  }
  # <user> <org> <team>: user, made when missing, is in team, which writes org's
  # packages and nothing else, on no repository; set again and read back on every run
  package_writer() {
    local id team
    [ "$(fj -o /dev/null -w '%{http_code}' "$FJ/users/$1")" = 200 ] ||
      fj -o /dev/null -w "$1 user: %{http_code}\n" -X POST "$FJ/admin/users" \
        -d "{\"username\":\"$1\",\"email\":\"$1@factory.local\",\"password\":\"$(openssl rand -hex 24)\",\"must_change_password\":false,\"visibility\":\"private\"}"
    robot_ok "$@" || return 1
    team=$(jq -nc --arg n "$3" '{name: $n, permission: "write", includes_all_repositories: false, can_create_org_repo: false,
      units: ["repo.packages"], units_map: {"repo.packages": "write"}}')
    id=$(fj "$FJ/orgs/$2/teams?limit=50" | jq -r --arg n "$3" '.[] | select(.name == $n) | .id')
    [ -n "$id" ] || id=$(fj -X POST "$FJ/orgs/$2/teams" -d "$team" | jq -r '.id // empty')
    [ -n "$id" ] || {
      echo "team $3 of $2: create failed"; return 1
    }
    fj -o /dev/null -w "team $3 of $2 units: %{http_code}\n" -X PATCH "$FJ/teams/$id" -d "$team"
    fj -o /dev/null -w "team $3 of $2 member $1: %{http_code}\n" -X PUT "$FJ/teams/$id/members/$1"
    if ! fj "$FJ/teams/$id" | jq -e '(.units_map | with_entries(select(.value != "none"))) == {"repo.packages": "write"} and (.includes_all_repositories | not)' >/dev/null ||
      ! fj "$FJ/teams/$id/members?limit=50" | jq -e --arg u "$1" 'any(.[]; .login == $u)' >/dev/null; then
      echo "team $3 of $2: want repo.packages write only, on no repository, with member $1"
      return 1
    fi
    robot_ok "$@"
  }
  # <pair> <user> <scope> [<repository of sf>]: the code repository's Actions
  # secrets <pair>_USER and <pair>_PASSWORD hold user and its token main-ci of
  # that one scope, limited to the repository when one is named. No copy is
  # kept, so the token is minted and PUT only when one of the two secrets or a
  # token of exactly that scope and limit is missing (to replace it, or after a
  # SECRET_KEY change: delete one secret, run again); a failed PUT revokes it,
  # so the next run mints again.
  ci_login() {
    local body tok
    if fj "$FJ/users/$2/tokens?sudo=$2&limit=50" | jq -e --arg s "$3" --arg r "${4:+sf/$4}" \
      'any(.[]; .name == "main-ci" and .scopes == [$s] and ([.repositories[]?.full_name] | join(" ")) == $r)' >/dev/null &&
      grep -qx "$1_USER" <<<"$have" && grep -qx "$1_PASSWORD" <<<"$have"; then
      echo "$CR Actions secrets $1: exist"
      return
    fi
    revoke "$2" main-ci
    body=$(jq -nc --arg s "$3" --arg r "${4:-}" '{name: "main-ci", scopes: [$s]} + if $r == "" then {} else {repositories: [{owner: "sf", name: $r}]} end')
    tok=$(fj -X POST "$FJ/users/$2/tokens?sudo=$2" -d "$body" | jq -r '.sha1 // empty' || true)
    [ -n "$tok" ] || {
      echo "$CR Actions secrets $1: mint failed, nothing written"; return 1
    }
    if ! { put_secret $CR "$1_USER" "$2" && put_secret $CR "$1_PASSWORD" "$tok"; }; then
      revoke "$2" main-ci
      return 1
    fi
  }
  have=$(fj "$FJ/repos/$CR/actions/secrets?limit=50" | jq -r '.[].name')
  package_writer factory-package-push sf factory-package-push || exit 1
  ci_login STORE_PUSH factory-package-push write:package || exit 1
  package_writer factory-upstream-copy upstream upstream-copy || exit 1
  ci_login UPSTREAM_COPY factory-upstream-copy write:package || exit 1
  ci_login INFRA_READ factory-config read:repository "${IR#sf/}" || exit 1
  # The site admin's token that these logins replaced, and its two secrets: a
  # restored database can bring them back.
  revoke factory-admin factory-registry
  for name in REGISTRY_USER REGISTRY_PASSWORD; do
    ! grep -qx $name <<<"$have" ||
      fj -o /dev/null -w "$CR Actions secret $name removed: %{http_code}\n" -X DELETE "$FJ/repos/$CR/actions/secrets/$name"
  done
  unset have name
  # forgejo-commit-status (flux-system): Flux posts its Kustomizations'
  # results on this repository's commits with it (clusters/sf/notifications.yaml),
  # the statuses the infra project's chain requires. The controller's
  # write:repository token, limited to this repository.
  if kubectl -n flux-system get secret forgejo-commit-status >/dev/null 2>&1; then
    echo "flux-system/forgejo-commit-status: exists"
  else
    for id in $(fj "$FJ/users/controller/tokens?sudo=controller" | jq -r '.[] | select(.name == "forgejo-commit-status") | .id'); do
      fj -o /dev/null -w "controller revoke token forgejo-commit-status $id: %{http_code}\n" -X DELETE "$FJ/users/controller/tokens/$id?sudo=controller"
    done
    tok=$(fj -X POST "$FJ/users/controller/tokens?sudo=controller" \
      -d '{"name":"forgejo-commit-status","scopes":["write:repository"],"repositories":[{"owner":"sf","name":"ai-software-factory-infra"}]}' | jq -r '.sha1 // empty' || true)
    [ -n "$tok" ] || {
      echo "flux-system/forgejo-commit-status: mint failed, no secret written"; exit 1
    }
    kubectl -n flux-system create secret generic forgejo-commit-status --from-literal=token="$tok" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    echo "flux-system/forgejo-commit-status: created (${#tok} chars)"
    unset tok
  fi
fi
# forgejo-pat (flux-system) is a copy of Flux's bootstrap token, factory-admin's; runner-init and forgejo-ci-* are minted after Forgejo is up (see the infra README); CronJob console-oauth makes console-oauth.
for n in $P $F $A; do echo "$n: $(kubectl -n "$n" get secret -o name | wc -l) secrets"; done
