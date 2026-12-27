#!/bin/sh
# Starts QEMU and an SSH server, and writes the connection files to /out.
set -eu

# SPICE listens on 5940, and with TLS on 5943 for who comes through SSH only.
mkdir -p /pki /run/sshd /root/.ssh
SUBJECT='O=MetalSpice Test,CN=desktop.metalspice.test'
openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj '/O=MetalSpice Test/CN=desktop.metalspice.test' \
    -keyout /pki/server-key.pem -out /pki/server-cert.pem 2>/dev/null
cp /pki/server-cert.pem /pki/ca-cert.pem

echo "$SSH_KEY" > /root/.ssh/authorized_keys
chmod -R go= /root/.ssh
/usr/sbin/sshd
printf '[127.0.0.1]:5942 %s\n' "$(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)" > /out/ssh/known_hosts

vv() { printf '[virt-viewer]\ntype=spice\ntitle=%s\npassword=metalspice\nhost=127.0.0.1\n' "$1"; }
{ vv desktop; echo port=5940; } > /out/desktop.vv
{ vv desktop-tls; printf 'tls-port=5943\nca=%s\nhost-subject=%s\n' \
    "$(awk '{ printf "%s\\n", $0 }' /pki/ca-cert.pem)" "$SUBJECT"; } > /out/desktop-tls.vv
chmod 644 /out/desktop*.vv /out/ssh/known_hosts

# QEMU_OPTIONS and GUEST_VIDEO are lists. The second serial port takes the commands of the tests.
# shellcheck disable=SC2086
exec qemu-system-x86_64 \
    -machine q35 -accel tcg,thread=multi -smp 2 -m 768 -name metalspice-desktop \
    -kernel /guest-vmlinuz -initrd /guest-initramfs \
    -append 'root=/dev/vda rootfstype=ext4 modules=virtio_pci,virtio_blk,ext4 console=ttyS0 quiet' \
    -drive file=/guest.img,format=raw,if=virtio,snapshot=on -display none -monitor none -nic none \
    ${GUEST_VIDEO:--device qxl-vga,vgamem_mb=64,ram_size_mb=128,vram_size_mb=128,max_outputs=4} \
    -device qemu-xhci -device usb-tablet -device virtio-serial-pci \
    -chardev spicevmc,id=agent,name=vdagent \
    -device virtserialport,chardev=agent,name=com.redhat.spice.0 \
    -chardev spicevmc,id=usb0,name=usbredir -device usb-redir,chardev=usb0 \
    -chardev spicevmc,id=usb1,name=usbredir -device usb-redir,chardev=usb1 \
    -serial stdio -serial tcp:0.0.0.0:5941,server=on,wait=off \
    -object secret,id=ticket,data=metalspice ${QEMU_OPTIONS:-} \
    -spice port=5940,tls-port=5943,addr=0.0.0.0,x509-dir=/pki,password-secret=ticket
