"""Tiny TLS terminator for the spike: https://localhost:4443 -> http://localhost:4483."""
import asyncio, ssl, sys
ctx = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH); ctx.load_cert_chain(sys.argv[1], sys.argv[2])
async def pipe(r, w):
    try:
        while (d := await r.read(65536)): w.write(d); await w.drain()
    finally: w.close()
async def handle(cr, cw):
    ur, uw = await asyncio.open_connection("127.0.0.1", 4483)
    await asyncio.gather(pipe(cr, uw), pipe(ur, cw), return_exceptions=True)
async def main():
    srv = await asyncio.start_server(handle, "127.0.0.1", 4443, ssl=ctx)
    async with srv: await srv.serve_forever()
asyncio.run(main())
