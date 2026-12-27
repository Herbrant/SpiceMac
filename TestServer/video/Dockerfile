# A SPICE server without a virtual machine, which draws a video: see video.c.
FROM debian:trixie-slim AS build

RUN sed -i 's/^Types: deb$/Types: deb deb-src/' /etc/apt/sources.list.d/debian.sources \
    && apt-get update \
    && apt-get install -y --no-install-recommends build-essential \
    && apt-get build-dep -y --no-install-recommends spice
WORKDIR /src
RUN apt-get source spice && mv spice-*/ spice
COPY video.c /src/spice/server/tests/
# The tests of the SPICE server have what is missing in its library: a fake display device.
RUN cd spice \
    && meson setup build -Dgstreamer=1.0 -Dmanual=false -Dsmartcard=disabled -Dopus=disabled \
        --default-library=static \
    && ninja -C build server/libspice-server.a \
    && cd server/tests \
    && flags="-I/src/spice/build -I/src/spice -I/src/spice/server -I/src/spice/subprojects/spice-common \
        $(pkg-config --cflags spice-protocol glib-2.0 pixman-1)" \
    && gcc -O2 -w -c $flags video.c basic-event-loop.c && g++ -O2 -w -Wno-narrowing -c $flags test-display-base.cpp \
    && g++ -o /video video.o basic-event-loop.o test-display-base.o \
        $(find /src/spice/build -name '*.a' | sed 'p') -Wl,--as-needed \
        $(pkg-config --libs glib-2.0 gio-2.0 gobject-2.0 pixman-1 openssl gstreamer-1.0 gstreamer-base-1.0 \
            gstreamer-app-1.0 gstreamer-video-1.0 orc-0.4 liblz4 zlib) -lsasl2 -ljpeg -lm

FROM debian:trixie-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        gstreamer1.0-libav gstreamer1.0-plugins-base gstreamer1.0-plugins-good gstreamer1.0-plugins-ugly \
        libsasl2-2 libjpeg62-turbo liblz4-1 libpixman-1-0 \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /video /
ENTRYPOINT ["sh", "-c", "trap exit TERM; while :; do /video \"$0\" & wait; done"]
