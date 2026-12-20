"""HTTPS and WSS test origin. Bind only to one explicitly chosen test interface."""
import argparse
import asyncio
import ipaddress
import json
import logging
import re
import ssl
import sys
import time
import uuid

from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

ID = re.compile(r"[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}")
LAN = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7")]


def answer(trial, protocol):
    receipt = str(uuid.uuid4())
    print(json.dumps(dict(ms=time.time_ns() // 1_000_000, stage=protocol,
                          trial=trial, receipt=receipt)), flush=True)
    return json.dumps(dict(trial=trial, receipt=receipt))


def request(conn, req):
    if req.path == "/ws":
        return None
    if req.path == "/":
        trial = str(uuid.uuid4())
    elif req.path.startswith("/probe/") and ID.fullmatch(req.path[7:]):
        trial = req.path[7:]
    else:
        return conn.respond(404, "unknown route")
    response = conn.respond(200, answer(trial, "https"))
    response.headers["Cache-Control"] = "no-store"
    return response


async def echo(ws):
    try:
        async for trial in ws:
            if not isinstance(trial, str) or not ID.fullmatch(trial):
                await ws.close(code=1008)
                return
            await ws.send(answer(trial, "wss"))
    except ConnectionClosed:
        pass


def server(address, port, cert, key):
    ip = ipaddress.ip_address(address)
    if not (ip.is_loopback or any(ip in net for net in LAN)):
        raise ValueError("Specify a loopback, RFC 1918 or IPv6 ULA address")
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(cert, key)
    # Library tracebacks can contain client input from malformed HTTP requests.
    logger = logging.getLogger("origin")
    logger.disabled = True
    return serve(echo, address, port, ssl=tls, process_request=request,
                 logger=logger, max_size=128, compression=None, server_header=None)


async def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--cert", required=True)
    parser.add_argument("--key", required=True)
    args = parser.parse_args()
    async with server(args.bind, 8443, args.cert, args.key) as service:
        print(f"{args.bind} の TCP 8443 で待受中。Ctrl+C で終了します。", file=sys.stderr)
        await service.serve_forever()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
