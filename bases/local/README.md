# The local base

The factory on one machine: three Talos machines under QEMU and KVM inside
one Docker container, so the host needs Docker and /dev/kvm only, no root.
Above the base everything is the Hetzner factory's: the same Talos image
and patches, Cilium, Flux, every manifest and image, the same three names.

- `base NAME up|check|upgrade|save|restore|round|node-update|part-guard|forget|recreate|openbao|down`
  builds, checks, upgrades, saves, puts back, recreates the container of
  and removes one instance: `local`,
  the live base (container `factory-local`, state in `~/factory-local`,
  three nodes of 12, 21 and 16 GB, ports 6443, 80, 443 and 50000-50002), `trial`, one
  node of 12 GB and 6 cores beside it (container `factory-trial` capped at
  17 GB, its node and a build VM, state in `~/factory-trial`, each port
  11000 higher), or `trial3`,
  three nodes of 4 GB with the node layer only, to rehearse what only
  several nodes do (each port 15000 higher), or of 5.5 GB with the factory
  (`up factory`, "The nodes moved by a card"). Every port is bound on
  127.0.0.1 only.
- `nodes.sh` (the container's entrypoint) bridges the machines on
  10.0.1.0/24, the Hetzner private network's addresses, hands out
  10.0.1.10-12 by DHCP and answers the three names with 10.0.1.10. Every
  other name goes to the container's two resolvers, 1.1.1.1 and 9.9.9.9,
  which `base` sets at its start: the host's own list is not used. On
  `local` and `trial` it also runs the build machines (below).
- `talos-config.sh` writes the machine configs from `talos/patches.yaml`
  and `talos/node-<N>.yaml`, at the Kubernetes of `upstream-images.txt`, or
  of the list that `UPSTREAM_IMAGES` names.
- `shell` runs a command in the base's network, where the factory's names
  resolve to it: the runbook's commands that reach Forgejo run there.
- `factory.sh` builds the factory's parts on the trial and runs its card
  (below); `trial.patch.yaml` and `demo/` belong to it. `node-tree` and
  `small-session.yaml` make the `trial3` whose nodes move by a card.

`base NAME up` builds the node layer from nothing at the pins of
`upstream-images.txt`: the node image of the Talos installer's schematic,
one thin 320 GB disk per node on it, new Talos secrets and configs, the
container, the configs applied, etcd bootstrapped, the Gateway API CRDs,
Cilium (`scripts/cilium-install`) and Flux's controllers, without a source.
It refuses to start below the memory the instance needs plus 9 GiB. The
nodes pull through the store's mirror, which a new instance does not run
yet, so containerd falls back to the upstream registries. Above the node
layer, the live base is re-seeded by `docs/reseed-runbook.md` from section 3.

`base NAME check` waits for every node Ready and Cilium healthy, starts a
pod of RuntimeClass `gvisor` on each node and reads gVisor's kernel name
from its `uname -r`, prints the Talos, extension, Kubernetes, Cilium and Flux
versions that run, waits until every Deployment, StatefulSet and CNPG
cluster serves, and where Flux has Kustomizations, asks each for a reconcile and waits
until that reconcile is done and Ready (a Ready from before a stop
proves nothing).

`base NAME upgrade TALOS K8S` upgrades in place, node by node: it confirms
the node runs the schematic of `upstream-images.txt`, drains it, runs
`talosctl upgrade` with that schematic's installer at TALOS (never the
default installer, which lacks gVisor), waits for `talosctl health` (every
etcd member back and agreeing, every node Ready), unseals OpenBao and runs
the check before the next node; then `talosctl upgrade-k8s` to K8S if the
cluster runs another version, then Cilium's install script, which moves
the version and the values and leaves the agents as they are when neither
changed. It stops at the first failure and names the step. With
several nodes the drain evicts, so the disruption budgets hold: CNPG
switches its primary away from the cordoned node first. A lone node has
nowhere to move a pod to, so there the drain deletes. Either way the drain
leaves OpenBao's server alone: its budget never lets it go, and its volume
ties it to the node, so it stops with the reboot. OpenBao seals itself on
every start, and the nodes open it with their parts of its key
(`scripts/openbao-parts`). Past 5 minutes the step opens it with the live
seed file `~/repos/ai-software-factory/.env.seed` or the instance's
`seed.env`, so a saved state from before the parts starts too. The
same-schematic upgrade keeps the gVisor extension: v1.14.1 to v1.14.8 on
the trial, 2026-12-16.

## The round

`base NAME round TALOS K8S` is the whole update of one instance, the one
command a local agent runs: `save`, `upgrade TALOS K8S`, `check`, and on
the trial `card`. It refuses before the save unless `talosctl` on this
machine is at TALOS: an older one does not know the upgrade paths of the
new Talos, such as its newest Kubernetes minor. When a step after `save` fails, it runs `restore` and
`check` and exits non-zero with one line that names the step and says the
instance is back at the saved state. On success it prints the versions
before and after and keeps the saved copy until the next `save`.

- `save` refuses unless the disk has twice the state's size free. It
  stops the instance the way a reboot of the machine and
  `scripts/factory-off` do, `docker stop`: every node powers down by ACPI,
  Talos stops its pods and etcd. A container that does not exit 0 within
  300 seconds was killed, and nothing is saved. Then it copies the whole
  state directory to `~/factory-NAME.saved` with sparse files kept (a
  temporary name first, so a second `save` replaces the first only once
  complete), starts the instance and waits until it is healthy: `talosctl
  health`, OpenBao unsealed, the check.
- `restore` stops the instance, puts the saved state in place of the
  current one, starts it and waits the same way. The saved copy stays.
- The saved copy is for the round alone, where a local session changes what lies under the
  nodes. It stops the factory. Before every other change of the base layer the factory
  makes its backup by itself while it runs (`k8s/platform/part-guard/README.md`).
- `forget` removes the saved copy; `down` removes it with the instance.

Rehearse on the trial first, then on `trial3` for what several nodes do;
one rehearsal at a time, each takes its memory out of the machine's
capped work (`factory-work.slice`) while it exists:

    bases/local/base trial up
    bases/local/base trial round v1.14.8 v1.37.4
    bases/local/base trial part-guard litellm   # backup, broken data, restore of one part
    bases/local/base trial down   # container, disks, state, saved copy; refuses local
    bases/local/base trial3 up
    bases/local/base trial3 openbao   # OpenBao alone, opened by each two of its three parts
    bases/local/base trial3 round v1.14.8 v1.37.4
    bases/local/base trial3 down

Measured on 2026-12-24, the trial (17 GiB of state on ext4, so a plain
sparse copy): `up` 11.5 minutes, `check` 10 seconds, `card` 1.5 minutes.
Measured on 2026-12-16: `round v1.14.8 v1.37.4` 14 minutes:
`save` 4 (stop 40 s, copy 20 s, start until healthy 3), the Talos
upgrade 4, the Kubernetes upgrade 4.5, `check` and `card` 2. `restore`
took 3.5 (stop 40 s, copy back 20 s, start until healthy 2.5); the trial
then ran v1.14.1 and v1.37.0 again, and a card merged. `round v1.14.8
v1.37.99` upgraded Talos, then `upgrade-k8s` refused the version; the
round restored the trial and ended after 15 minutes with "round: upgrade
failed; trial is back at the state saved at 20:44:37, Talos v1.14.1,
Kubernetes v1.37.0, kubelets v1.37.0". `trial3`, three nodes: `round` 15
minutes, `save` 2.5 of them, the three Talos upgrades 5.5, Kubernetes 7.
Its drains waited on a disruption budget that allowed nothing and went
on once it allowed one pod, and `talosctl health` saw all three etcd
members after each node.

The host reaches each instance's Kubernetes API and edge through sf-0
alone: while sf-0 reboots, both are away, and `upgrade` waits for the
API before it uncordons sf-0. A stop leaves the pods it ended as failed;
`start` deletes them, as `scripts/factory-on` does.

What the rehearsals do not prove for the live base: CNPG's switchover of
its primary away from a drained node and the budgets of its instances,
the drain leaving OpenBao's server in place on sf-1, a stop within docker's 300
seconds under the live load, and the length of the copy of the live
state. A restore rewinds everything the instance holds, and on the live
base the database's archive in the backup bucket: `save` notes its moment
in `.saved-at`, and `restore` moves every object the archive got from
that moment on to `stale/<moment>/` before the instance starts. A replica
reads the archive before it follows the primary, so the log of the
history thrown away would lead it past the restored primary. If the move
fails, the instance stays stopped and `restore` says so. A restore does
not rewind the push mirrors and the issues and comments on GitHub. Run the round while no card runs and outside 02:00 to 03:00 UTC,
when the database's daily backup and Forgejo's dump run.

The trial runs the code of the live factory. When this tree's `factory/` holds
a key that only the next release knows, factoryd refuses it and `up` waits in
vain. Then name a commit whose configuration the live code takes:

    FACTORY_CONFIG=main bases/local/base trial up

## The backups of a part on the trial

`base trial part-guard PART` proves the job `k8s/platform/part-guard` on
`forgejo`, `temporal`, `litellm` or `openbao`. It needs a trial that is up.

1. It makes the trial's own place for backups (`backups/`): the store of the
   Barman plugin and the CronJob `forgejo-dump`, both on a bucket of the
   trial's S3 server.
   The refusal of the live buckets stays and reads these files too.
2. It applies the job of this tree, each minute, and suspends Flux's part
   `part-guard` for that time.
3. It writes a word into the part's data and asks for the backup.
4. It changes the word and drops a table of the part (Forgejo: also a commit
   in repository `sf/part-guard-proof`).
5. It sets the move to `merge` with a deadline one minute away and gives no
   verdict. The guard must restore by itself. Then the word, the table and the
   repository must be the backup's, the part must answer and Flux must be held.
6. It asks for the restore, as factoryd does later. The guard must answer
   without a second restore.
7. It says `reverted`. Flux must go on, and the part must still answer with
   the old data.

For `postgres` it makes the backup, and the guard must refuse the restore.

Every backup holds the three pieces for a new cluster. The command

    bases/local/base trial part-guard base-layer

asks for the backup of a change that moves no part, and then looks for each piece: the
two files in the trial's bucket and the etcd snapshot on the claim. The trial's job
`node-update` makes the snapshot, so its Flux part must be ready.

`cnpg-operator` and `barman-plugin` store nothing, so their way back is the
revert. The command writes a word before the move and one after it, takes the
move back by a commit, and wants both words. After each step the WAL must reach
the archive and a `Backup` must complete. With two versions, `postgres` does the
same without the guard:

    bases/local/base trial part-guard cnpg-operator 1.30.1 1.31.0
    bases/local/base trial part-guard barman-plugin v0.15.0 v0.16.0
    bases/local/base trial part-guard postgres 18.6-system-trixie 18.7-system-trixie

The newer versions come from this tree's `upstream-images.txt` and
`upstream-files.txt`. The trial's cluster has one instance, so an update
restarts it. The live one has three and promotes a replica first.

Without a version change the rollback finds nearly the same objects, so the
proof that counts makes a real move:

    bases/local/base trial part-guard openbao 2.6.3 2.7.3

The two words are tags of the part's image. The part must run the older one:
a downgrade on migrated data proves nothing. The command commits the newer
one to the trial's main, and Flux applies it. A third word is the version of
the part's chart, when the move takes a newer one along:

    bases/local/base trial part-guard temporal 1.32.4 1.33.0 1.10.0

The command prints the version of the part's schema before and after the move.
Then it runs the part's own CronJobs once, which must complete: OpenBao 2.7.4
came up healthy and refused what `openbao-config` writes.
After the restore it wants the older version and the older schema, puts main
back (Forgejo's restore does that by itself) and wants the older version again
once Flux goes on.

The trial's own store holds the older image alone, the one that this tree
names. The command copies the newer one from the live store, which must be on,
or from its maker when the live store lacks it. So a move to a minor that the
code repository's `upstream-images.txt` does not name yet can be proven. A
move within a minor brings no migration as a rule and proves less.

To start from another version than the one of this tree, set it in
`k8s/platform/PART/helmrelease.yaml`, chart and digests included, before
`trial up`.

## The job on a trial

`k8s/platform/node-update` updates the nodes from inside the cluster
(`talos/README.md`). `base trial|trial3 node-update TALOS K8S` runs it on a
trial, towards these versions. It refuses `local`, where git
switches the job on. It reads the digests of the two images from their makers
with `crane`. On `trial` it suspends Flux's part `node-update` first, which
would suspend the job again; the part stays so until `down`, so `check` does
not end there any more.

Build the trial one step behind, by a list of older versions, so that the job
has a way to go. The versions here are examples:

    sed -E 's|(installer/[0-9a-f]+):v[^@]*|\1:v1.14.8|; s|(kube-apiserver):v[^@]*|\1:v1.37.4|' \
      upstream-images.txt > /tmp/older-images.txt
    UPSTREAM_IMAGES=/tmp/older-images.txt bases/local/base trial3 up
    bases/local/base trial3 node-update v1.15.0 v1.38.0

Where no factoryd answers the canary, as on `trial3` without the factory, a
human does:

    id=$(kubectl -n factory get configmap node-canary-request -o jsonpath='{.data.id}')
    kubectl -n factory create configmap node-canary-result --from-literal=id="$id" \
      --from-literal=result=proven --dry-run=client -o yaml | kubectl apply -f -

Every proof reads the job's lines and `kubectl get nodes`. On `trial3`, with
three nodes:

- **The session wait:** before the start, a pod that sleeps in a namespace
  `factory-agents-t-1` on the node that the job cordons. The job must name it
  and not drain; it goes on once the pod is deleted.
- **The order and the lock:** one node at a time, the job never drains the
  node it runs on, and of two runs at once one says that the other is at work.
- **The failed canary:** answer `result=failed`. The node must return to the
  old Talos by `talosctl rollback`, and no other node starts.
- **The way back that Talos takes by itself:** right after the line
  "restarted", run `talosctl rollback` on that node by hand. The job must
  report that Talos went back.
- **The interrupted drain:** a disruption budget that allows nothing for a
  pod on the cordoned node. The job must say that the drain did not end, and
  go on by itself once the budget is gone.
- **The sick node:** as soon as the node is back on the new Talos, a pod in
  `kube-system` with `nodeName` of that node and a readiness probe that fails
  (Talos stops no kubelet through its API). The node must stay cordoned, and
  after 15 minutes the job must mark the version and roll the node back, once
  a session on it has ended.
- **The wall:** `nc -w 3 10.0.1.10 50000` from a pod in `default` must fail,
  and the same pod must still resolve and reach other addresses. A pod and a
  change of ConfigMap `state` by the admin in `node-update` must be refused,
  and so must a CronJob that is applied as Flux without the mark of the part.
- **The end of a finished run:** `kubectl -n node-update patch cronjob
  node-update --type json -p '[{"op":"replace","path":
  "/spec/jobTemplate/spec/ttlSecondsAfterFinished","value":60}]'` as Flux
  (`--as system:serviceaccount:flux-system:kustomize-controller`). Two minutes
  later `kubectl -n node-update get jobs` must show no Job that finished more
  than a minute before and none with a deletion timestamp: the garbage
  collector may take its finalizer off.
- **Kubernetes:** after the last node, the etcd snapshot, the new version and
  the canary.

On `trial`, the lone node with the factory on it: the run that restarts the
node dies and the next one goes on; delete the running pod during the wait
and during the drain, the job must go on the same way; then `card`.

## The nodes moved by a card

`trial3` with the factory proves both sides together: factoryd files the card of
the part, sets the pause, changes the versions file, waits for the job, answers
its canary by a real card, and judges the move. Commit the tree first, since the
trial takes the commit:

    sed -E 's|(installer/[0-9a-f]+):v[^@]*|\1:v1.14.8|; s|(kube-apiserver):v[^@]*|\1:v1.37.4|' \
      upstream-images.txt > /tmp/older-images.txt
    UPSTREAM_IMAGES=/tmp/older-images.txt bases/local/base trial3 up factory
    bases/local/base trial3 nodes stop
    bases/local/base trial3 nodes bad
    bases/local/base trial3 nodes good
    bases/local/base trial3 down

Each round first gives the trial its place for backups, since every move of the nodes and
of Flux waits for a fresh backup. The times below are from before that.

The nodes start at the older versions, and so do the two versions files of the
trial's main (`node-tree`). Its lists name the versions of this tree. The trial
holds the project `canary`, made of the demo project, so its sessions ask the
fake provider. The other parts wait for `kubernetes`, and `config-check`, which
reads copies that the trial's store lacks, is left out. The database has two instances, so a
drain moves its primary as on the live base. Each round has its own routine
`update-<round>`, since a dropped version stays dropped for its routine:

- `stop`: sf-1 is cordoned by hand. The job stops, the card ends with its reason,
  the old version is back, and Talos is not dropped.
- `bad`: the canary's issue is closed, so its card ends without a merge. The job
  rolls the first node back, the card fails, the factory drops the version, and
  the pause ends once the node is free.
- `good`: Talos on all three nodes, then Kubernetes, a card each.

Every round prints each new line of the card, the pause, the job's state and the
nodes, checks the end, and fails when it is another one. A canary's merge asks the
project agent, which the fake provider cannot play, so `good` merges it by the
account `sebastian`.

Measured on 28 December 2026: `up factory` 21.5 minutes, `stop` 21, `bad` 30,
`good` 88, of which Talos 32 and Kubernetes 7 on the nodes. The job starts
nothing between 01:30 and 03:30 UTC, so begin four hours before.

The three nodes have 5.5 GB each. For that a session requests 768 MiB instead of 4 GiB
(`small-session.yaml`) and Envoy 128 MiB instead of 512, so this trial does not
show that a session's real request fits on a node. The build machines are left
out, and telemetry too, so no alert can fail a move here.

## Flux moved by a card

The same trial with an older Flux proves the part `flux`: the lists name the
version of this tree, and the nodes are at theirs already (`flux-tree`). It needs
a live factory that knows `data: patch`, since the trial runs the live factory's
code.

    FLUX=v2.9.4 bases/local/base trial3 up factory
    bases/local/base trial3 flux kustomize
    bases/local/base trial3 flux helm
    bases/local/base trial3 flux good
    bases/local/base trial3 flux kinds
    bases/local/base trial3 down

- `kustomize` and `helm`: the list names a copy of the maker's image whose
  entrypoint makes the controller watch no object. It is ready and reconciles
  nothing. The chain must not turn green, and part-guard takes all four back.
- `good`: the maker's images, a card with its canary.
- `kinds`: Flux v2.10.2, which stores Alert and Provider in a new version, with a
  helm-controller that crashes. The guard takes the controllers back, Kubernetes
  refuses the older kinds, and the card asks a human. The round prints its words,
  then does what part-guard's README tells under "By hand".

## The trial's factory

On the trial, `up` goes on past the node layer and builds the smallest
factory a card needs from issue to merge: Postgres, Forgejo, OpenBao,
Temporal, LiteLLM with the fake provider, the gateway and factoryd, one
small copy of each. Flux reads `clusters/trial`: `clusters/sf` with its
paths moved, and `clusters/trial/platform`, which is `k8s/platform` with
patches that say what differs. It leaves out telemetry, the backups, the
push mirrors, Athens and the build cache; Postgres
starts empty (`initdb`) and archives nowhere, Forgejo keeps its data on
the node, factoryd's session records go to an S3 server of the trial's
own (`clusters/trial/platform/s3.yaml`), the certificates come from the
trial's CA, which the node trusts, and the memory requests sit at the
measured working sets. The live cluster's Flux reads `clusters/sf` and
`k8s/platform`, which reference nothing of `clusters/trial`.

`factory.sh factory` does the steps a rebuild does by hand, inside the
trial's network:

1. renders `clusters/trial` and the live factory's code at the commit
   the live Flux applies, and refuses a rendering that names a live
   bucket, the database archive, the GitHub mirror or the live object
   storage;
2. writes `~/factory-trial/tools.env` and `seed.env`: a dummy for every
   provider, Hetzner and Cloudflare key, fresh passwords, a throwaway S3
   key pair, no GitHub token; `scripts/seed-secrets.sh` reads them;
3. applies the namespaces, the priority classes, local-path, the CNPG
   operator and CoreDNS, then the Postgres cluster and its databases;
4. installs Forgejo and cert-manager from the charts their HelmReleases
   name, pushes the live factory's code commit and this tree into org `sf`, with
   `demo/` added as the project `demo` and every project outside org `sf`
   left out (`trial-projects`: the trial holds no other org, and none of
   their environments' images) and without the infra project's `parts` and
   its routine `update`, whose moves need the project `canary` (`trial3` keeps
   them, see above), and makes the
   accounts and tokens a restore would bring;
5. seeds the trial's store: every image the renderings name by digest
   and every chart, copied from the live store with its read login
   `factory/forgejo-registry-read`, read once and deleted after the copy.
   The node resolves the store's name to itself, so it pulls nothing from
   the live side;
6. points Flux at `clusters/trial`, initialises OpenBao with its key in
   one part (key and root token in `seed.env`), puts the part on the node,
   which opens OpenBao, waits for Flux to apply the
   factory's gate namespace and seeds again, which writes the gate's
   Secret `gate-keys` (its pod does not start without it, and Flux's wait
   on the factory fails once the deployment's deadline passes); `base`
   then waits until every Kustomization is ready.

`base trial check` adds every part's health and the refusal above, run
again on what is running. `base trial card` files one issue in `demo/demo`
as `sebastian`, labelled `agent`, with a reproduction; the fake provider
writes the change, the review's canned answer finds it a strict
improvement, the demo template's one check runs on a `pr-untrusted` runner
pod, and the project's rule `auto` merges it. It prints the card's path:
the track, the sandbox pod and its RuntimeClass, the checks, the merge
commit, and the node's peak memory.

Start and stop the live base with `scripts/factory-on local` and
`scripts/factory-off local`; `docker stop factory-local` powers the
machines down cleanly. After a start, the nodes open OpenBao by
themselves. The three disks and the seed file lie on this one machine, so
the split of the key protects nothing against it.

The machines have 12, 21 and 16 GB (`SIZES` in `base`). The trusted CI
runner alone asks for 7 GiB, and only the third machine can hold it. Beside
the base's own pods, the second machine holds one check of the code repository of 4.4 GiB and
two sessions of 4 GiB at a time. The base's own pods ask for 23.2 GiB: in 40
hours the three machines together used at most 22.9 GiB. With 13 GB the
second machine held one session or one check, and every card, check and
proof run waited for that one place.

The agent servers run at Hetzner, behind firewalls that admit only the
addresses in ConfigMap `factory/cluster-facts`. On this base that is the
address the home connection leaves through, which `scripts/factory-on
local` measures and writes (it never enters the repository). When the
home address changes while the factory runs (a reconnect), an agent server
refuses the gateway's SSH until `scripts/cluster-facts local` writes the
new address and restarts factoryd and the gateway.

## The build machines

A pull request's image is untrusted code. On this base it builds on a
throwaway VM inside the base's container, as on the Hetzner base it builds
on a throwaway Hetzner server: factoryd keeps all of its build-machine code
(a certificate authority per VM, mutual TLS, the cloud-init, the firewall,
the collector) and, with `build_machines: local`,
points its Hetzner client at `build-machines.py` on 10.0.1.1:8780. That
agent answers the calls factoryd makes (servers, firewalls, the empty
volumes and primary IPs, a price list of 0 EUR) with one qemu VM at a time:
a 40 GB thin overlay on the store's copy of `upstream-files.txt`'s
`debian-cloud` line, a NoCloud seed with the user data factoryd wrote, a
static address. A second create while one VM lives gets
`resource_limit_exceeded`, which factoryd reads as "no slot yet". A delete
kills the qemu and removes its tap, rules and files. The agent has no
database: a start drops whatever an earlier run left.

The network, in `nodes.sh`: the VMs sit on bridge br1, 10.0.2.0/24, outside
the 10.0.1.0/24 that the Talos firewall trusts. Each VM's firewall becomes
its rules in chain `build-vms`, the only way into and out of br1: in, tcp
1234 from the nodes' addresses (factoryd's `CI_LOCAL_BUILD_VM_SOURCES`);
out, tcp 80 and 443 and DNS. Of the private ranges a VM reaches the
store's edge at 10.0.1.10:443 alone; the nodes' other ports, the agent, the
Docker host and the home network are dropped. Of the container it reaches
DNS alone, a dnsmasq on 10.0.2.1 that answers the factory's names with
10.0.1.10. Nothing of it is published on the host.

The VM has 4 GiB and 2 cores (`VM` in `base`), outside the nodes' memory:
the live base takes 53 GB with it, the trial's container 17 GB. `base`
writes the agent's token into the state (`build-machines.token`) when it
makes the container, and `scripts/cluster-facts local` writes
`build_machines: local` and secret `factory/local-build-machines` from it;
a state without the token, such as one saved before, says `none` and
starts no agent. On the trial, `factory.sh` writes both and copies
buildkit and the image into the trial's store, and the agent gives each
VM the trial's CA (`/w/ca.crt`), which the trial's store's certificate
comes from. `base NAME recreate` puts a new `nodes.sh` or agent in place:
the nodes power down as on a stop, the container is made again from the
node image, and the nodes start from their disks.

Measured on the trial on 2026-12-17: from factoryd's create to buildkitd
answering on tcp 1234, 23 to 25 seconds (the job waits 180). The template
`ts-go`'s image and a probe image built in 56 seconds of the `image` job,
and the VM's qemu peaked at 2.8 GiB resident. The code repository's
`Dockerfile.sandbox` built in 114 seconds and filled the VM: its qemu
peaked at 4.1 GiB, the 4 GiB of the guest and qemu's own. From a `RUN`
step the VM reached the store and the internet and was refused at
10.0.1.10 on 6443, 50000 and 10250, at 10.0.1.11 on 6443 and 50000, at
the agent and at the Docker host. `recreate` took 5.5 and 7 minutes, the
stop 45 and 85 seconds of them. Not measured: the code repository's
`Dockerfile` and `Dockerfile.runner` on the VM.
