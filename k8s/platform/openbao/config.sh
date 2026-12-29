#!/bin/sh
# The SSH CA, the gateway's Kubernetes auth, factoryd's read of the Forgejo
# admin's login and the key that signs the factory's images (see "OpenBao SSH
# CA" and "Image signing" in the README). Idempotent.
# BAO_TOKEN set: run with it (the bootstrap's root token); unset: log in as
# role openbao-config with the pod's token.
set -eu
trap '[ $? = 0 ] || echo "openbao-config: failed"' EXIT
if [ -z "${BAO_TOKEN:-}" ]; then
  BAO_TOKEN=$(bao write -field=token auth/kubernetes/login role=openbao-config jwt=@/var/run/secrets/openbao/token)
  export BAO_TOKEN
fi
changed=""
state() { bao read -format=json "$1" </dev/null 2>/dev/null | grep -v '"request_id"' || true; }
put() {
  p=$1; shift
  before=$(state "$p")
  bao write "$p" "$@" >/dev/null
  [ "$before" = "$(state "$p")" ] || changed="$changed $p"
}
# <name> <text>: a policy write bumps its version and modified time, so
# compare the text
policy() {
  [ "$(bao read -field=policy "sys/policies/acl/$1" 2>/dev/null || true)" != "$2" ] || return 0
  printf '%s\n' "$2" | bao write "sys/policies/acl/$1" policy=- >/dev/null
  changed="$changed sys/policies/acl/$1"
}
if ! bao secrets list -format=json | grep -q '"ssh-client-signer/"'; then
  bao secrets enable -path=ssh-client-signer ssh >/dev/null
  changed="$changed sys/mounts/ssh-client-signer"
fi
# A second write to config/ca makes a new CA the default and locks every
# running agent server out, so it runs only on the exact "no CA yet" answer.
# The CronJob's policy only reads config/ca; the bootstrap generates it.
if ! err=$(bao read ssh-client-signer/config/ca 2>&1 >/dev/null); then
  case $err in
    *"no default issuer currently configured"*) ;;
    *)
      printf '%s\n' "$err" >&2; exit 1
      ;;
  esac
  bao write ssh-client-signer/config/ca generate_signing_key=true key_type=ssh-ed25519 >/dev/null
  changed="$changed ssh-client-signer/config/ca"
fi
# any principal: 2.6.3 has no glob; a certificate is bound by the
# server's AuthorizedPrincipalsFile plus the gateway signing only for the task's own server
put ssh-client-signer/roles/factory-agent - <<'JSON'
{"key_type": "ca", "allow_user_certificates": true, "allowed_users": "*", "default_user": "unassigned",
 "ttl": "30m", "max_ttl": "30m", "allowed_extensions": "permit-pty", "default_extensions": {"permit-pty": ""}, "allow_user_key_ids": true}
JSON
policy factory-gateway-ssh 'path "ssh-client-signer/sign/factory-agent" {
  capabilities = ["update"]
}'
if ! bao secrets list -format=json | grep -q '"factory/"'; then
  bao secrets enable -path=factory -version=2 kv >/dev/null
  changed="$changed sys/mounts/factory"
fi
policy factoryd-forgejo-admin 'path "factory/data/forgejo-admin" {
  capabilities = ["read"]
}'
# The key that signs the images of main's CI. OpenBao makes it, signs with it
# and gives out only its public half: a transit key is not exportable unless
# it is made so. A write over an existing key changes nothing. The CronJob's
# policy only reads both paths; the bootstrap makes the engine and the key.
if ! bao secrets list -format=json | grep -q '"transit/"'; then
  bao secrets enable transit >/dev/null
  changed="$changed sys/mounts/transit"
fi
if ! bao read transit/keys/factory-images >/dev/null 2>&1; then
  bao write transit/keys/factory-images type=ecdsa-p256 >/dev/null
  changed="$changed transit/keys/factory-images"
fi
# what the pod of main's job images holds: signatures with that key, its
# public half, and the end of its own token
policy main-images-sign 'path "transit/sign/factory-images/sha2-256" {
  capabilities = ["update"]
}
path "transit/keys/factory-images" {
  capabilities = ["read"]
}
path "auth/token/revoke-self" {
  capabilities = ["update"]
}'
# The one kind of token that factoryd makes. It has 13 uses: cosign reads the
# key and signs once for each of the six images, and factoryd ends the token.
# It outlives no run: 75 minutes are the job's deadline and the pod's start.
put auth/token/roles/main-images allowed_policies=main-images-sign orphan=true renewable=false \
  token_type=service token_no_default_policy=true token_num_uses=13 token_explicit_max_ttl=75m
# factoryd makes such a token, and its roller verifies by the public half
policy factoryd-images 'path "auth/token/create/main-images" {
  capabilities = ["update"]
}
path "transit/keys/factory-images" {
  capabilities = ["read"]
}'
if ! bao auth list -format=json | grep -q '"kubernetes/"'; then
  bao auth enable kubernetes >/dev/null
  changed="$changed sys/auth/kubernetes"
fi
put auth/kubernetes/config kubernetes_host="https://$KUBERNETES_SERVICE_HOST:$KUBERNETES_SERVICE_PORT"
put auth/kubernetes/role/factory-gateway bound_service_account_names=factory-gateway \
  bound_service_account_namespaces=factory audience=openbao token_policies=factory-gateway-ssh token_ttl=1h token_max_ttl=1h
# factoryd-remove: the code repository's k8s/remove-project.yaml Job,
# which deletes a removed project's Forgejo objects as the site admin
put auth/kubernetes/role/factoryd bound_service_account_names=factoryd,factoryd-remove \
  bound_service_account_namespaces=factory audience=openbao token_policies=factoryd-forgejo-admin token_ttl=1h token_max_ttl=1h
# a role beside factoryd's, since factoryd-remove may sign nothing
put auth/kubernetes/role/factoryd-images bound_service_account_names=factoryd \
  bound_service_account_namespaces=factory audience=openbao token_policies=factoryd-images token_ttl=1h token_max_ttl=1h
if [ -n "$changed" ]; then echo "openbao-config: wrote$changed"; else echo "openbao-config: no change"; fi
