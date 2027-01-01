#!/usr/bin/env bash
# The merge bot factory-merge, the approver bot factory-gate, the chat bot
# factory-chat and main's protection on the code and the infra repository
# (README "The merge bot"), idempotent: creates each user if
# missing, makes it a write collaborator on its repositories, keeps the
# token in its secret (factory/forgejo-merge, factory/forgejo-gate,
# factory/forgejo-chat, key token) while that token reads main of each of
# them and carries exactly its scopes and otherwise mints a new one, and sets
# main's protection, then prints it. When a bot has older tokens, it restarts
# factoryd, which reads the tokens at boot, and revokes them once the old pod is
# gone, so factoryd merges on. A run that finds everything in place changes nothing and
# says so on every line. Logs in as the machine admin factory-admin
# (FORGEJO_FACTORY_ADMIN_PASSWORD from the seed env $SEED_ENV, Forgejo at
# $FORGEJO_URL) and needs kubectl context admin@sf. Prints no secret value
# and puts none on a command line: curl and kubectl read them from a pipe.
set -euo pipefail
set -a
source "${SEED_ENV:-$HOME/repos/ai-software-factory/.env.seed}"
set +a
F=${FORGEJO_URL:-https://git.aisoftwarefactory.world}/api/v1
R=sf/ai-software-factory-code
A="factory-admin:$FORGEJO_FACTORY_ADMIN_PASSWORD"
c() { curl -sS -K <(printf 'user = "%s"\n' "$A") -H 'Content-Type: application/json' "$@"; }
I=sf/ai-software-factory-infra
# 0. Forgejo drops a user without write from a whitelist: the controller must
# be a writer on both repositories (seed-secrets.sh) before anything changes
for r in $R $I; do
  perm=$(c "$F/repos/$r/collaborators/controller/permission" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("permission", ""))' || true)
  case $perm in write | admin) ;; *)
    echo "controller is not a writer on $r (\"$perm\"): run seed-secrets.sh first; nothing changed"; exit 1
    ;;
  esac
done
# 1. the bots: <user> <secret> <scopes, comma-separated> <repository>....
# The user comes from the site admin API, its password random and discarded
# (its token is minted with sudo); a write collaborator on the repositories
# and nowhere else; its one token, exactly the scopes, on those
# repositories only. Forgejo refuses a second token of one name, so a new
# token's name ends in the time. old collects "<user> <id>" of the others of
# that name; the user's tokens project-<name> are the projects' own.
old=()
bot() {
  local u=$1 s=$2 scopes=$3 tok r live id
  shift 3
  if [ "$(c -o /dev/null -w '%{http_code}' "$F/users/$u")" = 200 ]; then
    echo "user $u: exists"
  else
    pw=$(openssl rand -hex 24)
    printf '{"username":"%s","email":"%s@factory.local","password":"%s","must_change_password":false,"visibility":"private"}' "$u" "$u" "$pw" |
      c -o /dev/null -w "user $u: %{http_code}\n" -X POST "$F/admin/users" -d @-
    unset pw
  fi
  for r in "$@"; do
    if [ "$(c -o /dev/null -w '%{http_code}' "$F/repos/$r/collaborators/$u")" = 204 ] &&
      [ "$(c "$F/repos/$r/collaborators/$u/permission" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("permission", ""))')" = write ]; then
      echo "$u collaborator write on $r: no change"
    else
      c -o /dev/null -w "$u collaborator write on $r: %{http_code}\n" -X PUT "$F/repos/$r/collaborators/$u" -d '{"permission":"write"}'
    fi
  done
  tok=$(kubectl --context admin@sf -n factory get secret "$s" -o 'jsonpath={.data.token}' 2>/dev/null | base64 -d || true)
  live=${tok:+yes}
  for r in "$@"; do
    [ -n "$live" ] && [ "$(printf 'Authorization: token %s\n' "$tok" | curl -sS -o /dev/null -w '%{http_code}' -H @- "$F/repos/$r/branches/main")" = 200 ] || live=
  done
  # the listing names a token by its last eight characters and its scopes
  [ -n "$live" ] && live=$(c "$F/users/$u/tokens?sudo=$u&limit=50" | LAST8=${tok: -8} python3 -c 'import json,os,sys
want = sorted(sys.argv[1].split(","))
print(*(t["id"] for t in json.load(sys.stdin) if t.get("token_last_eight") == os.environ["LAST8"] and sorted(t.get("scopes") or []) == want))' "$scopes")
  for id in $(c "$F/users/$u/tokens?sudo=$u&limit=50" | python3 -c 'import json,sys
u = sys.argv[1]
print(*(t["id"] for t in json.load(sys.stdin) if t["name"] == u or t["name"].startswith(u + "-")))' "$u"); do
    [ "$id" = "$live" ] || old+=("$u $id")
  done
  if [ -n "$live" ]; then
    echo "secret factory/$s: no change"
    return
  fi
  tok=$(c -X POST "$F/users/$u/tokens?sudo=$u" -d "$(python3 -c 'import json,sys,time
u, scopes, *repos = sys.argv[1:]
print(json.dumps({"name": "%s-%d" % (u, time.time_ns()), "scopes": scopes.split(","), "repositories": [dict(zip(("owner", "name"), r.split("/"))) for r in repos]}))' "$u" "$scopes" "$@")" |
    python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin).get("sha1", ""))' || true)
  [ -n "$tok" ] || {
    echo "secret factory/$s: mint failed, nothing written"; exit 1
  }
  printf '%s' "$tok" | kubectl --context admin@sf -n factory create secret generic "$s" --from-file=token=/dev/stdin --dry-run=client -o yaml |
    kubectl --context admin@sf apply -f - >/dev/null
  echo "secret factory/$s: token written (${#tok} chars)"
}
bot factory-merge forgejo-merge write:repository $R $I
bot factory-gate forgejo-gate write:repository $R $I
# factory-chat: the project agent's own identity in every turn no human
# started; it comments, files and closes issues on both repositories (the
# infra project has a chat too) and is on no whitelist below
bot factory-chat forgejo-chat write:repository,write:issue $R $I
# <repository> <want, JSON>: PATCHes main's protection only when a field
# differs from want (lists compared as sets), then prints the fields that
# Forgejo holds and fails when one still differs
protect() {
  # prints nothing when every field is as wanted
  local differs='import json,sys
live, want = json.load(sys.stdin), json.loads(sys.argv[1])
for k, v in want.items():
    have = live.get(k)
    if (sorted(have or []) != sorted(v)) if isinstance(v, list) else have != v: print("%s is %s, want %s" % (k, have, v))'
  if [ -z "$(c "$F/repos/$1/branch_protections/main" | python3 -c "$differs" "$2")" ]; then
    echo "protection $1 main: no change"
  else
    c -o /dev/null -w "protection $1 main: %{http_code}\n" -X PATCH "$F/repos/$1/branch_protections/main" -d "$2"
  fi
  local live left
  live=$(c "$F/repos/$1/branch_protections/main")
  python3 -c 'import json,sys
live, want = json.load(sys.stdin), json.loads(sys.argv[1])
print({k: live.get(k) for k in [*want, "enable_status_check"]})' "$2" <<<"$live"
  left=$(python3 -c "$differs" "$2" <<<"$live")
  [ -z "$left" ] || {
    echo "protection $1 main: $left"; exit 1
  }
}
# 2. main's protection: factory-merge merges, factory-gate and the humans
# approve (Forgejo drops a user without write from a whitelist: the bots are
# writers by now)
protect $R '{
  "enable_push": true, "enable_push_whitelist": true, "push_whitelist_usernames": ["sebastian", "controller"], "push_whitelist_teams": [],
  "enable_merge_whitelist": true, "merge_whitelist_usernames": ["sebastian", "factory-merge"], "merge_whitelist_teams": [],
  "enable_approvals_whitelist": true, "approvals_whitelist_username": ["sebastian", "controller", "factory-gate"], "approvals_whitelist_teams": [],
  "required_approvals": 1, "apply_to_admins": true, "block_on_rejected_reviews": true, "dismiss_stale_approvals": true,
  "protected_file_patterns": "", "unprotected_file_patterns": ""}'
# 3. infra main: factory-merge merges beside factory-agent, and factory-gate
# may approve. It asks for no approval. The number stands here, so that this
# script also takes a main back that asked for one.
protect $I '{
  "push_whitelist_usernames": ["sebastian", "controller"],
  "enable_merge_whitelist": true, "merge_whitelist_usernames": ["sebastian", "controller", "factory-agent", "factory-merge"],
  "enable_approvals_whitelist": true, "approvals_whitelist_username": ["sebastian", "controller", "factory-gate"],
  "required_approvals": 0}'
# 4. factoryd reads the tokens at boot, so the older ones go only once every pod
# that may hold them is gone: a pod that ends finishes its work first, for up to
# 150 seconds, and rollout status does not wait for it. A pod whose container
# never started holds none. A run that broke off at any line is run again whole.
if [ ${#old[@]} -gt 0 ]; then
  k() { kubectl --context admin@sf -n factory "$@"; }
  holders=$(k get pods -l app=factoryd -o json | jq -r '.items[]
    | select(.status.phase != "Failed" and .status.phase != "Succeeded" and any(.status.containerStatuses[]?; (.containerID // "") != ""))
    | "pod/" + .metadata.name')
  if [ -n "$holders" ]; then
    mapfile -t pods <<<"$holders"
    k rollout restart deployment/factoryd
    k rollout status deployment/factoryd --timeout=10m
    for _ in {1..60}; do
      left=$(k get "${pods[@]}" --ignore-not-found -o name)
      [ -n "$left" ] || break
      sleep 5
    done
    [ -z "$left" ] || {
      echo "these pods of factoryd still hold the older tokens: ${left//$'\n'/ }; no token is revoked, run this script again"; exit 1
    }
  fi
  for t in "${old[@]}"; do
    read -r u id <<<"$t"
    c -o /dev/null -w "$u revoke token $id: %{http_code}\n" -X DELETE "$F/users/$u/tokens/$id?sudo=$u"
  done
fi
