#!/bin/sh
# Builds and starts the SPICE test server. Usage: run.sh [stop]
# SPICE_OPTIONS adds options to QEMU's -spice, e.g. SPICE_OPTIONS=image-compression=off
# QEMU_OPTIONS adds arguments to QEMU, e.g. QEMU_OPTIONS='-trace input_event_*' to log the input
# GUEST_POINTER=relative removes the USB tablet, as in a virtual machine without guest agent
#
# The guest reads the tablet as a relative mouse, so its pointer does not follow the Mac's one
# exactly. Trust the coordinates in the QEMU trace, not the picture.
set -eu
cd "$(dirname "$0")"
NAME=metalspice-test

docker rm -f "$NAME" >/dev/null 2>&1 || true
mkdir -p out
rm -f out/*.vv # Without them the tests that need the server are skipped.
[ "${1:-}" != stop ] || exit 0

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
