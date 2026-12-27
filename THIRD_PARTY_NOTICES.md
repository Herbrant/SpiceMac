# Third-party notices

MetalSpice is licensed under the GNU General Public License, version 3 or later (see `LICENSE`).
It includes code and definitions derived from the projects below.

## spice-common

<https://gitlab.freedesktop.org/spice/spice-common>, Copyright (C) 2009 Red Hat, Inc. and/or its
affiliates, GNU Lesser General Public License 2.1 or later.

- `LZDecoder.swift` is a Swift port of `common/lz.c` and `common/lz_decompress_tmpl.c`.
- `QUICDecoder.swift` is a Swift port of `common/quic.c`, `common/quic_tmpl.c` and
  `common/quic_family_tmpl.c`. QUIC is based on SFALIC by Roman Starosolski.
- The curves in `Drawing.swift` follow `common/canvas_base.c`.
- The message layouts follow `spice.proto`.

## spice-gtk

<https://gitlab.freedesktop.org/spice/spice-gtk>, Copyright (C) 2009-2010 Red Hat, Inc., GNU Lesser
General Public License 2.1 or later.

- `GLZDecoder.swift` is a Swift port of `src/decode-glz.c` and `src/decode-glz-tmpl.c`.
- `GuestAgent.swift` counts the clipboard grabs like `src/channel-main.c`. No code was copied.

## usbredir

<https://gitlab.freedesktop.org/spice/usbredir>, Copyright 2010-2012 Red Hat, Inc., GNU Lesser General
Public License 2.1 or later.

- `USBMessage.swift` follows `docs/usb-redirection-protocol.md` and `usbredirparser/usbredirproto.h`.
- `USBPort.swift` answers like `usbredirhost/usbredirhost.c`. No code was copied.

## X.Org

The lines in `Rasterizer.swift` cover the same pixels as `mi/mizerline.c` of the X server, which
spice-common includes as `common/lines.c`. No code was copied.

## FastLZ

SPICE's LZ compression is derived from FastLZ, under the MIT license:

> Copyright (C) 2005 Ariya Hidayat (ariya@kde.org)
>
> Permission is hereby granted, free of charge, to any person
> obtaining a copy of this software and associated documentation
> files (the "Software"), to deal in the Software without
> restriction, including without limitation the rights to use, copy,
> modify, merge, publish, distribute, sublicense, and/or sell copies
> of the Software, and to permit persons to whom the Software is
> furnished to do so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be
> included in all copies or substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
> EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
> MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
> NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS
> BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN
> ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
> CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
> SOFTWARE.

## spice-protocol

`Constants.swift` and `AgentMessage.swift` take their values from the headers of
<https://gitlab.freedesktop.org/spice/spice-protocol>, under the BSD 3-clause license:

> Copyright (C) 2013 Red Hat, Inc.
>
> Redistribution and use in source and binary forms, with or without
> modification, are permitted provided that the following conditions are
> met:
>
>     * Redistributions of source code must retain the above copyright
>       notice, this list of conditions and the following disclaimer.
>     * Redistributions in binary form must reproduce the above copyright
>       notice, this list of conditions and the following disclaimer in
>       the documentation and/or other materials provided with the
>       distribution.
>     * Neither the name of the copyright holder nor the names of its
>       contributors may be used to endorse or promote products derived
>       from this software without specific prior written permission.
>
> THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDER AND CONTRIBUTORS "AS
> IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED
> TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A
> PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
> HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
> SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
> LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
> DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
> THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
> (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
> OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
