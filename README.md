# MetalSpice

A native SPICE client for macOS: see and control the virtual machines of Proxmox VE, libvirt and
QEMU. The protocol is written in Swift, the display is drawn by the GPU with Metal, and nothing is
bundled: no GTK, GLib or GStreamer.

> MetalSpice is in early development.

## What works

- Connections over TCP and TLS, with a private certificate authority and subject.
- `.vv` files from Proxmox VE (through its proxy) and `spice://` links.
- Display, keyboard, mouse (absolute and captured) and guest pointer.
- All the image formats of SPICE (QUIC, LZ, GLZ, LZ4, JPEG) and MJPEG, H.264 and HEVC video, decoded
  by the hardware when it can.
- Clipboard shared with the guest: text and images.
- Guest resolution that follows the window, also at full Retina resolution, and a window for each
  monitor of the guest.
- SSH tunnels, with your keys and your `~/.ssh/config`, for the servers that listen only locally.
- A library of servers, with the passwords in the keychain. English and Italian.

## What is missing

- USB redirection, audio.
- VP8 and VP9 video: macOS has no decoder for them, so the server uses another codec.

## In the virtual machine

Clipboard, resolution and monitors need the SPICE agent in the guest: `spice-vdagent` on Linux, the
[SPICE guest tools](https://www.spice-space.org/download.html) on Windows.

- On Linux the desktop environment applies the resolution: GNOME and KDE do, bare window managers
  do not.
- To use several monitors, give the virtual machine more than one: `heads='2'` in the video device
  of libvirt, "SPICE dual monitor" in the display settings of Proxmox VE. Then choose them in the
  menu Virtual Machine > Displays.
- The guest knows that you copied something on the Mac, but gets it only when it pastes. What is
  copied in the guest comes to the Mac at once. Settings can turn this off.

## Build

You need macOS 26 or later and Xcode 27 with the Metal toolchain
(`xcodebuild -downloadComponent MetalToolchain`). Open `MetalSpice.xcodeproj` and run, or:

```sh
xcodebuild -project MetalSpice.xcodeproj -scheme MetalSpice -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Debug/MetalSpice.app
```

`TestServer/run.sh` starts a small virtual machine in Docker to try it on. Open one of the files it
writes in `TestServer/out`. `TestServer/run.sh video` starts a server that only plays a video,
`TestServer/run.sh desktop` a virtual machine with the SPICE agent.

[docs/performance.md](docs/performance.md) tells how fast it is and how to measure it.

## Keys

- <kbd>⌘</kbd> is the Windows key in the guest; Settings can make it Ctrl.
- When the guest has only a relative mouse, a click captures the pointer and <kbd>⌃</kbd><kbd>⌥</kbd>
  releases it. Install `spice-vdagent` in the guest to avoid the capture.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
