#!/bin/sh
# Builds and starts the SPICE test servers. Usage: run.sh [desktop | video [codecs] | stop]
#
# Without arguments, a virtual machine in QEMU:
# SPICE_OPTIONS adds options to QEMU's -spice, e.g. SPICE_OPTIONS=image-compression=off
# QEMU_OPTIONS adds arguments to QEMU, e.g. QEMU_OPTIONS='-trace input_event_*' to log the input
# GUEST_POINTER=relative removes the USB tablet, as in a virtual machine without guest agent
#
# The guest reads the tablet as a relative mouse, so its pointer does not follow the Mac's one
# exactly. Trust the coordinates in the QEMU trace, not the picture.
#
# With `desktop`, a virtual machine with X11, spice-vdagent and two USB redirection devices, also
# behind an SSH server. It takes commands on port 5941, one per line, and ends each answer with a line
# that holds only a dot:
#     printf 'xrandr\n' | nc -w 5 127.0.0.1 5941
#
# With `video`, a server that draws a video and sends it with the first of the codecs that the
# client can play, e.g. run.sh video spice:mjpeg. The first build takes some minutes.
set -eu
cd "$(dirname "$0")"
NAME=metalspice-test
VIDEO=metalspice-video
DESKTOP=metalspice-desktop

mkdir -p out
case "${1:-}" in
stop)
    docker rm -f "$NAME" "$VIDEO" "$DESKTOP" >/dev/null 2>&1 || true
    rm -rf out/ssh out/*.vv # Without them the tests that need the servers are skipped.
    exit 0 ;;
desktop)
    docker rm -f "$DESKTOP" >/dev/null 2>&1 || true
    rm -rf out/ssh out/desktop*.vv
    mkdir -m 700 out/ssh
    ssh-keygen -q -t ed25519 -N '' -C 'MetalSpice test' -f out/ssh/key
    docker build -q -t "$NAME" . >/dev/null
    docker build -q -t "$DESKTOP" desktop >/dev/null
    docker run -d --rm --name "$DESKTOP" -v "$PWD/out:/out" -e "SSH_KEY=$(cat out/ssh/key.pub)" \
        -e "QEMU_OPTIONS=${QEMU_OPTIONS:-}" -e "G_MESSAGES_DEBUG=${G_MESSAGES_DEBUG:-}" -e "GUEST_VIDEO=${GUEST_VIDEO:-}" \
        -p 127.0.0.1:5940:5940 -p 127.0.0.1:5941:5941 -p 127.0.0.1:5942:22 "$DESKTOP" >/dev/null
    for _ in $(seq 90); do
        if docker logs "$DESKTOP" 2>&1 | grep -q 'desktop ready'; then
            ls out/desktop*.vv
            exit 0
        fi
        sleep 1
    done
    docker logs "$DESKTOP" 2>&1 | tail -20
    echo 'The desktop did not start.' >&2
    exit 1 ;;
video)
    docker rm -f "$VIDEO" >/dev/null 2>&1 || true
    docker build -q -t "$VIDEO" video >/dev/null
    docker run -d --rm --name "$VIDEO" -e G_MESSAGES_DEBUG=Spice -p 127.0.0.1:5932:5912 \
        "$VIDEO" "${2:-gstreamer:h264;spice:mjpeg}" >/dev/null
    printf '[virt-viewer]\ntype=spice\ntitle=video\nhost=127.0.0.1\nport=5932\n' > out/video.vv
    for _ in $(seq 50); do
        if docker logs "$VIDEO" 2>&1 | grep -q listening; then
            ls out/video.vv
            exit 0
        fi
        sleep 0.2
    done
    echo 'The video server did not start.' >&2
    exit 1 ;;
esac

docker rm -f "$NAME" >/dev/null 2>&1 || true
rm -f out/plain.vv out/tls*.vv out/proxy.vv

docker build -q -t "$NAME" . >/dev/null
# Loopback only: the password is public.
docker run -d --rm --name "$NAME" -v "$PWD/out:/out" -e "SPICE_OPTIONS=${SPICE_OPTIONS:-}" \
    -e "GUEST_POINTER=${GUEST_POINTER:-absolute}" -e "QEMU_OPTIONS=${QEMU_OPTIONS:-}" \
    -p 127.0.0.1:5930:5930 -p 127.0.0.1:5931:5931 -p 127.0.0.1:3128:3128 "$NAME" >/dev/null

for _ in $(seq 50); do
    if [ -f out/proxy.vv ] && docker logs "$NAME" 2>&1 | grep -q 'SPICE test server'; then
        docker logs "$NAME" 2>&1
        ls out/*.vv
        exit 0
    fi
    sleep 0.2
done
docker logs "$NAME" 2>&1 || true
echo 'The test server did not start.' >&2
exit 1
