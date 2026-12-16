# The local base

The factory on one machine: three Talos machines under QEMU and KVM inside
one Docker container, so the host needs Docker and /dev/kvm only, no root.
Above the base everything is the Hetzner factory's: the same Talos image
and patches, Cilium, Flux, every manifest and image, the same three names.

- `base NAME up|check|upgrade|down` builds, checks, upgrades and removes
  one instance: `local`, the live base (container `factory-local`, state
  in `~/factory-local`, three nodes of 16 GB, ports 6443, 80, 443 and
  50000-50002), or `trial`, one node of 6 GB beside it (container
  `factory-trial`, state in `~/factory-trial`, each port 10000 higher).
  Every port is bound on 127.0.0.1 only.
- `nodes.sh` (the container's entrypoint) bridges the machines on
  10.0.1.0/24, the Hetzner private network's addresses, hands out
  10.0.1.10-12 by DHCP and answers the three names with 10.0.1.10.
- `talos-config.sh` writes the machine configs from `talos/patches.yaml`
  and `talos/node-<N>.yaml`, at the Kubernetes of `upstream-images.txt`.
- `shell` runs a command in the base's network, where the factory's names
  resolve to it: the runbook's commands that reach Forgejo run there.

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
pod of RuntimeClass `gvisor` on each node and reads gVisor's banner from
its `dmesg`, and prints the Talos, extension, Kubernetes, Cilium and Flux
versions that run.

`base NAME upgrade TALOS K8S` upgrades in place, node by node: it confirms
the node runs the schematic of `upstream-images.txt`, drains it, runs
`talosctl upgrade` with that schematic's installer at TALOS (never the
default installer, which lacks gVisor), and waits for health and the
check; then `talosctl upgrade-k8s` to K8S if the cluster runs another
version, then Cilium if `upstream-images.txt` pins another one. It stops
at the first failure and names the step. The same-schematic upgrade keeps
the gVisor extension: v1.14.1 to v1.14.8 on the trial, 2026-12-16.
Rehearse on the trial first:

    bases/local/base trial up
    bases/local/base trial upgrade v1.14.8 v1.37.4
    bases/local/base trial down   # container, disks, state; refuses local

Start and stop the live base with `scripts/factory-on local` and
`scripts/factory-off local`; `docker stop factory-local` powers the
machines down cleanly.

After a start, OpenBao is sealed: unseal it with `OPENBAO_UNSEAL_KEY`.

Each machine has 16 GB: the trusted CI runner alone asks for 7 GiB, so a
smaller node cannot hold it.

The agent servers run at Hetzner, behind firewalls that admit only the
addresses in ConfigMap `factory/cluster-facts`. On this base that is the
address the home connection leaves through, which `scripts/factory-on
local` measures and writes (it never enters the repository). When the
home address changes while the factory runs (a reconnect), an agent server
refuses the gateway's SSH until `scripts/cluster-facts local` writes the
new address and restarts factoryd and the gateway.

This base has no build machines: `cluster-facts` says `build_machines:
none`. A rented build machine would fetch buildkit and every base image
from the store at `git.aisoftwarefactory.world`, which this base does not
serve to the internet. factoryd rents none, and a pull request's `pr /
image-build` ends green with the line "No image built: this base has no
build machines." Main's image jobs build every image on the trusted runner
after the merge, and a failed build there stops the deploy. A project
seeded from the template `ts-go` builds its image only on a build machine,
so on this base its image jobs fail at once with a line that says so.
