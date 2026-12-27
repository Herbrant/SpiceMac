# Performance

Measured on an Apple M5 with macOS 27.3, Release build. Use these numbers to compare changes, not
machines.

## How to measure

```sh
cd Packages/SpiceMacKit
swift build -c release --product Benchmark
B=.build/out/Products/Release/Benchmark

$B record ../../TestServer/out/proxy.vv /tmp/session.rec 20 auto "wait 5;text ls -l"
$B synthesize /tmp/synthetic                     # sessions that the test servers do not have
$B replay /tmp/session.rec 5
$B hash /tmp/session.rec                         # changes if any batch draws another pixel
$B picture /tmp/session.rec /tmp/session.png
$B micro                                         # what a recording does not show
```

A recording holds the messages of the display channel, so a replay needs neither network nor
server. It also holds everything that was on the screen: never commit one. Those of `synthesize` are
always the same and hold nothing private. The two pictures that it writes are for
`Tests/Reference/build.sh`, which makes a recording for each codec.

To compare two versions:

```sh
scripts/benchmark.py main . /tmp/synthetic/*.rec /tmp/session.rec micro
```

A change for performance goes in only if its measure improves by 10% at least (or 8 MB) beyond the
noise, no other one loses more than 3%, and the pictures stay the same. What does not make it is
written below, with its numbers. Trust instructions, CPU time and memory even while the Mac is in use;
the other times only when it is quiet.

The renderer marks its work with signposts (subsystem `SpiceMac`: `decode`, `video frame`,
`commit`), the application its own (`pointer`, `presented`). To see them in Instruments:

```sh
xcrun xctrace record --template Blank --instrument os_signpost --output /tmp/session.trace \
    --launch -- $PWD/$B replay /tmp/session.rec
```

## Images

The two pictures of `synthesize`, 1920×1080, decoded by one CPU core, the best of 20 times. In brackets, the C
decoder of spice-common.

| | Photograph | Size | Desktop with text | Size |
|---|---|---|---|---|
| QUIC | 16.9 ms (17.2) | 3583 kB | 4.3 ms (5.0) | 742 kB |
| LZ | 0.9 ms | 6036 kB | 0.9 ms | 176 kB |
| GLZ | 0.9 ms | 5995 kB | 0.8 ms | 254 kB |
| LZ4 | 3.3 ms | 5862 kB | 1.3 ms | 351 kB |

Drawing it takes the GPU 0.32 ms.

## Sessions

| | CPU | GPU |
|---|---|---|
| Work in a terminal, about 270 images | 2.6–4.6 ms in all, longest batch 0.6 ms | 1.5 ms in all |
| H.264 video, 1280×720 (replay) | 1.5 ms per frame | 0.1 ms per frame |
| MJPEG video, 1280×720 (replay) | 0.65 ms per frame | 0.1 ms per frame |
| The application playing H.264, 1280×720 at 30 frames per second | 8% of a core | 4% |
| The application on a still desktop | below 0.1% of a core | none |

### Before the optimizations

Medians of `replay`. "Allocated" and "kept" are the memory for images and the part of it that the
server can still refer to; "idle" is the footprint after three seconds without messages. The first
five are synthetic, `work` is a Linux desktop with terminals at 1920×1080.

| | CPU | Instructions | GPU | Longest batch | Peak | Idle | Allocated | Kept |
|---|---|---|---|---|---|---|---|---|
| `copies`: 18000 small images | 19.4 ms | 426 M | 33 ms | 1.1 ms | 141 MB | 20 MB | 4 MB | 0 |
| `scroll`: 120 steps | 3.3 ms | 55 M | 28 ms | 0.3 ms | 176 MB | 27 MB | 12 MB | 0 |
| `offscreen`: 1200 copies of 64×64 | 6.9 ms | 1711 M | 103 ms | 0.8 ms | 428 MB | 87 MB | 64 MB | 0 |
| `text`: 3000 lines | 63.7 ms | 2132 M | 16 ms | 1.2 ms | 122 MB | 19 MB | 4 MB | 0 |
| `icons`: 6000 images, 750 to keep | 185 ms | 2679 M | 21 ms | 1.0 ms | 344 MB | 233 MB | 217 MB | 14 MB |
| `work` | 12.5 ms | 171 M | 4 ms | 1.2 ms | 164 MB | 48 MB | 33 MB | 16 MB |
| H.264 video, 219 frames | 75 ms | 508 M | 36 ms | 8.1 ms | 115 MB | 26 MB | 4 MB | 0 |

The first renderer of a process takes 6.1 ms, the next ones 0.4 ms. Splitting 32 MB into messages of
4 MB takes 33 ms.

### Optimizations

What each change gave, as measured by `scripts/benchmark.py`.

| | Session | Before | After |
|---|---|---|---|
| An arena for each lifetime of the images | `icons`, memory for images | 217 MB | 18 MB |
| | `icons`, peak | 344 MB | 144 MB |
| Only the part of a surface to copy is read back | `offscreen`, memory for images | 64 MB | 12 MB |
| | `offscreen`, instructions | 1682 M | 62 M |
| | `offscreen`, GPU | 111 ms | 8 ms |
| Unused memory is given back after two seconds, but 16 MB | `sizes`, idle | 42 MB | 29 MB |
| Everything but the last picture is freed when the session ends | `work`, after the end | 152 MB | 102 MB |
| | `icons`, after the end | 136 MB | 102 MB |
| A message is not copied at each piece that arrives | `micro`, 32 MB in messages of 4 MB | 33 ms | 0.5 ms |
| LZ and GLZ copy runs of pixels at once | Photograph in LZ | 4.5 ms | 1.2 ms |
| | Desktop in GLZ | 1.5 ms | 1.1 ms |
| | `icons`, CPU | 177 ms | 21 ms |
| The shaders are prepared once, while the connection opens | `micro`, first renderer of the application | 25–50 ms | 0.1 ms |
| | `micro`, next renderers | 0.45 ms | 0.10 ms |
| The text of the clipboard is converted with plain loops over its bytes | `micro`, 10 MB from the guest, main thread | 197 ms | 6.5 ms |
| | `micro`, 10 MB for Windows, main thread | 105 ms | 9 ms |
| | `micro`, 10 MB from Windows | 108 ms | 8 ms |
| The pointer is made again only when its look changes | Application with a video, 300 motions of the pointer per second: CPU | 7.4% of a core | 5.8% |
| | The same: energy | 14.3 mW | 10.7 mW |
| A covered window presents nothing | Application with a covered video: CPU | 5.2% of a core | 2.8% |
| | The same: footprint | 178 MB | 134 MB |
| Only the monitors that changed are presented | Application with two monitors, one still: CPU | 5.9% of a core | 4.1% |
| | The same: pictures presented for each batch | 2 | 1 |

`sizes` draws 60 images from 200×150 to 1600×900.

### After the optimizations

The same measures as before them, on the same day. The pictures are the same after every batch.

| | CPU | Instructions | GPU | Longest batch | Peak | Idle | Allocated | Kept |
|---|---|---|---|---|---|---|---|---|
| `copies` | 21.0 ms | 428 M | 32 ms | 1.2 ms | 141 MB | 20 MB | 4 MB | 0 |
| `scroll` | 2.2 ms | 55 M | 22 ms | 0.2 ms | 176 MB | 27 MB | 12 MB | 0 |
| `offscreen` | 2.7 ms | 59 M | 9 ms | 0.9 ms | 164 MB | 35 MB | 12 MB | 0 |
| `text` | 64.8 ms | 2132 M | 14 ms | 1.3 ms | 122 MB | 19 MB | 4 MB | 0 |
| `icons` | 22.1 ms | 647 M | 14 ms | 0.4 ms | 146 MB | 34 MB | 18 MB | 14 MB |
| `work` | 13.1 ms | 171 M | 3 ms | 1.3 ms | 160 MB | 44 MB | 33 MB | 16 MB |
| H.264 video | 80.9 ms | 508 M | 23 ms | 11.4 ms | 113 MB | 24 MB | 4 MB | 0 |

The Mac was in use: look at instructions and memory, and take small differences of the times for
noise. A session of work was already fast and draws at the same speed: it gains memory after its end
and a quicker start. The rest shows with many small images to keep, with surfaces off the screen, as on
Windows with the QXL driver, and with large contents of the clipboard.

## Decisions

- **Images are decoded by the CPU, not by compute shaders.** In QUIC and LZ each pixel depends on
  those before it, and the longest batch of a session takes a small part of a frame. Copying is what
  a GPU would do well, and with shared memory there is no copy.
- **The server chooses the compression.** Its default takes QUIC for photographs and GLZ for the
  rest, the smallest of each. On a local network LZ would save some CPU time, which is not worth a
  setting.
- **One thread for each channel.** Decoding images in parallel would shorten only the first picture
  of a large desktop.

## Tried and rejected

- **Keeping less than 16 MB of unused memory.** With 8 MB the first large image after a pause took
  3.6 ms instead of 1.7, to save 9 MB.
- **Decoding the images of a batch in parallel.** None of the 45 batches with images, in the
  recordings of the test servers, has more than one: there is nothing to do at the same time.
- **Copying more bytes at once in LZ4, or making the pixels opaque while they are decoded.** No gain
  that can be measured, with up to 13% more instructions: nine matches out of ten copy less than ten
  bytes, and `LZ4Decoder` already treats them well.
- **Drawing at the same time, on the GPU, what does not overlap.** With a barrier only before what
  touches an earlier drawing, `copies` goes from 29 to 5.4 ms of GPU and `icons` from 13 to 8, but
  `work` stays the same and `offscreen` takes 13% more instructions: each barrier costs the CPU about
  5000. It is on the local branch `perf/concurrent-gpu-rejected`.
- **Flushing the texture cache when a video ends.** The footprint is 15.7 MB without it and 15.9 with
  it: the frames are already gone.
- **A smaller cache of images.** The largest session kept 16 MB of the 128 allowed, so a lower limit
  saves nothing there, and no recording shows what it would cost.
- **A faster QUIC decoder.** The profile has no hot spot: all the time is in one loop, 2.7 ns for each
  sample, where each code starts where the one before it ends.
- **Two drawables instead of three for each window.** The footprint stays the same: 176 MB.
- **A thread for the display link.** From the commit of a batch to the screen a video takes 16 ms, and
  27 at the 95th percentile, on a display of 60 Hz: less than the two refreshes that would justify it.
- **Fewer copies of USB data.** 64 MB take 9 ms from the device to the guest and 4 ms the other way,
  about 6% of the time that a disk of 400 MB/s needs for them.
