#!/usr/bin/env python3
"""The doorman: wakes ComfyUI when someone knocks, puts it back to bed after.

ComfyUI holds graphics memory that Plex and Ollama need, so it stays stopped
until an admin opens its page. This sits in front of it:

  * a page visit starts the container and shows a waiting page
  * once ComfyUI answers, everything (websockets included) is passed through
  * after IDLE_MINUTES with nothing generating, queued or being changed,
    the container is stopped again

ComfyUI has no login and can run code, so this accepts requests only from
Traefik, and only ones Authentik has marked with the admin group. The Docker
access it has (through comfy-sock) is start and stop, nothing else.

Standard library only.
"""
import asyncio
import json
import os
import socket
import time

UPSTREAM = os.environ.get("UPSTREAM_HOST", "comfyui")
UPSTREAM_PORT = int(os.environ.get("UPSTREAM_PORT", "8188"))
CONTAINER = os.environ.get("CONTAINER", "comfyui")
DOCKER_HOST = os.environ.get("DOCKER_PROXY", "comfy-sock")
TRUSTED = os.environ.get("TRUSTED_PROXY", "tasks.mediastack_traefik")
ADMIN_GROUP = os.environ.get("ADMIN_GROUP", "Admin")
IDLE = float(os.environ.get("IDLE_MINUTES", "30")) * 60
POLL = float(os.environ.get("POLL_SECONDS", "30"))
PORT = int(os.environ.get("PORT", "8080"))

last_activity = time.monotonic()
was_up = False

WAITING = """<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Starting ComfyUI</title>
<style>html{color-scheme:dark}body{font:16px/1.6 ui-monospace,monospace;background:#0b0b12;color:#dde;
display:grid;place-items:center;min-height:90vh;text-align:center;margin:0;padding:1em}
i{display:block;width:42px;height:42px;margin:0 auto 1.5em;border:4px solid #334;border-top-color:#7df;
border-radius:50%;animation:s 1s linear infinite}@keyframes s{to{transform:rotate(1turn)}}</style>
<div><i></i><h2>Starting ComfyUI</h2><p id="m">This takes up to a minute.</p>
<p>It stops again after IDLE minutes without any work.</p></div>
<script>
const t0=Date.now();
setInterval(async()=>{try{const r=await fetch('/_gate/status',{cache:'no-store'});
if((await r.json()).up) return location.reload();}catch(e){}
if(Date.now()-t0>180000) document.getElementById('m').textContent='Still not up. Check: docker logs comfyui';},2000);
</script>"""


def log(msg):
    print(time.strftime("%F %T"), msg, flush=True)


async def http(host, port, method, path, timeout=5):
    """A tiny HTTP client: (status, body)."""
    async def go():
        reader, writer = await asyncio.open_connection(host, port)
        try:
            writer.write(f"{method} {path} HTTP/1.0\r\nHost: {host}\r\nContent-Length: 0\r\n\r\n".encode())
            await writer.drain()
            raw = await reader.read()
        finally:
            writer.close()
        head, _, body = raw.partition(b"\r\n\r\n")
        return int(head.split()[1]), body
    return await asyncio.wait_for(go(), timeout)


async def queue():
    """The number of jobs running or waiting, or None when ComfyUI is down."""
    try:
        status, body = await http(UPSTREAM, UPSTREAM_PORT, "GET", "/queue", timeout=4)
        data = json.loads(body)
        return len(data.get("queue_running", [])) + len(data.get("queue_pending", [])) if status == 200 else None
    except (OSError, ValueError, IndexError, asyncio.TimeoutError):
        return None


async def docker(action):
    try:
        status, body = await http(DOCKER_HOST, 2375, "POST", f"/containers/{CONTAINER}/{action}", timeout=60)
    except (OSError, asyncio.TimeoutError) as e:
        log(f"{action} failed: {e}")
        return False
    if status not in (204, 304):
        log(f"{action} failed: {status} {body.decode(errors='replace').strip()[:200]}")
        return False
    return True


async def idle_watch():
    global last_activity, was_up
    while True:
        await asyncio.sleep(POLL)
        jobs = await queue()
        if jobs is None:
            was_up = False
            continue
        if not was_up or jobs:
            last_activity = time.monotonic()
        was_up = True
        if time.monotonic() - last_activity >= IDLE:
            log(f"idle for {IDLE / 60:g} minutes, stopping {CONTAINER}")
            if await docker("stop"):
                was_up = False


def from_traefik(peer):
    try:
        return peer in {a[4][0] for a in socket.getaddrinfo(TRUSTED, None, socket.AF_INET)}
    except OSError:
        return False


def reply(writer, status, content_type, body):
    data = body.encode()
    writer.write((f"HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {len(data)}\r\n"
                  "Cache-Control: no-store\r\nConnection: close\r\n\r\n").encode() + data)


async def pipe(reader, writer):
    try:
        while chunk := await reader.read(65536):
            writer.write(chunk)
            await writer.drain()
    except (OSError, asyncio.CancelledError):
        pass


async def handle(reader, writer):
    global last_activity
    try:
        head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 30)
        lines = head.decode("latin-1").split("\r\n")
        method, target, _ = lines[0].split(" ", 2)
        headers = {}
        for line in lines[1:]:
            name, sep, value = line.partition(":")
            if sep:
                headers[name.strip().lower()] = value.strip()
        path = target.split("?")[0]

        if path == "/_gate/health":
            return reply(writer, "200 OK", "text/plain", "ok")
        if not from_traefik(writer.get_extra_info("peername")[0]):
            return reply(writer, "403 Forbidden", "text/plain", "only reachable through Traefik\n")
        if ADMIN_GROUP not in headers.get("x-authentik-groups", "").split("|"):
            return reply(writer, "403 Forbidden", "text/plain", f"needs the {ADMIN_GROUP} group\n")
        # A page on another site, or a sibling subdomain, must not be able to
        # drive ComfyUI with your login.
        upgrade = "upgrade" in headers.get("connection", "").lower()
        origin = headers.get("origin")
        if origin and (method not in ("GET", "HEAD") or upgrade) \
                and origin.split("://")[-1] != headers.get("host"):
            return reply(writer, "403 Forbidden", "text/plain", "wrong origin\n")

        up = await queue() is not None
        if path == "/_gate/status":
            return reply(writer, "200 OK", "application/json", json.dumps({"up": up}))
        if not up:
            # Only a person opening the page starts it. An old tab polling in
            # the background must not wake it again after an idle stop.
            if method == "GET" and path == "/" and "text/html" in headers.get("accept", ""):
                log(f"starting {CONTAINER} for {headers.get('x-authentik-username', '?')}")
                last_activity = time.monotonic()
                if not await docker("start"):
                    return reply(writer, "200 OK", "text/plain; charset=utf-8",
                                 "ComfyUI could not be started. Check: docker logs comfy-gate\n"
                                 "If the container was removed: ./scripts/deploy.sh comfyui\n")
                return reply(writer, "200 OK", "text/html; charset=utf-8", WAITING.replace("IDLE", f"{IDLE / 60:g}"))
            return reply(writer, "503 Service Unavailable", "text/plain", "ComfyUI is stopped\n")

        if method not in ("GET", "HEAD", "OPTIONS"):
            last_activity = time.monotonic()
        if not upgrade:
            # One request per connection, so every request passes the checks.
            lines = [line for line in lines if line and not line.lower().startswith(("connection:", "keep-alive:"))]
            head = ("\r\n".join(lines) + "\r\nConnection: close\r\n\r\n").encode("latin-1")

        up_reader, up_writer = await asyncio.open_connection(UPSTREAM, UPSTREAM_PORT)
        up_writer.write(head)
        to_upstream = asyncio.create_task(pipe(reader, up_writer))
        try:
            await pipe(up_reader, writer)
        finally:
            to_upstream.cancel()
            up_writer.close()
    except (OSError, ValueError, asyncio.IncompleteReadError, asyncio.LimitOverrunError, asyncio.TimeoutError):
        pass
    finally:
        try:
            await writer.drain()
        except OSError:
            pass
        writer.close()


async def main():
    server = await asyncio.start_server(handle, "0.0.0.0", PORT, limit=65536)
    log(f"waiting for visitors on :{PORT}, idle limit {IDLE / 60:g} minutes")
    async with server:
        await asyncio.gather(server.serve_forever(), idle_watch())


if __name__ == "__main__":
    asyncio.run(main())
