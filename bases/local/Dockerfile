FROM debian:trixie-slim@sha256:ab3b3c8c5159eebfca4376430132d53c4d425f869c765ecbe47177a030da575d
# Debian's packages come from snapshot.debian.org at DEBIAN_SNAPSHOT, so a rebuild installs the same versions.
ARG DEBIAN_SNAPSHOT=20261122T000000Z
RUN printf '%s\n' 'Acquire::Retries "8";' 'Acquire::Check-Valid-Until "false";' > /etc/apt/apt.conf.d/80snapshot \
    && rm /etc/apt/sources.list.d/debian.sources \
    && printf '%s\n' "deb http://snapshot.debian.org/archive/debian/${DEBIAN_SNAPSHOT} trixie main" \
         "deb http://snapshot.debian.org/archive/debian/${DEBIAN_SNAPSHOT} trixie-updates main" \
         "deb http://snapshot.debian.org/archive/debian-security/${DEBIAN_SNAPSHOT} trixie-security main" > /etc/apt/sources.list \
    && apt-get update && apt-get install -y --no-install-recommends \
      qemu-system-x86 qemu-utils iproute2 iptables dnsmasq-base socat procps \
      python3 xorriso ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY nodes.sh /nodes.sh
COPY build-machines.py /build-machines.py
ENTRYPOINT ["/nodes.sh"]
