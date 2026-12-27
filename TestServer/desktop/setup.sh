#!/bin/sh
# Turns the packages installed in the container into a disk image that boots.
set -eu
sed -i 's/^#\?ttyS0.*//; s/^tty[1-6].*//' /etc/inittab
cat >> /etc/inittab <<'I'
::respawn:/bin/sh -c 'HOME=/root exec xinit /session.sh -- /usr/bin/X :0 vt7 -nolisten tcp > /var/log/x.log 2>&1'
I
chmod +x /session.sh /monitors.sh
mkdir -p /etc/X11/xorg.conf.d
mv /xorg.conf /etc/X11/xorg.conf.d/10-test.conf
printf 'qxl\nvirtio-gpu\nvirtio_console\nuinput\nusbhid\nxhci_pci\nuhci_hcd\nusb_storage\nsd_mod\n' >> /etc/modules
printf 'guest\n' > /etc/hostname
for service in devfs dmesg udev udev-trigger; do rc-update add $service sysinit; done
for service in modules hostname sysctl bootmisc syslog; do rc-update add $service boot; done
for service in dbus spice-vdagentd; do rc-update add $service default; done
printf 'features="base ext4 virtio"\n' > /etc/mkinitfs/mkinitfs.conf
# The agent tells what it does in /var/log/messages.
echo 'SPICE_VDAGENTD_OPTS="-d -d"' >> /etc/conf.d/spice-vdagentd
kernel=$(ls /lib/modules)
mkinitfs -o /guest-initramfs "$kernel"
cp /boot/vmlinuz-virt /guest-vmlinuz
mkdir /tree
tar cf - -C / bin etc home lib media opt root run sbin srv usr var session.sh monitors.sh | tar xf - -C /tree
mkdir -p /tree/dev /tree/proc /tree/sys /tree/tmp /tree/mnt
chmod 1777 /tree/tmp
printf '/dev/vda / ext4 rw,noatime 0 0\n' > /tree/etc/fstab
mke2fs -q -t ext4 -d /tree /guest.img 1200M
rm -rf /tree
