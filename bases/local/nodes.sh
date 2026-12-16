#!/bin/sh
# Runs the Talos machines of one local base instance ($NODES) inside this
# container's own network namespace: bridge br0 is the private network
# 10.0.1.0/24 of the Hetzner base, dnsmasq hands out the same addresses and
# answers the factory's three names with the gateway node, and the
# published ports reach the nodes' APIs and the gateway.
set -eu
: "${NODES:?the nodes as index:MiB, set by bases/local/base}"
CPUS=${CPUS:-8}
DISKS=/w/disks

ip link add br0 type bridge
ip addr add 10.0.1.1/24 dev br0
ip link set br0 up
iptables -t nat -A POSTROUTING -s 10.0.1.0/24 ! -d 10.0.1.0/24 -j MASQUERADE
# what arrives on a published port reaches the node from 10.0.1.1, inside
# the address range the Talos firewall admits
iptables -t nat -A POSTROUTING -o br0 ! -s 10.0.1.0/24 -j SNAT --to-source 10.0.1.1
fwd() { iptables -t nat -A PREROUTING -i eth0 -p tcp --dport "$1" -j DNAT --to-destination "$2"; }
fwd 6443 10.0.1.10:6443
fwd 80 10.0.1.10:80
fwd 443 10.0.1.10:443
fwd 50000 10.0.1.10:50000
fwd 50001 10.0.1.11:50000
fwd 50002 10.0.1.12:50000

hosts=""
for name in git console signoz; do hosts="$hosts --host-record=$name.aisoftwarefactory.world,10.0.1.10"; done
leases=""
for n in $NODES; do i=${n%%:*}; leases="$leases --dhcp-host=52:54:00:00:01:1$i,10.0.1.1$i,sf-$i,infinite"; done
# shellcheck disable=SC2086
dnsmasq --interface=br0 --bind-interfaces --dhcp-range=10.0.1.100,10.0.1.200,12h \
  --dhcp-option=option:router,10.0.1.1 --dhcp-option=option:dns-server,10.0.1.1 \
  --no-hosts $hosts $leases --log-facility=- --pid-file=/run/dnsmasq.pid

pids=""
for n in $NODES; do
  i=${n%%:*}; mem=${n##*:}
  ip tuntap add tap$i mode tap
  ip link set tap$i master br0 up
  qemu-system-x86_64 -enable-kvm -cpu host -smp "$CPUS" -m "$mem" -name sf-$i \
    -drive file="$DISKS/sf-$i.qcow2",if=virtio,cache=none,discard=unmap,aio=native \
    -netdev tap,id=n0,ifname=tap$i,script=no,downscript=no \
    -device virtio-net-pci,netdev=n0,mac=52:54:00:00:01:1$i \
    -monitor unix:/run/sf-$i.mon,server,nowait \
    -serial file:"$DISKS/sf-$i.console.log" -display none &
  pids="$pids $!"
done

stop() {
  for n in $NODES; do echo system_powerdown | socat - UNIX-CONNECT:/run/sf-${n%%:*}.mon >/dev/null 2>&1 || true; done
  for p in $pids; do wait "$p" 2>/dev/null || true; done
  exit 0
}
trap stop TERM INT
for p in $pids; do wait "$p" || true; done
