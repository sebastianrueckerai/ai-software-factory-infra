FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
      qemu-system-x86 qemu-utils iproute2 iptables dnsmasq-base socat procps \
    && rm -rf /var/lib/apt/lists/*
COPY nodes.sh /nodes.sh
ENTRYPOINT ["/nodes.sh"]
