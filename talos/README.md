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

**Read each node's disk before the patch.** The limits count everything on
EPHEMERAL, so on a node whose images in use, volumes and caches alone pass
50 %, the kubelet would delete images and pull them again without end:

    for n in sf-0 sf-1 sf-2; do
      kubectl get --raw /api/v1/nodes/$n/proxy/stats/summary | jq -r --arg n $n '.node | (.fs.capacityBytes / 1e9) as $c
        | (.fs.usedBytes / 1e9) as $u | (.runtime.imageFs.usedBytes / 1e9) as $i
        | "\($n): \($u | floor) of \($c | floor) GB used, images \($i | floor), the rest \($u - $i | floor); room for images in use below 50 %: \($c / 2 - ($u - $i) | floor)"'
    done

The images in use, per node: the sizes that the node reports for the images
its pods run. They are packed sizes, so count three times the sum:

    for n in sf-0 sf-1 sf-2; do
      kubectl get pods -A --field-selector spec.nodeName=$n -o json | jq '[.items[].status | (.containerStatuses // [])[], (.initContainerStatuses // [])[] | .imageID]' > /tmp/used.json
      kubectl get node $n -o json | jq -r --slurpfile u /tmp/used.json --arg n $n '[.status.images[] | select(any(.names[]; IN($u[0][]))) | .sizeBytes] | "\($n): \(add * 3 / 1e9 | floor) GB of images in use"'
    done

A node lists its 50 largest images only, which is enough for this sum. If the
images in use do not fit into the room, **that node keeps 75 and 65**: leave
it out of the loop below, and write down here which one it is. On 27 December
2026 the nodes used 46, 135 and 122 of 200 GB, of which images 38, 107 and 84.
So sf-1 and sf-2 stand above 60 % and collect as soon as they have the limits:
patch one node, at a quiet hour with no card running and outside 01:30 to
03:30 UTC, and take the next one only when the first loop shows the node at or
below 60 %, its images no longer shrink, and every pod runs.

The dry run must show the two changed limits and nothing else, per node. Then patch one node, without `--dry-run`, and read its disk again before
the next one:

    talosctl --talosconfig talos/talosconfig -e "$n" -n "$n" patch mc \
      --mode=no-reboot --patch @/tmp/kubelet-gc.yaml
    sleep 30; kubectl wait --for=condition=Ready node --all --timeout=5m

Each node's kubelet then reports it:
`kubectl get --raw /api/v1/nodes/sf-0/proxy/configz | jq '.kubeletconfig | .imageGCHighThresholdPercent, .imageGCLowThresholdPercent'`
prints 60 and 50. Read it before the change too: it says what runs. On the
local base the node addresses are 10.0.1.10 to 10.0.1.12 and each Talos API is
a port of this machine: `-e 127.0.0.1:50000 -n 10.0.1.10` for sf-0, 50001 and
50002 for the others, with `~/factory-local/talos/talosconfig`.

## What a node pulls, and from where

Talos pulls etcd, the kubelet and the installer by the same mirrors as the
pods' images: the store first, the maker where the store does not answer. It asks
nobody for a tag that is on the node already. `talosctl image pull` does the same
and then prints the digest that the node has, so its answer proves nothing about
the mirrors. Neither does a tag that came from the maker once: it stays.

    talosctl -n NODE image list --namespace system | grep -E 'etcd|kubelet'
    talosctl -n NODE image list --namespace cri | grep pause

The digests must be those of `upstream-images.txt`. Where one is not, remove the
tag and pull it again, `system` for etcd and the kubelet, `cri` for pause. What
runs goes on running. The pull must show in Forgejo's log with
`ns=registry.k8s.io`:

    talosctl -n NODE image remove --namespace cri registry.k8s.io/pause:3.10.2
    talosctl -n NODE image pull --namespace cri registry.k8s.io/pause:3.10.2

## The job that updates the nodes

`k8s/platform/node-update` moves the nodes to the Talos of its
`versions-talos.env`, one after the other, and then the cluster to the
Kubernetes of `versions-kubernetes.env`.
No model takes part. It is two CronJobs with one script, `update.sh`: every
run does one step, writes one line that says what happened and what comes
next, and ends. A run that dies is taken up by the next one. The factory changes
both files by a card, one for the part `talos` and one for `kubernetes`
(`factory/projects/ai-software-factory-infra.yaml`): the card pauses every
session and check, waits for the job, and puts the old version back into the
file when the move fails. The proofs on the trials are in
`bases/local/README.md`, "The job on a trial".

For each node, first the one with the fewest volumes that have one copy, last
the one with the database's primary:

1. It refuses a version older than the running one, more than one minor ahead
   or marked as failed, and starts nothing between 01:30 and 03:30 UTC. Every
   node must be Ready, `talosctl health` right and every workload of the
   platform ready.
2. It cordons the node and waits until its agent pods (`factory-agents-*`
   without `factory-agents-gate-*`) have ended, 24 hours at most. Then it
   uncordons the node, reports, and tries again a day later.
3. It brings the images that the new Talos starts with onto the node: the
   installer by its digest, and etcd and pause by their tags, since a node looks
   for them by tag after the restart and pulls what it does not find. Their
   digests must be those of `versions-job.env`, or nothing is drained.
4. It drains the node without OpenBao. The pods of the store (`STORE` in
   `cronjob.yaml`) stay until every other pod that has a place elsewhere is
   ready there, 10 minutes at most, since those pods pull from the store. Then
   the store's pods go, and `talosctl upgrade` runs. Where no pod of the cluster
   has that label, the job stops before it cordons a node. A pod that is tied to the
   node by its volume or finds no room elsewhere is down until the node is back
   (Forgejo is), so a drain that does not end is tried for one hour at most.
5. It checks the version, the extensions, Ready, the pods of kube-system on
   the node and etcd. Only then it uncordons the node, and waits until
   `talosctl health` is right and the workloads are ready.
6. After the first node it asks for the canary: factoryd runs one card on that
   node and answers.

The way back: a node whose new Talos does not boot returns to the old one by
itself, and the job sees it by the version after the restart. A node that is
not healthy after 15 minutes, or whose canary failed, gets `talosctl
rollback`, once its agent pods have ended. The etcd of the old Talos comes onto
the node first, since Talos deletes an image that it did not use for an hour.
Either way the version is marked as failed and no other node gets it. The nodes done before stay on the new version.

Kubernetes moves one minor at a time, once every node runs the wanted Talos and
that version is not marked as failed:
an etcd snapshot into the claim `etcd-snapshots` (the newest ten stay),
`talosctl upgrade-k8s`, Flux's CoreDNS file put back, since `upgrade-k8s` writes
Talos's own over it, a canary on the node with the most free memory.
There is no automatic way back: a failure stops the job and it reports.
From then on no node may go back to the old Talos minor either: on the trial of
27 December 2026 a node with Kubernetes v1.38.0 in its configuration that was
rolled back by hand to Talos v1.14.8 answered a ping and nothing else, after a
power cycle too. The job rolls a node back only before Kubernetes moves.

The same claim takes the etcd snapshot of every backup that `part-guard` makes before a
change of the base layer. The CronJob `kubernetes-update`, which mounts the claim,
reads `part-guard/state`, makes one snapshot for each backup, also while a node
moves, and writes the backup's key into `snapshot_for` and the file's name into
`snapshot` of its own state. `part-guard` waits for that. A snapshot that fails is
tried again by the next run and stops nothing. The job has no key for the backup
bucket and no way to it: the file stays on the node that holds the claim, and
`talosctl` copies it from there.

A new cluster needs no snapshot. It repairs a broken etcd while the nodes run, by
`talosctl bootstrap --recover-from`. The skill `cluster-rollback` of the design
repository does that.

A run that stops for a human writes the reason into `stopped` in its state and
fails once. The same stop does not fail the next runs. `stopped` is empty again
from the first run that finds the reason gone.

- Inside a move, the move's card ends with the job's reason from `stopped`, and
  no second card is filed.
- Outside a move, the alert "Job failed" files its card. The card stands as long
  as `stopped` is not empty: factoryd reads the state, not the later run that
  ends well.

On a lone node the run that restarts the node dies with it and counts as failed
too.

    kubectl -n node-update logs -l app.kubernetes.io/name=node-update --prefix --tail=5
    kubectl -n node-update get configmap state -o json | jq .data

Beside `stopped` and `phase`, factoryd reads six keys of that state.
`seen_talos` and `seen_kubernetes` hold the version that the part's job read
last from its versions file. Each run writes it before all else, also when it
then does nothing, refuses the version or stops. Until it is the version of a
move, `stopped` can be the stop of the version before. A file that names no
proper release shows here as it is: for Talos what stands behind the last `:`
once the digest is cut off, for Kubernetes the whole value. `done_talos` and
`done_kubernetes` hold the version that everything runs with its canary passed,
`failed_talos` and `failed_kubernetes` the one that failed or that the job
refused. A failed mark stays until the next target starts. When the pin goes
back to the version that runs, there is nothing to do, and a node that already
runs the failed newer version stays on it.

After the cause of a failed version is gone, clear its mark and the job tries
it again (`failed_kubernetes` for Kubernetes):

    kubectl --as system:serviceaccount:flux-system:kustomize-controller \
      -n node-update patch configmap state --type merge -p '{"data":{"failed_talos":null,"stopped":null}}'

The access: the document KubeTalosAPIAccessConfig in `patches.yaml` lets pods
of the namespace `node-update`, and no other, get the Talos role `os:admin`.
Whoever holds it holds every node, so:

- The directory is a Flux part of its own (`clusters/sf/node-update.yaml`),
  and the namespace admits workloads, the script and Flux's writes of the
  state from that part alone, by the mark that Flux puts on every object
  (`admission.yaml`). A manifest or a patch from anywhere else, the code
  repository included, is refused.
- The factory builds the cluster's objects from each pull request. A human
  approves every change of an object in the namespace, and of the objects
  outside it that guard it, such as the admission policy itself, whichever
  file makes the change (`risk.objects.base` in `factory/policy.yaml`, class
  `cluster`). The versions files are the
  exception: the script and the admission policy refuse every value in them
  that is not a release under the maker's name, an image also with its digest.
  `versions-job.env` holds the image that the job itself runs in, and the etcd
  and the pause that the wanted Talos starts with.
- Every pod outside the namespace is cut off from port 50000 (`policy.yaml`).

What stays open: the credential is a Secret, and CNPG's operator, its barman
plugin, cert-manager and Flux may read the Secrets of every namespace.
Admission cannot stop a read. For their pods the wall is the closed port: the
clusterwide deny covers them, since none of them is on the host's network. It is
a wall with a door. CNPG's operator may also create pods in every namespace,
and in one that admits the host's network (`forgejo`, `k8s-infra`,
`local-path-storage`) such a pod reaches the port. Flux's controllers are
cluster admins. Whoever takes over one of these holds the nodes.

**The nodes get the document before the manifests reach `main`.** Talos
creates the kind `talos.dev/v1alpha1 ServiceAccount` only with it, and Flux's
part `node-update` fails while the kind is missing. Put the document alone in a
file and patch each node as above, first with `--dry-run`, then
`kubectl get crd serviceaccounts.talos.dev` must answer.

Switching the job off is `suspend: true` in `cronjob.yaml`, both CronJobs. A node
that is cordoned at that moment stays so, `kubectl uncordon` frees it.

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
