"""CONNECT proxy that behaves like Proxmox's spiceproxy: it accepts only the current token."""

import asyncio
import os

TOKEN = os.environ["TOKEN"]
BACKEND = ("127.0.0.1", 5931)


async def pump(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except ConnectionError:
        pass
    finally:
        writer.close()


async def handle(reader, writer):
    try:
        request = (await reader.readuntil(b"\r\n\r\n")).decode("latin-1")
    except (asyncio.IncompleteReadError, asyncio.LimitOverrunError):
        writer.close()
        return
    method, target, _ = request.split("\r\n", 1)[0].split(" ", 2)
    host, _, port = target.rpartition(":")
    if method != "CONNECT" or host != TOKEN or port != "61000":
        print(f"proxy: refused {method} (wrong token or port)", flush=True)
        writer.write(b"HTTP/1.0 401 invalid ticket\r\n\r\n")
        await writer.drain()
        writer.close()
        return
    backend_reader, backend_writer = await asyncio.open_connection(*BACKEND)
    writer.write(b"HTTP/1.0 200 OK\r\n\r\n")
    await asyncio.gather(pump(reader, backend_writer), pump(backend_reader, writer))


async def main():
    server = await asyncio.start_server(handle, "0.0.0.0", 3128)
    async with server:
        await server.serve_forever()


asyncio.run(main())
