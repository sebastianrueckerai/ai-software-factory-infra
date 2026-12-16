FROM debian:trixie-slim@sha256:ab3b3c8c5159eebfca4376430132d53c4d425f869c765ecbe47177a030da575d
RUN apt-get update && apt-get install -y --no-install-recommends \
      qemu-system-x86 qemu-utils iproute2 iptables dnsmasq-base socat procps \
    && rm -rf /var/lib/apt/lists/*
COPY nodes.sh /nodes.sh
ENTRYPOINT ["/nodes.sh"]
