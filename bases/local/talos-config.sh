#!/bin/sh
# Generates the local base's Talos configs into $STATE/talos from the
# shared talos/patches.yaml and talos/node-<N>.yaml, as talos/README.md
# does for the Hetzner base. HOME_CIDR is the bridge address that every
# published port's traffic comes from.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
talos=$here/../../talos
out=${STATE:-$HOME/factory-local}/talos
sed "s|HOME_CIDR|10.0.1.1/32|" "$talos/patches.yaml" > "$out/patches.local.yaml"
talosctl gen config sf https://10.0.1.10:6443 \
  --with-secrets "$out/secrets.yaml" --with-docs=false --with-examples=false --additional-sans 127.0.0.1 \
  --config-patch-control-plane @"$out/patches.local.yaml" \
  --config-patch-control-plane @"$here/local.patch.yaml" \
  --output-dir "$out" --force
for i in 0 1 2; do
  talosctl machineconfig patch "$out/controlplane.yaml" --patch @"$talos/node-$i.yaml" -o "$out/controlplane-$i.yaml"
done
python3 - "$out" << 'PY'
import sys
for n in range(3):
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
for i in 0 1 2; do talosctl validate --config "$out/controlplane-$i.yaml" --mode metal; done
talosctl --talosconfig "$out/talosconfig" config endpoint 127.0.0.1
