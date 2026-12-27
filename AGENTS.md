# AGENTS.md

This file provides guidance to AI coding agents when working with code in this repository.

SpiceMac is a native SPICE client for macOS: the protocol is written in Swift, the display is
drawn with Metal, the interface is SwiftUI. Minimum system: macOS 26.

## Git

Run `git config core.hooksPath .githooks` once per clone.

- **Conventional Commits**, in English: `type(scope): description`, subject of 72 characters at most.
  - Types: `feat`, `fix`, `perf`, `refactor`, `test`, `docs`, `build`, `ci`, `chore`.
  - Scopes (optional): `protocol`, `transport`, `client`, `renderer`, `app`, `usb`, `testserver`.
  - Breaking change: `!` before the colon and a `BREAKING CHANGE:` footer.
- **Never add coding-agent attribution** to commits or pull requests: no `Co-Authored-By` for an
  agent, no "Generated with". The only author is the one in the git configuration.
- Small, coherent commits; each one builds and passes the tests.
- Do not push, tag or create remotes unless asked.
- No CI runs the tests: before each push run `swift test`, the build of the application and
  `scripts/check-localization.py` on the Mac. The only workflow is the one of the releases.

`.githooks/commit-msg` enforces the format and the attribution rule. Do not bypass it with
`--no-verify`.

## Releases

A tag `vX.Y.Z` starts `.github/workflows/release.yml`: it builds the application, publishes the disk
image on GitHub and updates the cask in `Herbrant/homebrew-tap`, with the secret `HOMEBREW_TAP_TOKEN`.

1. Write the section `## [X.Y.Z]` of `CHANGELOG.md`, for who uses the application: it becomes the notes
   of the release, which fails without it.
2. Commit, run the checks above, push `main`, then push the tag.

- The version is the one of the tag: `MARKETING_VERSION` in the project is only for local builds.
- `vX.Y.Z-rc.1` is a pre-release: same notes, and Homebrew is left alone.
- The workflow started by hand only builds. `scripts/package.sh X.Y.Z` does the same on the Mac.
- The cask is made from `packaging/spicemac.rb.in`: never edit the one in the tap.

## Commands

```sh
xcodebuild -downloadComponent MetalToolchain     # once: Xcode does not include it
xcodebuild -project SpiceMac.xcodeproj -scheme SpiceMac -derivedDataPath build/DerivedData build
scripts/check-localization.py                    # after a Debug build: missing or unused strings

cd Packages/SpiceMacKit
swift test                                       # everything
swift test --filter LZDecoderTests               # one suite
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 swift test --filter SpiceRendererTests

TestServer/run.sh                                # SPICE server in Docker, connection files in TestServer/out
TestServer/run.sh video ['spice:mjpeg']           # SPICE server that plays a video, out/video.vv
TestServer/run.sh desktop                        # guest with X11 and spice-vdagent, behind SSH too
TestServer/run.sh stop                           # all of them
scripts/usb-helper.sh start                      # USB helper for the Debug build, asks for the password
SPICEMAC_SNAPSHOT=/tmp/guest.png swift test --filter drawsTheGuest   # look at the picture
```

`ServerTests` needs the Docker server and is skipped without it. The guest waits a minute at its
boot menu (Enter skips it) and shows the desktop about 15 seconds later. Run it after any change to
transport, session or renderer. A SPICE server keeps one client: a test or an app that connects
disconnects the previous one.

`Benchmark` records and replays sessions: see `docs/performance.md`, and measure before and after a
change to decoders or renderer with `scripts/benchmark.py`. Recordings show what was on the screen: never commit them.

`Tests/Reference/build.sh` rebuilds the expected results of codecs and drawing operations with the
C code of spice-common. The flaws of that code are left out of the cases: see `drawings.c`.

## Architecture

`App/` is the SwiftUI application (main actor by default). Everything else is in the local package
`Packages/SpiceMacKit`, without external dependencies:

- `SpiceProtocol`: messages, capabilities, image decoders, `.vv` and `spice://` parsing. No UI, no
  Metal, no network.
- `SpiceTransport`: `SSHTunnel` runs `/usr/bin/ssh` and leads each port to a private local socket;
  `ByteStream` over Network.framework. `ConnectFramer` opens the proxy tunnel
  *below* TLS and sends the target unchanged: for Proxmox it is an access token, not a host name.
- `SpiceClient`: `ChannelLink` (handshake, acknowledgments), `SpiceSession` (one task per channel),
  `InputSender` (thread-safe, merges motions when the server is behind), `GuestAgent` (messages of
  spice-vdagent), `ClipboardSharing` (the policy: the guest hears of a copy on the Mac at once, but
  gets it only when it asks while its window is active).
- `SpiceUSB`: `USBDevice` is a device taken from macOS. `HostUSBDevice` does it with IOUSBHost and
  needs root, so it runs in the `USBHelper` tool; `RemoteUSBDevice` is the same device seen from the
  application, through XPC. No dependency on the other modules: the helper must stay small.
- `SpiceRenderer`: `DisplayRenderer` implements `DisplaySink`, `ImageStore` decodes and caches images,
  `VideoDecoder` wraps VideoToolbox, `Rasterizer` makes the coverage of lines, text and masks.
- `Benchmark`: command line tool, not part of the application.

Path of a picture: the display channel parses a message, the image is decoded straight into a shared
`MTLBuffer`, a compute kernel draws it on the surface, `flush` commits one command buffer for each
batch received, and `DisplayView` presents at the next refresh. The display link is paused when
nothing changed: an idle guest must cost no CPU and no GPU.

Path of a video: `VideoDecoder` turns each frame into NV12 textures without copies and `spice_video`
draws them on the surface. Frames are shown at once; `StreamReporter` tells the server how late they
are, so that it adapts the quality. A stream that cannot be decoded throws `UnplayableVideo`: the
server is told, and the session goes on.

USB: each redirection channel of the guest is a `USBPort`, open from the start because the password
of the connection can expire. It speaks usbredir with the guest and drives a `USBDevice`. The data of
the guest is interpreted there, in the application, and never by the helper. A connection to the helper
has one device: when it ends, for a crash too, macOS gets the device back. The tests use
`SimulatedUSBDevice`, a disk and a keyboard that the Linux guest really uses.

Monitors: a graphics card of the guest is a display channel with its own `DisplayRenderer`, and one
card can show several monitors on one surface. `SessionModel` gives them numbers, and each number
can have a window. The place of a monitor on the surface is not its place on the desktop, so mouse
positions are relative to the monitor and carry its number. `SessionModel` asks the guest for one
monitor for each window, of the size of the window.

Rules worth knowing:

- Data from the network is hostile. Parse with `ByteReader`, check sizes before allocating, throw
  `MalformedData`; a trap is a security bug. Decoders have tests with corrupted input.
- Surfaces are `r32Uint` textures holding `0xAARRGGBB`, because SPICE raster operations are bitwise;
  a `bgra8Unorm` view presents them. Every decoder outputs that format, rows top to bottom, opaque
  when the source has no alpha.
- Every raster operation is a ROP3 truth table of 8 bits. `spice_fill` and `spice_copy` are the fast
  paths, `spice_combine` does everything else.
- Images are decoded in the order of the stream even when nothing shows them: GLZ and the caches
  refer to earlier ones.
- The structures in `Pipelines.swift` must match those in `Shaders.metal`.
- On macOS a reset makes a USB device disappear for a moment, and aborting one transfer aborts all
  those of the endpoint. `USBPort` hides both from the guest.
- Never close a display channel before its first message: the SPICE server crashes, and the virtual
  machine with it. `ChannelLink.close` takes care of it.
- What cannot be drawn is reported with `RendererEvent.unsupported`, never drawn wrong.
- The LZ fixtures come from the C encoder of spice-common. Use the reference implementation for new
  codecs too, and list ported files in `THIRD_PARTY_NOTICES.md`.

## App conventions

- Standard SwiftUI controls first, so that the look follows the system. Glass only for what floats
  over the guest.
- User-facing text is English in the code and translated to Italian in `Localizable.xcstrings`.
- Errors shown to the user go through `ErrorText`: what happened, then what to do.
- `Info.plist` holds only what the build settings cannot express.
- Never test with the general pasteboard: it is the one of who runs the tests. Start the app with
  `-sharesClipboard NO`.
- `.vv` files contain credentials: never commit or log them.
