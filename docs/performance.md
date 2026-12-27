# Performance

Measured on an Apple M5 with macOS 27.3, Release build. Use these numbers to compare changes, not
machines.

## How to measure

```sh
cd Packages/MetalSpiceKit
swift build -c release --product Benchmark
B=.build/out/Products/Release/Benchmark

$B record ../../TestServer/out/proxy.vv /tmp/session.rec 20 auto "wait 5;text ls -l"
$B replay /tmp/session.rec 5
$B picture /tmp/session.rec /tmp/session.png
```

A recording holds the messages of the display channel, so a replay needs neither network nor
server. It also holds everything that was on the screen: never commit one.

The renderer marks its work with signposts (subsystem `MetalSpice`: `decode`, `video frame`,
`commit`). To see them in Instruments:

```sh
xcrun xctrace record --template Blank --instrument os_signpost --output /tmp/session.trace \
    --launch -- $PWD/$B replay /tmp/session.rec
```

## Images

One picture of 1920×1080, decoded by one CPU core. In brackets, the C decoder of spice-common.

| | Photograph | Size | Desktop with text | Size |
|---|---|---|---|---|
| QUIC | 17.3 ms (19.8–20.6) | 1858 kB | 2.2 ms (3.6–3.7) | 371 kB |
| LZ | 4.2 ms | 5864 kB | 0.83 ms | 191 kB |
| GLZ | 4.2 ms | 5635 kB | 0.78 ms | 116 kB |
| LZ4 | 4.2 ms | 5939 kB | 1.06 ms | 272 kB |

Drawing it takes the GPU 0.32 ms.

## Sessions

| | CPU | GPU |
|---|---|---|
| Work in a terminal, about 270 images | 2.6–4.6 ms in all, longest batch 0.6 ms | 1.5 ms in all |
| H.264 video, 1280×720 (replay) | 1.5 ms per frame | 0.1 ms per frame |
| MJPEG video, 1280×720 (replay) | 0.65 ms per frame | 0.1 ms per frame |
| The application playing H.264, 1280×720 at 30 frames per second | 8% of a core | 4% |
| The application on a still desktop | below 0.1% of a core | none |

## Decisions

- **Images are decoded by the CPU, not by compute shaders.** In QUIC and LZ each pixel depends on
  those before it, and the longest batch of a session takes a small part of a frame. Copying is what
  a GPU would do well, and with shared memory there is no copy.
- **The server chooses the compression.** Its default takes QUIC for photographs and GLZ for the
  rest, the smallest of each. On a local network LZ would save some CPU time, which is not worth a
  setting.
- **One thread for each channel.** Decoding images in parallel would shorten only the first picture
  of a large desktop.
