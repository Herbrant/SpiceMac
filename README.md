<p align="center">
  <img src="docs/icon.png" width="128" alt="SpiceMac icon">
</p>

# SpiceMac

A native SPICE client for macOS: see and control the virtual machines of Proxmox VE, libvirt and
QEMU. The protocol is written in Swift, the display is drawn by the GPU with Metal, and nothing is
bundled: no GTK, GLib or GStreamer.

> SpiceMac is in early development.

## Install

You need a Mac with Apple silicon and macOS 26 or later. With [Homebrew](https://brew.sh):

```sh
brew install --cask herbrant/tap/spicemac
```

Or download the disk image from the [releases](https://github.com/Herbrant/SpiceMac/releases) and drag
SpiceMac to Applications. The application is not notarized by Apple, so macOS refuses to open it the
first time: allow it in System Settings > Privacy & Security, with Open Anyway. Homebrew does this for
you, by removing the quarantine attribute.

## What works

- Connections over TCP and TLS, with a private certificate authority and subject.
- `.vv` files from Proxmox VE (through its proxy) and `spice://` links, which ask for a confirmation.
- Display, keyboard, mouse (absolute and captured) and guest pointer.
- All the image formats of SPICE (QUIC, LZ, GLZ, LZ4, JPEG) and MJPEG, H.264 and HEVC video, decoded
  by the hardware when it can.
- Clipboard shared with the guest: text and images.
- Guest resolution that follows the window, also at full Retina resolution, and a window for each
  monitor of the guest.
- USB devices of the Mac in the virtual machine, with a helper to build from source: see
  [USB devices](#usb-devices).
- SSH tunnels, with your keys and your `~/.ssh/config`, for the servers that listen only locally.
- A library of servers, with the passwords in the keychain. English and Italian.

## What is missing

- Audio, and the USB devices that carry audio or video.
- VP8 and VP9 video: macOS has no decoder for them, so the server uses another codec.

## In the virtual machine

Clipboard, resolution and monitors need the SPICE agent in the guest: `spice-vdagent` on Linux, the
[SPICE guest tools](https://www.spice-space.org/download.html) on Windows.

- On Linux the desktop environment applies the resolution: GNOME and KDE do, bare window managers
  do not.
- To use several monitors, give the virtual machine more than one: `heads='2'` in the video device
  of libvirt, "SPICE dual monitor" in the display settings of Proxmox VE. Then choose them in the
  menu Virtual Machine > Displays.
- The guest knows that you copied something on the Mac, and gets it when it asks for it, normally to
  paste it. It can do so only while its window is active, but then nothing forces it to wait for you
  to paste: with a guest that you do not trust, turn the clipboard off in the settings. What is copied
  in the guest comes to the Mac at once.

## USB devices

A virtual machine can use the USB devices of your Mac: disks, security keys, serial adapters,
printers. Choose them with the USB button of the window, or in the menu Virtual Machine > USB
Devices. The Mac cannot use a device while the virtual machine has it, and gets it back when you
disconnect it, close the window or quit.

- The virtual machine needs a USB redirection device for each device to use at the same time:
  "USB Redirection" in virt-manager, a USB device of type "Spice Port" in Proxmox VE.
- The volumes of a disk are unmounted first. If a file is open, the disk stays with the Mac.
- Webcams, microphones and headsets do not work: their traffic cannot wait for the network.

macOS lets only root take a device from its drivers, so a small helper does it. It accepts only
SpiceMac, for the user in front of the Mac, and does nothing but move data to and from the device.
There is no installer yet: the helper is built from source, with [what the build needs](#build). Start
it from Terminal, in a copy of this repository:

```sh
scripts/usb-helper.sh start /Applications/SpiceMac.app    # asks for the administrator password
scripts/usb-helper.sh stop                                # removes it
```

Without a path it serves the application that you have just built. It serves only that copy, so start it
again after an update or another build. It is gone when the Mac restarts.

> This has been tested with simulated devices only. Taking real ones from macOS has not been tried yet:
> start with a device that holds nothing important.

## Build

You need macOS 26 or later and Xcode 27 with the Metal toolchain
(`xcodebuild -downloadComponent MetalToolchain`). Open `SpiceMac.xcodeproj` and run, or:

```sh
xcodebuild -project SpiceMac.xcodeproj -scheme SpiceMac -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Debug/SpiceMac.app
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
