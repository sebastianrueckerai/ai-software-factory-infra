#!/bin/sh
# Patches every node with patches.yaml's registry mirrors, which pull an
# outside image from the factory's store first, and with the store's read
# login: RegistryAuthConfig git.aisoftwarefactory.world, factory-registry-
# read's token from secret factory/forgejo-registry-read, which
# scripts/seed-secrets.sh mints. No reboot. Run from the repository root
# after the seed's Forgejo pass and again whenever the seed mints the
# token anew. Talos adds the endpoints of a patch to those a mirror has, and
# with one endpoint twice containerd drops the mirror without a word to the pod.
# So the first patch takes the mirrors away and the second one brings them:
#   sh talos/registry-mirrors.sh <node address>...
set -eu
[ $# -gt 0 ] || {
  echo "usage: sh talos/registry-mirrors.sh <node address>..."; exit 2
}
tok=$(kubectl -n factory get secret forgejo-registry-read -o 'jsonpath={.data.token}' | base64 -d)
[ -n "$tok" ] || {
  echo "factory/forgejo-registry-read holds no token: run scripts/seed-secrets.sh first"; exit 1
}
mirrors=$(awk 'BEGIN { RS = "\n---\n" } /kind: RegistryMirrorConfig/ { printf "%s\n---\n", $0 }' talos/patches.yaml)
gone=$(printf '%s\n' "$mirrors" | awk '/^name: / { printf "apiVersion: v1alpha1\nkind: RegistryMirrorConfig\n%s\n$patch: delete\n---\n", $0 }')
# the patch travels by pipe, so the token is in no file and no argument
for n in "$@"; do
  printf '%s\napiVersion: v1alpha1\nkind: RegistryAuthConfig\nname: git.aisoftwarefactory.world\nusername: factory-registry-read\npassword: %s\n' "$mirrors" "$tok" |
    talosctl --talosconfig talos/talosconfig -e "$n" -n "$n" patch mc --mode=no-reboot --patch "$gone" --patch @/dev/stdin
done
