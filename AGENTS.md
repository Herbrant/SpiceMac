# AGENTS.md

This file provides guidance to AI coding agents when working with code in this repository.

MetalSpice is a native SPICE client for macOS: the protocol is written in Swift, the display is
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

`.githooks/commit-msg` enforces the format and the attribution rule. Do not bypass it with
`--no-verify`.

## Commands

```sh
xcodebuild -downloadComponent MetalToolchain     # once: Xcode does not include it
xcodebuild -project MetalSpice.xcodeproj -scheme MetalSpice -derivedDataPath build/DerivedData build
scripts/check-localization.py                    # after a Debug build: missing or unused strings

cd Packages/MetalSpiceKit
swift test                                       # everything
swift test --filter LZDecoderTests               # one suite
MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 swift test --filter SpiceRendererTests

TestServer/run.sh                                # SPICE server in Docker, connection files in TestServer/out
TestServer/run.sh stop
METALSPICE_SNAPSHOT=/tmp/guest.png swift test --filter drawsTheGuest   # look at the picture
```

`ServerTests` needs the Docker server and is skipped without it. The guest waits a minute at its
boot menu (Enter skips it) and shows the desktop about 15 seconds later. Run it after any change to
transport, session or renderer. A SPICE server keeps one client: a test or an app that connects
disconnects the previous one.

## Architecture

`App/` is the SwiftUI application (main actor by default). Everything else is in the local package
`Packages/MetalSpiceKit`, without external dependencies:

- `SpiceProtocol`: messages, capabilities, image decoders, `.vv` and `spice://` parsing. No UI, no
  Metal, no network.
- `SpiceTransport`: `ByteStream` over Network.framework. `ConnectFramer` opens the proxy tunnel
  *below* TLS and sends the target unchanged: for Proxmox it is an access token, not a host name.
- `SpiceClient`: `ChannelLink` (handshake, acknowledgments), `SpiceSession` (one task per channel),
  `InputSender` (thread-safe, merges motions when the server is behind).
- `SpiceRenderer`: `DisplayRenderer` implements `DisplaySink`.

Path of a picture: the display channel parses a message, the image is decoded straight into a shared
`MTLBuffer`, a compute kernel draws it on the surface, `flush` commits one command buffer for each
batch received, and `DisplayView` presents at the next refresh. The display link is paused when
nothing changed: an idle guest must cost no CPU and no GPU.

Rules worth knowing:

- Data from the network is hostile. Parse with `ByteReader`, check sizes before allocating, throw
  `MalformedData`; a trap is a security bug. Decoders have tests with corrupted input.
- Surfaces are `r32Uint` textures holding `0xAARRGGBB`, because SPICE raster operations are bitwise;
  a `bgra8Unorm` view presents them. Every decoder outputs that format, rows top to bottom, opaque
  when the source has no alpha.
- The structures in `Pipelines.swift` must match those in `Shaders.metal`.
- What cannot be drawn is reported with `RendererEvent.unsupported`, never drawn wrong.
- The LZ fixtures come from the C encoder of spice-common. Use the reference implementation for new
  codecs too, and list ported files in `THIRD_PARTY_NOTICES.md`.

## App conventions

- Standard SwiftUI controls first, so that the look follows the system. Glass only for what floats
  over the guest.
- User-facing text is English in the code and translated to Italian in `Localizable.xcstrings`.
- Errors shown to the user go through `ErrorText`: what happened, then what to do.
- `Info.plist` holds only what the build settings cannot express.
- `.vv` files contain credentials: never commit or log them.
