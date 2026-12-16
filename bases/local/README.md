# The local base

The factory on one machine: three Talos machines under QEMU and KVM inside
one Docker container, so the host needs Docker and /dev/kvm only, no root.
Above the base everything is the Hetzner factory's: the same Talos image
and patches, Cilium, Flux, every manifest and image, the same three names.

- `nodes.sh` (the container's entrypoint) bridges the machines on
  10.0.1.0/24, the Hetzner private network's addresses, hands out
  10.0.1.10-12 by DHCP and answers the three names with 10.0.1.10. It
  publishes 6443, 80, 443 and the Talos APIs 50000-50002 on 127.0.0.1.
- `talos-config.sh` writes the machine configs from `talos/patches.yaml`
  and `talos/node-<N>.yaml` into `~/factory-local/talos`.
- `shell` runs a command in the base's network, where the factory's names
  resolve to it: the runbook's commands that reach Forgejo run there.

State lives in `~/factory-local`: the disks, the Talos secrets and configs,
the kubeconfig. Start and stop:

    docker build -t factory-local-nodes:1 bases/local
    docker run -d --name factory-local --cap-add NET_ADMIN --device /dev/kvm \
      --device /dev/net/tun --sysctl net.ipv4.ip_forward=1 \
      -v ~/factory-local:/w -p 127.0.0.1:6443:6443 -p 127.0.0.1:80:80 \
      -p 127.0.0.1:443:443 -p 127.0.0.1:50000-50002:50000-50002 \
      --stop-timeout 300 --restart unless-stopped factory-local-nodes:1
    docker stop factory-local   # the machines power down cleanly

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
