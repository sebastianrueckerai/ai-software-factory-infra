#!/bin/sh
# Generates the Talos configs of a local base instance's $COUNT nodes into
# $STATE/talos from the shared talos/patches.yaml and talos/node-<N>.yaml, as
# talos/README.md does for the Hetzner base, at upstream-images.txt's
# Kubernetes. The config keeps Talos 1.14's contract, which the running nodes
# carry: from 1.15 on the generator writes etcd's part as a document of its
# own, which excludes cluster.etcd of patches.yaml. HOME_CIDR is the bridge address that every published port's
# traffic comes from; $ENDPOINT is the first node's published Talos API.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
talos=$here/../../talos
out=${STATE:?}/talos
k8s=$(sed -n 's|^registry.k8s.io/kube-apiserver:\(v[^@]*\)@.*|\1|p' "${UPSTREAM_IMAGES:-$here/../../upstream-images.txt}")
sed "s|HOME_CIDR|10.0.1.1/32|" "$talos/patches.yaml" >"$out/patches.local.yaml"
# the trial's own sizes, and its CA
case ${NAME:?} in trial*) set -- --config-patch-control-plane "@$here/trial.patch.yaml" ;; esac
[ ! -f "$out/ca.patch.yaml" ] || set -- "$@" --config-patch-control-plane "@$out/ca.patch.yaml"
talosctl gen config sf https://10.0.1.10:6443 --kubernetes-version "$k8s" --talos-version v1.14 \
  --with-secrets "$out/secrets.yaml" --with-docs=false --with-examples=false --additional-sans 127.0.0.1 \
  --config-patch-control-plane @"$out/patches.local.yaml" \
  --config-patch-control-plane @"$here/local.patch.yaml" "$@" \
  --output-dir "$out" --force
for i in $(seq 0 $((${COUNT:?} - 1))); do
  talosctl machineconfig patch "$out/controlplane.yaml" --patch @"$talos/node-$i.yaml" -o "$out/controlplane-$i.yaml"
done
python3 - "$out" "$COUNT" <<'PY'
import sys
for n in range(int(sys.argv[2])):
    f = f'{sys.argv[1]}/controlplane-{n}.yaml'
    kept = []
    for d in open(f).read().split('\n---\n'):
        if 'kind: KubeFlannelCNIConfig' in d:
            continue
        if 'kind: KubeNodeConfig' in d:
            out, skip = [], False
            for line in d.splitlines():
                if line.startswith('taints:'):
                    skip = True
                    continue
                if skip and (line.startswith(' ') or not line.strip()):
                    continue
                skip = False
                out.append(line)
            d = '\n'.join(out)
        kept.append(d)
    open(f, 'w').write('\n---\n'.join(kept))
PY
for i in $(seq 0 $((${COUNT:?} - 1))); do talosctl validate --config "$out/controlplane-$i.yaml" --mode metal; done
talosctl --talosconfig "$out/talosconfig" config endpoint "${ENDPOINT:?}"
