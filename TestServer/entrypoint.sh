#!/bin/sh
# Starts QEMU and the proxy, and writes the matching .vv files to /out.
set -eu

PASSWORD=${SPICE_PASSWORD:-metalspice}
SUBJECT_ORG='MetalSpice Test'
SUBJECT_CN='spice.metalspice.test'
PKI=/pki

mkdir -p "$PKI" /out
cd "$PKI"
make_ca() { # name, common name
    openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/O=$SUBJECT_ORG/CN=$2" \
        -keyout "$1-key.pem" -out "$1-cert.pem" 2>/dev/null
}
make_ca ca 'Test CA'
make_ca wrong-ca 'Unrelated CA'
openssl req -newkey rsa:2048 -nodes -subj "/O=$SUBJECT_ORG/CN=$SUBJECT_CN" \
    -keyout server-key.pem -out server.csr 2>/dev/null
openssl x509 -req -in server.csr -CA ca-cert.pem -CAkey ca-key.pem -CAcreateserial \
    -days 365 -out server-cert.pem 2>/dev/null

# Same shape as the tokens of Proxmox VE: not a DNS name, with colons and base64 characters.
TOKEN="pvespiceproxy:$(date +%s | xargs printf '%X'):100:test::$(openssl rand -base64 48 | tr -d '\n')"
export TOKEN

one_line() { awk '{ printf "%s\\n", $0 }' "$1"; }
vv() { # file, ca file, then extra lines on stdin
    {
        printf '[virt-viewer]\ntype=spice\ntitle=%s\npassword=%s\n' "$1" "$PASSWORD"
        [ -z "$2" ] || printf 'ca=%s\nhost-subject=O=%s,CN=%s\n' \
            "$(one_line "$2")" "$SUBJECT_ORG" "$SUBJECT_CN"
        cat
    } > "/out/$1.vv"
}
printf 'host=127.0.0.1\nport=5930\n' | vv plain ''
printf 'host=127.0.0.1\ntls-port=5931\n' | vv tls ca-cert.pem
printf 'host=127.0.0.1\ntls-port=5931\n' | vv tls-wrong-ca wrong-ca-cert.pem
printf 'host=%s\ntls-port=61000\nproxy=http://127.0.0.1:3128\ndelete-this-file=0\n' "$TOKEN" \
    | vv proxy ca-cert.pem
chmod 644 /out/*.vv

python3 /proxy.py &

# Without a tablet the guest has only a relative mouse, like a Proxmox VM without spice-vdagent.
TABLET='-usb -device usb-tablet'
[ "${GUEST_POINTER:-absolute}" = absolute ] || TABLET=

echo "SPICE test server: plain 5930, TLS 5931, proxy 3128"
# TABLET and QEMU_OPTIONS are lists.
# shellcheck disable=SC2086
exec qemu-system-x86_64 \
    -machine pc -accel tcg,thread=multi -m 512 -name metalspice-test \
    -cdrom /guest.iso -boot d -display none -monitor none -serial none \
    -vga qxl $TABLET -nic none \
    -object "secret,id=ticket,data=$PASSWORD" \
    ${QEMU_OPTIONS:-} \
    -spice "port=5930,tls-port=5931,addr=0.0.0.0,x509-dir=$PKI,password-secret=ticket${SPICE_OPTIONS:+,$SPICE_OPTIONS}"
