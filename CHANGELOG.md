# Changelog

What changes for who uses SpiceMac. The section of a version becomes the notes of its release on
GitHub. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the versions
follow [Semantic Versioning](https://semver.org/).

## [0.1.0] - 2026-12-27

The first release, for Macs with Apple silicon and macOS 26 or later.

### Added

- Connections over TCP and TLS, with a private certificate authority and subject.
- `.vv` files from Proxmox VE (through its proxy) and `spice://` links, which ask for a confirmation.
- Display, keyboard, mouse (absolute and captured) and guest pointer.
- All the image formats of SPICE (QUIC, LZ, GLZ, LZ4, JPEG) and MJPEG, H.264 and HEVC video, decoded
  by the hardware when it can.
- Clipboard shared with the guest: text and images.
- Guest resolution that follows the window, also at full Retina resolution, and a window for each
  monitor of the guest.
- SSH tunnels, with your keys and your `~/.ssh/config`, for the servers that listen only locally.
- A library of servers, with the passwords in the keychain. English and Italian.

### Known limits

- No audio.
- No VP8 and VP9 video: macOS has no decoder for them, so the server uses another codec.
- USB devices need a helper that is not in this package and is built from source: see
  [USB devices](https://github.com/Herbrant/SpiceMac#usb-devices).
- The application is not notarized by Apple: see
  [Install](https://github.com/Herbrant/SpiceMac#install).

[0.1.0]: https://github.com/Herbrant/SpiceMac/releases/tag/v0.1.0
