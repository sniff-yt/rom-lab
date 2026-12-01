#!/usr/bin/env python3
"""One local entry point so the live phone needs only ONE cloudflared quick tunnel.

trycloudflare.com rate-limits quick tunnels (HTTP 429, "Tunnelstore request failed"); two tunnels per
run hit it (live #7). This proxy sits on --port and routes each connection by its request path:
  /api/...  -> phone-api.py on --api   (the /api prefix is stripped)
  anything  -> websockify/noVNC on --web (static pages and the VNC websocket)
Both back ends answer HTTP/1.0 and close each connection, so routing on the first request line is safe.
Stdlib only.
"""
import argparse
import asyncio


async def pipe(r, w):
    try:
        while True:
            b = await r.read(65536)
            if not b:
                break
            w.write(b)
            await w.drain()
    except Exception:
        pass
    finally:
        try:
            w.close()
        except Exception:
            pass


async def handle(cr, cw, api, web):
    try:
        first = await asyncio.wait_for(cr.readline(), 30)
    except Exception:
        cw.close()
        return
    port = web
    try:
        method, target, ver = first.decode("latin-1").split(" ", 2)
        if target == "/api" or target.startswith("/api/") or target.startswith("/api?"):
            port = api
            target = target[4:] or "/"
            if not target.startswith("/"):
                target = "/" + target
            first = ("%s %s %s" % (method, target, ver)).encode("latin-1")
    except ValueError:
        pass
    try:
        br, bw = await asyncio.open_connection("127.0.0.1", port)
    except Exception:
        cw.write(b"HTTP/1.0 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        try:
            await cw.drain()
        finally:
            cw.close()
        return
    bw.write(first)
    await asyncio.gather(pipe(cr, bw), pipe(br, cw))


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8090)
    ap.add_argument("--api", type=int, default=8091)
    ap.add_argument("--web", type=int, default=6080)
    a = ap.parse_args()
    srv = await asyncio.start_server(lambda r, w: handle(r, w, a.api, a.web), "127.0.0.1", a.port)
    async with srv:
        await srv.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
