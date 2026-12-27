# check=skip=FromPlatformFlagConstDisallowed
# The test server with another guest: Alpine Linux with X11 and spice-vdagent, to try the clipboard,
# the resolution that follows the window and several monitors.
FROM --platform=linux/amd64 alpine:3.25 AS guest
RUN apk add --no-cache alpine-base linux-virt mkinitfs eudev dbus \
        xorg-server xf86-video-qxl xf86-input-libinput xinit xrandr xsetroot xclip xdotool xterm font-misc-misc openbox \
        mesa-dri-gallium spice-vdagent spice-vdagent-openrc e2fsprogs usbutils evtest
COPY setup.sh session.sh monitors.sh xorg.conf /
RUN sh /setup.sh

FROM metalspice-test
RUN apt-get update && apt-get install -y --no-install-recommends openssh-server && rm -rf /var/lib/apt/lists/*
COPY --from=guest /guest.img /guest-vmlinuz /guest-initramfs /
COPY entrypoint.sh /entrypoint.sh
