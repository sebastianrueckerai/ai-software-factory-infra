# Re-seed runbook

The executable companion to README's "Rebuild": the exact commands of one
re-seed, in order, each one as it was run. The README carries the reasoning
and the traps; this file carries the command lines, so the next restart does
not re-derive them from the ledger. Written during the 2026-10-13 re-seed,
every command verified by that run. Fill in `<new-ip>` values as you go.

Conventions: infra repo root is `~/repos/ai-software-factory-infra`, the
secrets env is `~/repos/ai-software-factory/.env.tools` and `.env.seed`
(sourced in the same command, never printed), and every talosctl call passes
`--talosconfig` explicitly (`~/.talos/config` can shadow the local one).

**After a change that broke the cluster**, start with the skill `cluster-rollback` of the
design repository: most faults need no new cluster. Its step `seed` comes here with the
commit to start from and a backup from before the change. Before each change of the base
layer `part-guard` puts a base backup of the database and Forgejo's repositories into the
bucket ([its README](../k8s/platform/part-guard/README.md), "The backup").

## 1. Substrate

On the local base, `bases/local/base local up` replaces the commands of
sections 1 and 2; the recovery-pair check below still applies.

```sh
tofu apply -target=hcloud_primary_ip.node -auto-approve   # reserves 3 IPs
tofu output api_endpoint_ip                               # new node-0 address
scripts/dns-address <new-ip>   # A records of git, console, signoz at Cloudflare
```

```sh
cd talos
talosctl gen config sf https://<new-ip>:6443 --with-secrets secrets.yaml \
  --with-docs=false --with-examples=false --config-patch-control-plane @patches.yaml \
  --output-dir . --force
for i in 0 1 2; do
  talosctl machineconfig patch controlplane.yaml --patch @node-$i.yaml -o controlplane-$i.yaml
  talosctl validate --config controlplane-$i.yaml --mode cloud
done
# strip the flannel document + control-plane taints (script in talos/README.md), revalidate
```

```sh
cd .. && tofu apply -auto-approve    # network, firewall, 3 servers (~4 min)
# cluster.yaml's recovery pair (origin = the newest server directory of the
# backup store with a completed base backup, archive = the number after the
# highest directory, also when that one holds no backup). A wrong pair is
# refused and the edit printed: make it, commit, run it again.
# Seed pass 1 runs the same check and makes no cnpg-s3-creds before it passes.
# Without ATHENS_S3_PROJECT_ID the seed skips the check and says so.
set -a; . ~/repos/ai-software-factory/.env.tools; set +a
scripts/recovery-pair
```

To go back to a moment, the recovery in `cluster.yaml` also gets a target. Take the time
at which Forgejo's dump reached the bucket, so that issues and repositories agree. The
newest base backup that ended before it is the start, and the operator finds it:

```yaml
  bootstrap:
    recovery:
      source: origin
      recoveryTarget: {targetTime: "2027-01-01T12:57:58Z"}
```

```sh
cd talos && export TALOSCONFIG=./talosconfig
talosctl -e <node0> -n <node0> bootstrap       # etcd forms; can take 10+ min
kubectl config delete-context admin@sf 2>/dev/null; kubectl config delete-cluster sf 2>/dev/null
talosctl -e <node0> -n <node0> kubeconfig .    # then kubectl apply the merged file
kubectl get nodes                              # three Ready (up to ~15 min)
```

## 2. CNI

Gateway API CRDs first, then Cilium with the full flag set
(the gatewayAPI and envoy flags are the ones the 2026-10-13
morning re-seed forgot and paid for twice):

```sh
kubectl apply --server-side -f k8s/platform/gateway-api/crds.yaml
scripts/cilium-install
```

The envoy resources put its pods in the Guaranteed QoS class, and the
operator's requests (twice its 160 MiB peak of 2026-11-12) move it out of
BestEffort. Without them both run BestEffort, the class Talos's OOM
controller kills first under node memory pressure, and while cilium-envoy
restarts, the edge's port 443 refuses connections
(git.aisoftwarefactory.world, 2026-11-10). The agent's memory limit (1Gi,
against a peak of 570 MiB on each node on 2026-12-10) ranks it 0 in the
OOM controller's ranking of talos/patches.yaml, which kills no pod with a
limit: without it the controller killed the agent of sf-0 and of sf-1 five
times on 2026-12-10, and each kill took the node's network and its API
server down for about two minutes. The init containers need a limit too:
Kubernetes sets the pod's memory.max only when every container has one,
and the controller reads the pod's cgroup (it killed the agent of sf-1 once
more at 20:58 with only the agent limited).
The operator needs a limit for the same ranking (1Gi against its 180 MiB
peak): without one it was the largest unlimited Burstable pod of sf-1, and
the controller killed it every 30 seconds for an hour on 2026-12-11 while a
CI job sat at its own pod's limit.

From its first round on, Flux holds the release (README.md, "Cilium"), and the
script does nothing any more. An upgrade restarts cilium-envoy, and each node's
port 443 refuses connections for those seconds.

Expected: cilium 3/3, cilium-envoy 3/3, operator 1/1, no kube-proxy
DaemonSet, GatewayClass `cilium` accepted. k8sServiceHost is the KubePrism
loopback, never a node address; kubeProxyReplacement must stay true. The
connectivity suite is optional (known failure: node-to-node DNS).

## 3. Storage, certs, Postgres

```sh
kubectl apply -f k8s/platform/namespaces.yaml
kubectl apply -k k8s/platform/local-path
kubectl -n local-path-storage wait --for=condition=Available deployment/local-path-provisioner --timeout=180s
# from its upstream by the digest the OCIRepository names: the store cannot
# serve before Forgejo runs
digest=$(sed -n 's/^  ref: {digest: "\(sha256:[0-9a-f]*\)"}.*/\1/p' k8s/platform/cert-manager/helmrelease.yaml)
helm install cert-manager oci://quay.io/jetstack/charts/cert-manager@$digest -n platform \
  --set crds.enabled=true
kubectl -n platform wait --for=condition=Available deployment/cert-manager --timeout=300s
kubectl -n platform wait --for=condition=Available deployment/cert-manager-webhook --timeout=300s
kubectl create -f /tmp/<restore-dir>/edge-tls-*.yaml   # create, never apply (README step 3)
set -a; . ~/repos/ai-software-factory/.env.tools; . ~/repos/ai-software-factory/.env.seed; set +a
bash scripts/seed-secrets.sh     # pass 1: cnpg-s3-creds must exist before cluster recovery
# ConfigMap factory/cluster-facts: the nodes' public addresses, the only
# sources the CI build servers' and agent servers' firewalls admit (stale:
# every PR image build times out), and build_machines, without which
# factoryd does not start. On the local base: scripts/cluster-facts local
scripts/cluster-facts hetzner
```

Seed pass 1 ends with `platform: 15 secrets / forgejo: 8 / factory: 12`; the
OpenBao and Forgejo passes skip (`run this script again after step 6/7`).

```sh
kubectl apply --server-side -k k8s/platform/cnpg/operator
# [trap, 2026-10-13: plain apply fails "metadata.annotations: Too long" on the
#  CRDs; if a plain apply already ran, re-apply server-side and ignore field
#  conflicts on the deployment/webhooks it had created]
kubectl -n cnpg-system wait --for=condition=Available deployment/cnpg-controller-manager --timeout=420s
kubectl apply --server-side -k k8s/platform/cnpg/barman   # after cert-manager (README)
kubectl apply -f k8s/platform/cnpg/objectstore.yaml
scripts/recovery-pair && kubectl apply -f k8s/platform/cnpg/cluster.yaml    # recovery; ~10 min to healthy
kubectl apply -f k8s/platform/cnpg/databases.yaml
```

Watch: `kubectl -n platform get cluster sf-cluster -o jsonpath='{.status.phase}'`
until `Cluster in healthy state`, then one primary + two replicas Running.

For a move of one part that failed, this section and the next are not the way:
the job `part-guard` restores Forgejo, Temporal, LiteLLM and OpenBao one by one
([its README](../k8s/platform/part-guard/README.md)). It never restores the
database cluster: after a failed move of Postgres, its operator or the Barman
plugin, a human runs the recovery above. The cluster `cluster.yaml` then names
the last archive as origin and the next sibling as its own, and its
`recoveryTarget: {targetName: <the base backup in the guard's answer>, backupID: <its
directory in the archive's base/>}` stops the recovery before the move. The restore point
has the name of the base backup. By a name the operator does not find the base backup
itself, so `backupID` names it.
When that cluster is healthy, restart Forgejo:

```sh
kubectl -n forgejo delete pod -l app.kubernetes.io/instance=forgejo
```

A push or a pull of an image shows the store a bearer, a ticket that Forgejo
signs and that names an account by its number. The restored database can give
the number of a deleted account to a new one. Forgejo makes a new signing secret
when its pod starts new, because an init container deletes the old one
(`initPreScript` in `k8s/platform/forgejo/helmrelease.yaml`). Then it refuses
every older bearer. A restart of the container `forgejo` alone runs no init
container and keeps the secret. So "restart Forgejo" here always means: delete
the pod.

The job `part-guard` starts a new pod itself when it restores Forgejo. But it
goes back to the Helm revision of the backup, and a revision from before
`initPreScript` does not have the script. After a restore to such a backup,
wait until Flux has applied main again, then delete the pod once by hand. This
holds while such a backup exists: the volume of `part-guard` keeps the two
newest backups of each part, so it ends when `part-guard` has made two backups
of Forgejo after `initPreScript` came.

## 4. Forgejo and the dump restore

```sh
kubectl apply -f k8s/platform/gateway-api/edge.yaml   # Gateway programs once cilium carries the gatewayAPI flags
# extract the HelmRelease values (no yq needed):
python3 -c "
import yaml
docs = list(yaml.safe_load_all(open('k8s/platform/forgejo/helmrelease.yaml')))
hr = [d for d in docs if d['kind']=='HelmRelease'][0]
yaml.safe_dump(hr['spec']['values'], open('/tmp/forgejo-values.yaml','w'))"
# from its upstream by the digest the OCIRepository names, as cert-manager above
digest=$(sed -n 's/^  ref: {.*digest: "\(sha256:[0-9a-f]*\)"}.*/\1/p' k8s/platform/forgejo/helmrelease.yaml)
helm install forgejo oci://code.forgejo.org/forgejo-helm/forgejo@$digest \
  -n forgejo -f /tmp/forgejo-values.yaml
```

`https://git.aisoftwarefactory.world/api/v1/version` answers 403 "Only signed
in user is allowed" for anonymous callers: the instance is private, that is
the healthy answer. Check authenticated (factory-admin, seed env) instead.

factoryd makes an account `run-<time>-<8 hex digits>` for each run that writes
to the store, and deletes it when the run ends. The restored database brings
back the accounts of the runs that were live at that time, and factoryd starts
only in section 6. So delete them now:

```sh
set -a; . ~/repos/ai-software-factory/.env.seed; set +a
fj() { curl -fsS -K <(printf 'user = "factory-admin:%s"\n' "$FORGEJO_FACTORY_ADMIN_PASSWORD") "$@"; }
FJ=https://git.aisoftwarefactory.world/api/v1
found=$(fj "$FJ/users/search?q=run-&limit=50")
jq -r '.data[] | select((.login | test("^run-[0-9]+-[0-9a-f]{8}$")) and .email == .login + "@factory.local" and (.is_admin | not)) | .login' <<<"$found" |
  while read -r account; do
    fj -X DELETE "$FJ/admin/users/$account?purge=true" && echo "$account deleted"
  done
[ "$(jq '.data | length' <<<"$found")" -lt 50 ] ||
  echo "Forgejo listed 50 accounts, its most in one answer. More may exist: run this block again."
```

The database comes back with the CNPG recovery, so only `repos/`
and the SSH host keys need the dump:

```sh
kubectl -n forgejo exec deploy/forgejo -c forgejo -- mkdir -p /data/git/gitea-repositories
tar -C <dump>/repos --owner=1000 --group=1000 -cf - . |
  kubectl -n forgejo exec -i deploy/forgejo -c forgejo -- tar -xf - -C /data/git/gitea-repositories
kubectl -n forgejo exec -i deploy/forgejo -c forgejo -- sh -c 'cat > /data/ssh/gitea.rsa' < <dump>/data/ssh/gitea.rsa
kubectl -n forgejo exec -i deploy/forgejo -c forgejo -- sh -c 'cat > /data/ssh/gitea.rsa.pub' < <dump>/data/ssh/gitea.rsa.pub
kubectl -n forgejo exec deploy/forgejo -c forgejo -- chmod 600 /data/ssh/gitea.rsa
kubectl -n forgejo delete pod -l app.kubernetes.io/instance=forgejo   # serve the old SSH host key
kubectl -n forgejo exec deploy/forgejo -c forgejo -- forgejo doctor check --run enable-push-options --fix
# never --run fix-push-mirrors-without-git-remote (README step 4)
```

## 5. Fast-forward pushes (before Flux's first sync)

Local clones are ahead of the dump; pushes made while Forgejo was down
reached GitHub only. Per repo, verify a strict fast-forward, then push:

```sh
cd ~/repos/ai-software-factory && git fetch forgejo
git rev-list --left-right --count forgejo/master...master   # 0 N, N > 0
git push forgejo master && git push origin master
cd ~/repos/ai-software-factory-code && git fetch origin
git rev-list --left-right --count origin/main...main && git push origin main
cd ~/repos/ai-software-factory-infra && git fetch origin
# the pre-push check asks the live factoryd, which is not up yet
git rev-list --left-right --count origin/main...main && git push --no-verify origin main
```

The code repo is the known case: its local main sits on the GitHub push
made during the teardown window, ahead of the dump's tree.

## 6. Flux, coredns, seed pass 2

The store of outside images and charts (org `upstream`) comes back with
the packages bucket and the CNPG recovery. The seed's Forgejo pass writes
its pull secrets, flux-system's among them, before Flux's first sync.
Check the store; if it is empty, fill it before that sync, since the
platform and its charts come from it:

```sh
set -a; . ~/repos/ai-software-factory/.env.tools; . ~/repos/ai-software-factory/.env.seed; set +a
bash scripts/seed-secrets.sh    # the Forgejo pass: org upstream, forgejo-registry, forgejo-charts, Flux's logins
# the nodes' login to the store, for their registry mirrors (no reboot)
sh talos/registry-mirrors.sh <node0> <node1> <node2>
curl -s -u "factory-admin:$FORGEJO_FACTORY_ADMIN_PASSWORD" \
  'https://git.aisoftwarefactory.world/api/v1/packages/upstream?type=container&limit=1' | jq length   # 1: it came back
# an empty store only: the copy (crane's login for the images, the
# REGISTRY_ pair for the Helm repository)
printf %s "$FORGEJO_FACTORY_ADMIN_PASSWORD" | crane auth login git.aisoftwarefactory.world -u factory-admin --password-stdin
REGISTRY_USER=factory-admin REGISTRY_PASSWORD="$FORGEJO_FACTORY_ADMIN_PASSWORD" \
  ~/repos/ai-software-factory-code/scripts/upstream-copy ~/repos/ai-software-factory-code/upstream-images.txt
(cd ~/repos/ai-software-factory-code && REGISTRY_USER=factory-admin REGISTRY_PASSWORD="$FORGEJO_FACTORY_ADMIN_PASSWORD" scripts/upstream-files)
```

Then the factory's own images. Main's CI cannot build them into an empty store:
factoryd makes the pod of each job, on the CI runner's image. Check whether the store holds what `k8s/` pins. When a line
says `MISSING`, build them all:

```sh
cd <a clean checkout of the code repository's main>
held() { for ref in $(grep -rhoE 'git\.aisoftwarefactory\.world/sf/[a-z-]+@sha256:[0-9a-f]{64}' k8s | sort -u); do
  if crane manifest "$ref" >/dev/null 2>&1; then echo "held: $ref"; else echo "MISSING: $ref"; fi
done; }
held
scripts/bootstrap-images      # prints six digests
# on the local base the store's name resolves only in the base's network:
#   <infra>/bases/local/shell env BUILD_NETWORK=container:factory-local scripts/bootstrap-images --add-host git.aisoftwarefactory.world=10.0.1.10
held                          # six lines, none MISSING
git commit -am "k8s: the images of the rebuild" && git push origin HEAD:main   # as controller
```

The new digests always differ from the old ones, since each build stores its
time beside the image, so `k8s/` must reach `main` before Flux applies it. A
push under `k8s/` alone starts no CI run. The images carry no signature. The
kubelet asks for none, and the roller asks for one only on an image that it
rolls. Images that a project builds for itself are not among the six.

Flux's logins stand already: the seed's Forgejo pass above wrote the Secrets
`flux-system`, `forgejo-pat` and `forgejo-commit-status` into `flux-system`
(`scripts/flux-logins`).

```sh
# the kinds, the controllers, then the sync
kubectl kustomize clusters/sf/flux-system | awk 'BEGIN {RS = ORS = "---\n"} /\nkind: CustomResourceDefinition\n/' | kubectl apply -f -
kubectl wait --for=condition=Established crd -l app.kubernetes.io/part-of=flux --timeout=1m
kubectl apply -k clusters/sf/flux-system -l app.kubernetes.io/part-of=flux
kubectl -n flux-system wait --for=condition=Available deploy --all --timeout=10m
kubectl apply -k clusters/sf/flux-system
# Flux's first platform sync rolls the Forgejo release (503 for ~1 min): retry
# [trap] if the source stays suspended on a TLS handshake timeout in-cluster:
kubectl apply -f k8s/platform/coredns.yaml
kubectl -n kube-system delete pod -l k8s-app=kube-dns
#   Talos coredns carries no reload plugin: the Corefile rewrite needs the pod
#   restart, or in-cluster DNS keeps answering the public edge IP
kubectl -n flux-system annotate gitrepository/flux-system \
  reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite   # force the retry
bash scripts/seed-secrets.sh    # pass 2
```

## 7. OpenBao snapshot

On a rebuild only. After a failed move of OpenBao the job `part-guard` does
the same by itself, with its own snapshot from before the move.

Throwaway init, ship the snapshot, restore, restart, open OpenBao with the
seed file's keys, give each node its part (README step 7):

```sh
kubectl -n platform exec openbao-0 -- bao operator init -key-shares=1 -key-threshold=1 -format=json > /tmp/bao-init.json
chmod 600 /tmp/bao-init.json
RT=$(jq -r .root_token /tmp/bao-init.json)
kubectl -n platform cp <restore-dir>/openbao-*.snap openbao-0:/tmp/openbao.snap
# [trap] `kubectl exec -i -- sh -c 'cat > file'` can land a 0-byte file: use cp
printf '%s' "$RT" | kubectl -n platform exec -i openbao-0 -- \
  sh -c 'BAO_TOKEN="$(cat)" bao operator raft snapshot restore -force /tmp/openbao.snap'
kubectl -n platform delete pod openbao-0
scripts/openbao-parts wait     # up to 5 minutes for the nodes, then the seed file's keys
scripts/openbao-parts split    # a one-part snapshot gets its parts; a split one gets them placed
#   check: this says "open already" or "the nodes opened it"
kubectl -n platform delete pod openbao-0 && scripts/openbao-parts wait
shred -u /tmp/bao-init.json
bash scripts/seed-secrets.sh    # pass 3: platform 28 / forgejo 19 / factory 16
```

## 8. Hand tokens, merge protections, CronJobs

```sh
# kubeconfig context: scripts expect admin@sf; talosctl may have written admin@sf-1
kubectl config rename-context admin@sf-1 admin@sf
# force the first clone of the code repository
kubectl -n flux-system annotate gitrepository/factory-code \
  reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite
bash scripts/setup-factory-merge.sh    # reads back the protections exactly
```

Per-project tokens: the gateway DB rows carry token values the restore
brings back; a token revoked by hand leaves factoryd logging `access token
does not exist` per project every reconcile. Rotate every project in
factory/projects/ but the factory's own two, which hold no tokens:

```sh
for f in factory/projects/*.yaml; do
  p=$(basename "$f" .yaml)
  case $p in ai-software-factory-code|ai-software-factory-infra) continue ;; esac
  kubectl -n factory exec deploy/factoryd -- factoryd register-project --name "$p" --rotate
done
```

`openbao-config` and `signoz-objects` CronJobs fail during the sealed or
rolling window; the next 10-minute run converges (`Complete`, later runs
`no change`). The failures fire signoz webhook issues on this repository:
close them with a note once the jobs converge.

## 9. Gate, and the image pin

Start the first run of the code repository's main once factoryd runs: push a
commit that changes a file outside `k8s/`. An empty commit and a push under
`k8s/` start none. The run builds, signs and pushes the factory's images. When
none differs from the one that `k8s/` pins, the roll monitor notes the run as
skipped and rolls nothing, which is as good. Else it opens a roll card whose
pull request writes the new digests into `k8s/`. That pull request waits
on a merge approval (the repo's merge rule is human): approve it as
controller (`scripts/console-as.sh login && console-as.sh approve <id>`,
the approval request id is in the gateway DB) or every later card of the
repo queues behind the roll and stalls. The end check: main's run is green, a roll that opened is merged, and `held` of
section 6, on the new main, prints six lines and none `MISSING`.
Then the README step 9 gate: repo HEADs match both remotes, Stage 2 exit
tests, CI green on main, one task through authenticated intake to a fork
PR with checks on the untrusted runner and job-env-audit green, ledger
`spent_eur` equal to the LiteLLM key's own spend.
