# QEMU with SPICE, a small graphical guest and a Proxmox-like CONNECT proxy.
FROM debian:trixie-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        curl openssl python3 qemu-system-modules-spice qemu-system-x86 \
    && rm -rf /var/lib/apt/lists/*

# The site has no HTTPS: the pinned checksum is what makes the download trustworthy.
ARG GUEST_URL=http://tinycorelinux.net/16.x/x86/release/TinyCore-16.2.iso
ARG GUEST_SHA256=f26ca71a1bb8534ebad65a5df844d6adc4aba7252910186bef8623d86855db08
RUN curl -fsSL -o /guest.iso "$GUEST_URL" \
    && echo "$GUEST_SHA256  /guest.iso" | sha256sum -c -

COPY entrypoint.sh proxy.py /
ENTRYPOINT ["/entrypoint.sh"]
