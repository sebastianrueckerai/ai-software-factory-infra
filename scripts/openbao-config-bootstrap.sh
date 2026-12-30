#!/usr/bin/env bash
# Runs k8s/platform/openbao/config.sh in openbao-0 with the root token, then
# writes role and policy openbao-config, with which CronJob openbao-config
# logs in from then on, and role and policy part-guard. Once per OpenBao, and again after a restore whose
# Kubernetes auth refuses the new cluster (README "OpenBao SSH CA"). Reads
# BAO_TOKEN from the environment; the token goes over stdin, never into an
# argument, and nothing prints it.
set -euo pipefail
: "${BAO_TOKEN:?set BAO_TOKEN to the OpenBao root token}"
script=$(cat "$(dirname "$0")/../k8s/platform/openbao/config.sh")
script+=$(cat <<'SH'

# Pinned to config.sh's exact values: with free parameters this identity
# could rewrite one of the policies to "path *" and bind a role that carries
# it to itself. A change to those
# values (a new audience, say) changes both files. OpenBao compares each value
# in its canonical form: a list, sorted, for a list field, and seconds for a
# duration. A string for either one matches nothing.
bao policy write openbao-config - >/dev/null <<HCL
path "sys/auth" { capabilities = ["read"] }
path "sys/mounts" { capabilities = ["read"] }
path "ssh-client-signer/config/ca" { capabilities = ["read"] }
path "transit/keys/factory-images" { capabilities = ["read"] }
path "transit/keys/project-images" { capabilities = ["read"] }
path "sys/policies/acl/factoryd-forgejo-admin" {
  capabilities = ["read", "create", "update"]
  allowed_parameters = { "policy" = ["path \"factory/data/forgejo-admin\" {\n  capabilities = [\"read\"]\n}\n"] }
}
path "ssh-client-signer/roles/factory-agent" { capabilities = ["read", "create", "update"] }
path "sys/policies/acl/factory-gateway-ssh" {
  capabilities = ["read", "create", "update"]
  allowed_parameters = { "policy" = ["path \"ssh-client-signer/sign/factory-agent\" {\n  capabilities = [\"update\"]\n}\n"] }
}
path "sys/policies/acl/main-images-sign" {
  capabilities = ["read", "create", "update"]
  allowed_parameters = { "policy" = ["path \"transit/sign/factory-images/sha2-256\" {\n  capabilities = [\"update\"]\n}\npath \"transit/keys/factory-images\" {\n  capabilities = [\"read\"]\n}\npath \"auth/token/revoke-self\" {\n  capabilities = [\"update\"]\n}\n"] }
}
path "sys/policies/acl/project-images-sign" {
  capabilities = ["read", "create", "update"]
  allowed_parameters = { "policy" = ["path \"transit/sign/project-images/sha2-256\" {\n  capabilities = [\"update\"]\n}\npath \"transit/keys/project-images\" {\n  capabilities = [\"read\"]\n}\npath \"auth/token/revoke-self\" {\n  capabilities = [\"update\"]\n}\n"] }
}
path "sys/policies/acl/factoryd-images" {
  capabilities = ["read", "create", "update"]
  allowed_parameters = { "policy" = ["path \"auth/token/create/main-images\" {\n  capabilities = [\"update\"]\n}\npath \"auth/token/create/project-images\" {\n  capabilities = [\"update\"]\n}\npath \"transit/keys/factory-images\" {\n  capabilities = [\"read\"]\n}\npath \"transit/keys/project-images\" {\n  capabilities = [\"read\"]\n}\n"] }
}
path "auth/token/roles/main-images" {
  capabilities = ["read", "create", "update"]
  allowed_parameters = {
    "allowed_policies" = [["main-images-sign"]]
    "orphan" = [true]
    "renewable" = [false]
    "token_type" = ["service"]
    "token_no_default_policy" = [true]
    "token_num_uses" = [13]
    "token_explicit_max_ttl" = [4500]
  }
}
path "auth/token/roles/project-images" {
  capabilities = ["read", "create", "update"]
  allowed_parameters = {
    "allowed_policies" = [["project-images-sign"]]
    "orphan" = [true]
    "renewable" = [false]
    "token_type" = ["service"]
    "token_no_default_policy" = [true]
    "token_num_uses" = [3]
    "token_explicit_max_ttl" = [4500]
  }
}
path "auth/kubernetes/config" {
  capabilities = ["read", "create", "update"]
  allowed_parameters = { "kubernetes_host" = ["https://$KUBERNETES_SERVICE_HOST:$KUBERNETES_SERVICE_PORT"] }
}
path "auth/kubernetes/role/factory-gateway" {
  capabilities = ["read", "create", "update"]
  allowed_parameters = {
    "bound_service_account_names" = [["factory-gateway"]]
    "bound_service_account_namespaces" = [["factory"]]
    "audience" = ["openbao"]
    "token_policies" = [["factory-gateway-ssh"]]
    "token_ttl" = [3600]
    "token_max_ttl" = [3600]
  }
}
path "auth/kubernetes/role/factoryd" {
  capabilities = ["read", "create", "update"]
  allowed_parameters = {
    "bound_service_account_names" = [["factoryd", "factoryd-remove"]]
    "bound_service_account_namespaces" = [["factory"]]
    "audience" = ["openbao"]
    "token_policies" = [["factoryd-forgejo-admin"]]
    "token_ttl" = [3600]
    "token_max_ttl" = [3600]
  }
}
path "auth/kubernetes/role/factoryd-images" {
  capabilities = ["read", "create", "update"]
  allowed_parameters = {
    "bound_service_account_names" = [["factoryd"]]
    "bound_service_account_namespaces" = [["factory"]]
    "audience" = ["openbao"]
    "token_policies" = [["factoryd-images"]]
    "token_ttl" = [3600]
    "token_max_ttl" = [3600]
  }
}
HCL
bao write auth/kubernetes/role/openbao-config bound_service_account_names=openbao-config \
  bound_service_account_namespaces=platform audience=openbao token_policies=openbao-config \
  token_ttl=5m token_max_ttl=5m >/dev/null
# The guard of the parts (k8s/platform/part-guard) reads a raft snapshot, which
# the barrier key encrypts, and nothing else. A restore checks by this login
# that the snapshot is in.
bao policy write part-guard - >/dev/null <<'HCL'
path "sys/storage/raft/snapshot" { capabilities = ["read"] }
HCL
bao write auth/kubernetes/role/part-guard bound_service_account_names=part-guard \
  bound_service_account_namespaces=part-guard audience=openbao token_policies=part-guard \
  token_ttl=5m token_max_ttl=5m >/dev/null
echo "openbao-config-bootstrap: roles and policies openbao-config and part-guard written"
SH
)
printf '%s\n' "$BAO_TOKEN" | kubectl -n platform exec -i openbao-0 -- sh -c "read -r BAO_TOKEN; export BAO_TOKEN; $script"
