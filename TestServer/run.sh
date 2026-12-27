#!/bin/sh
# Builds and starts the SPICE test server. Usage: run.sh [stop]
# SPICE_OPTIONS adds options to QEMU's -spice, e.g. SPICE_OPTIONS=image-compression=off
set -eu
cd "$(dirname "$0")"
NAME=metalspice-test

docker rm -f "$NAME" >/dev/null 2>&1 || true
[ "${1:-}" != stop ] || exit 0

mkdir -p out
rm -f out/*.vv
docker build -q -t "$NAME" . >/dev/null
# Loopback only: the password is public.
docker run -d --rm --name "$NAME" -v "$PWD/out:/out" -e "SPICE_OPTIONS=${SPICE_OPTIONS:-}" \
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
