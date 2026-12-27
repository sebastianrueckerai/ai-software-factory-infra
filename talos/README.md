# Talos configs

secrets.yaml is generated per cluster and lives in the seed bundle,
never here. The generated controlplane-<N>.yaml files, worker.yaml and
talosconfig embed the cluster secrets too, so they are gitignored and
regenerated on demand from secrets.yaml, patches.yaml, node-<N>.yaml and
the home_cidr of terraform.tfvars, which the API firewall rule allowlists:

    sed "s|HOME_CIDR|$(sed -n 's/^home_cidr *= *"\(.*\)"/\1/p' ../terraform.tfvars)|" \
      patches.yaml > patches.local.yaml
    talosctl gen config sf https://$(cd .. && tofu output -raw api_endpoint_ip):6443 \
      --with-secrets secrets.yaml --with-docs=false --with-examples=false --talos-version v1.14 \
      --config-patch-control-plane @patches.local.yaml --output-dir . --force
    for i in 0 1 2; do
      talosctl machineconfig patch controlplane.yaml \
        --patch @node-$i.yaml -o controlplane-$i.yaml
      talosctl validate --config controlplane-$i.yaml --mode cloud
    done

`--talos-version v1.14` is the contract that the running nodes' configs
carry. The contract of 1.15 writes etcd's part as a document of its own, and
`talosctl validate` then refuses the `cluster.etcd` of `patches.yaml`.

The generator always emits a KubeFlannelCNIConfig document; Talos then
runs flannel. The cluster uses Cilium, so strip that document from every
generated controlplane file after generation (the cluster has no CNI
until Task 9 installs Cilium). The generator also registers the
control-plane NoSchedule taint; Stage 1 runs control-plane nodes only,
so strip the taints block from the KubeNodeConfig document too. Config
patches cannot delete these fields: the typed patcher ignores null keys.

    python3 - << 'PY'
    for n in range(3):
        f = f'controlplane-{n}.yaml'
        docs = open(f).read().split('\n---\n')
        kept = []
        for d in docs:
            if 'kind: KubeFlannelCNIConfig' in d:
                continue
            if 'kind: KubeNodeConfig' in d:
                lines, out, skip = d.splitlines(), [], False
                for line in lines:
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

The taint is only read at kubelet registration. A node that already
registered keeps it, so remove it by hand on live nodes:

    kubectl taint node sf-0 sf-2 node-role.kubernetes.io/control-plane:NoSchedule-

Kube-proxy is disabled at generation time (KubeProxyConfig document) so
Cilium runs kube-proxy-free and its Gateway API controller works. Each
node caps EPHEMERAL at 200 GB (VolumeConfig document; uncapped it fills
the whole disk and volumes never shrink) and carves a 100 GB user volume
at install time (UserVolumeConfig document, auto-mounted at
/var/mnt/local-path-provisioner, noexec); the local-path provisioner serves
PersistentVolumeClaims of class `local-path` from it. Class `factory-cache`
lives under /var/lib/factory-cache on EPHEMERAL, which is not noexec, since
its caches hold executables. The RegistryMirrorConfig documents pull
outside images from the factory's store first; the store's login is no
part of these files, `registry-mirrors.sh` patches it into the running
nodes (the root README, "The store of outside images"). The KmsgLogConfig
document sends each node's kernel log, the memory guard's kills included, to
the otel-agent on the same node. A running node takes a document without a
reboot: put only that document in a file and run `talosctl patch mc
--mode=no-reboot --patch @file` per node, first with `--dry-run` and its
output filtered to the new document (an unfiltered diff prints the registry
token).

Run from this directory, with tofu initialised in the repo root.

A field added to the KubeletConfig document reaches the running nodes the
same way, as a document that holds that field alone: the whole document
would also set the 40Gi storage reserve that a node still on the 100 GB
EPHEMERAL must not take. The kubelet restarts; the pods keep running. For
the limits of the image garbage collection, from the repo root:

    cat > /tmp/kubelet-gc.yaml <<'EOF'
    apiVersion: v1alpha1
    kind: KubeletConfig
    config:
      imageGCHighThresholdPercent: 60
      imageGCLowThresholdPercent: 50
    EOF
    for n in $(tofu output -json node_public_ips | jq -r '.[]'); do
      talosctl --talosconfig talos/talosconfig -e "$n" -n "$n" patch mc \
        --mode=no-reboot --patch @/tmp/kubelet-gc.yaml --dry-run 2>&1 |
        grep -E '^[-+] ' | grep -v -i -E 'password|token'
    done

The dry run must show the two changed limits and nothing else, per node. Then patch one node at a time, without `--dry-run`, each after
every node is `Ready` again:

    for n in $(tofu output -json node_public_ips | jq -r '.[]'); do
      talosctl --talosconfig talos/talosconfig -e "$n" -n "$n" patch mc \
        --mode=no-reboot --patch @/tmp/kubelet-gc.yaml
      sleep 30; kubectl wait --for=condition=Ready node --all --timeout=5m
    done

Each node's kubelet then reports it:
`kubectl get --raw /api/v1/nodes/sf-0/proxy/configz | jq '.kubeletconfig | .imageGCHighThresholdPercent, .imageGCLowThresholdPercent'`
prints 60 and 50. Read it before the change too: it says what runs. On the
local base the node addresses are 10.0.1.10 to 10.0.1.12 and each Talos API is
a port of this machine: `-e 127.0.0.1:50000 -n 10.0.1.10` for sf-0, 50001 and
50002 for the others, with `~/factory-local/talos/talosconfig`.

## The job that updates the nodes

`k8s/platform/node-update` moves the nodes to the Talos of its
`versions.env`, one after the other, and then the cluster to its Kubernetes.
No model takes part. It is two CronJobs with one script, `update.sh`: every
run does one step, writes one line that says what happened and what comes
next, and ends. A run that dies is taken up by the next one. Both are
suspended until the proofs on the trials have passed
(`bases/local/README.md`, "The job on a trial").

For each node, first the one with the fewest volumes that have one copy, last
the one with the database's primary:

1. It refuses a version older than the running one, more than one minor ahead
   or marked as failed, and starts nothing between 01:30 and 03:30 UTC. Every
   node must be Ready, `talosctl health` right and every workload of the
   platform ready.
2. It cordons the node and waits until its agent pods (`factory-agents-*`
   without `factory-agents-gate-*`) have ended, 24 hours at most. Then it
   uncordons the node, reports, and tries again a day later.
3. It drains the node without OpenBao, and runs `talosctl upgrade` with the
   installer of the schematic the node runs.
4. It checks the version, the extensions, Ready and etcd, uncordons the node,
   and waits until the workloads are ready.
5. After the first node it asks for the canary: factoryd runs one card on that
   node and answers.

The way back: a node whose new Talos does not boot returns to the old one by
itself, and the job sees it by the version after the restart. A node that is
not healthy after 15 minutes, or whose canary failed, gets `talosctl
rollback`. Either way the version is marked as failed and no other node gets
it. The nodes done before stay on the new version.

Kubernetes moves one minor at a time, once every node runs the wanted Talos:
an etcd snapshot into the claim `etcd-snapshots` (the newest three stay),
`talosctl upgrade-k8s`, a check that Flux's CoreDNS file is back, a canary.
There is no automatic way back: a failure stops the job and it reports.

A run that stops for a human fails once, and the alert "Job failed" files its
card. The same stop does not fail the next runs. On a lone node the run that
restarts the node dies with it and counts as failed too.

    kubectl -n node-update logs -l app.kubernetes.io/name=node-update --prefix --tail=5
    kubectl -n node-update get configmap state -o json | jq .data

After the cause of a failed version is gone, clear its mark and the job tries
it again (`failed_kubernetes` for Kubernetes):

    kubectl -n node-update patch configmap state --type merge -p '{"data":{"failed_talos":null,"stopped":null}}'

The access: the document KubeTalosAPIAccessConfig in `patches.yaml` lets pods
of the namespace `node-update`, and no other, get the Talos role `os:admin`.
Whoever holds it holds every node, so the namespace admits workloads from Flux
alone (`admission.yaml`), every other pod is cut off from port 50000
(`policy.yaml`), and a human approves every change of the job, of this
directory and of the job's rights (`factory/policy.yaml`, class `policy`).
`versions.env` is the exception.

**The nodes get the document before the manifests reach `main`.** Talos
creates the kind `talos.dev/v1alpha1 ServiceAccount` only with it, and Flux
cannot apply any of the platform while a kind is missing. Put the document
alone in a file and patch each node as above, then
`kubectl get crd serviceaccounts.talos.dev` must answer.

Switching the job on, after the proofs: take the digest of the line
`ghcr.io/siderolabs/talosctl` of `upstream-images.txt` into `versions.env` in
place of the zeros, with its marker `# pin ghcr.io/siderolabs/talosctl`, and
set `suspend: false` in `cronjob.yaml`, both CronJobs. The next runs must say
"nothing to do". Switching it off is `suspend: true`; a node that is cordoned
at that moment stays so, `kubectl uncordon` frees it.

## Node image

The servers boot a Hetzner snapshot of the Talos Image Factory image for
`schematic.yaml` (stock Talos plus the gVisor extension; schematic ID
d9ff89777e246792e7642abd3220a616afb4e49822382e4213a2e528ab826fe5). An
in-place `talosctl upgrade` cannot add extensions, so a new extension set
means a new snapshot and a server re-lay. A new Talos version of the same
schematic upgrades in place and keeps gVisor, with the schematic's
installer, never the default one (rehearsed on the local trial,
`bases/local/README.md`). `main.tf` selects the snapshot
by labels, including `schematic=<first 16 chars of the ID>` (Hetzner label
values stop at 63 characters), so an older gVisor-less snapshot is never
picked. A rebuild boots the snapshot's version, so build a new snapshot for
each new minor: the job moves the nodes by one minor at a time only.

Build it with:

    set -a; source ../../ai-software-factory/.env.tools; set +a
    HCLOUD_TOKEN=$HETZNER_KEY ./build-snapshot.sh

The script downloads the image locally and verifies it with `xz -t`,
creates a throwaway key, SSH-only firewall and cx23 server, boots a fresh
rescue system, streams the image over ssh onto /dev/sda, powers off via
sysrq, snapshots with the labels `os`, `version`, `arch` and `schematic`,
and tears everything down on exit. Two rules come from failed builds:
never download the image inside the rescue system, and never reuse a
rescue that has already streamed an image (it wedges).
