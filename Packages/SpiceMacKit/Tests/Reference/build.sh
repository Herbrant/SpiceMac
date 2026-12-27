#!/bin/sh
# Writes the fixtures of the tests again, with the code of the SPICE project.
#
# usage: build.sh spice-0.15.2 spice-protocol [pixels.bgra]
#
# The first directory is the source of the SPICE server (with the generated files, as in the release
# archive), the second one has the headers `spice/*.h`. It needs glib, pixman and lz4 from Homebrew.
# With a picture of 1920x1080 pixels, it writes instead a recording of it for each codec, for
# `Benchmark replay`, and measures the reference QUIC decoder.
set -eu
server=$(cd "$1" && pwd)
protocol=$(cd "$2" && pwd)
[ $# -lt 3 ] || picture=$(cd "$(dirname "$3")" && pwd)/$(basename "$3")
cd "$(dirname "$0")"
fixtures=$(cd .. && pwd)
common=$server/subprojects/spice-common
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT

echo '#define HAVE_LZ4_COMPRESS_FAST_CONTINUE 1' > "$build/config.h"
compile() {
    output=$1
    shift
    clang -O2 -w -o "$build/$output" "$@" -I"$build" -I"$server/server" -I"$common" -I"$common/common" \
        -I"$protocol" $(pkg-config --cflags --libs glib-2.0 liblz4 pixman-1) -lz
}
sources() { for name in "$@"; do echo "$common/common/$name.c"; done; }

compile codecs codecs.c "$server/server/glz-encoder.c" "$server/server/glz-encoder-dict.c" \
    $(sources quic log backtrace lz mem)
if [ $# -ge 3 ]; then
    "$build/codecs" bench "$picture"
    exit
fi
"$build/codecs" "$fixtures/SpiceProtocolTests/Fixtures"

compile drawings drawings.c $(sources sw_canvas pixman_utils lines region rop3 quic lz log backtrace mem \
    canvas_utils generated_client_demarshallers)
"$build/drawings" "$fixtures/SpiceRendererTests/Fixtures/drawings.gz"
