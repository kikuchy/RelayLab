import asyncio
import json
import os
from pathlib import Path
import ssl
import subprocess
import tempfile
import uuid

from websockets.asyncio.client import connect
from origin import server


async def test():
    with tempfile.TemporaryDirectory() as directory:
        cert, key = [Path(directory) / name for name in ("cert.pem", "key.pem")]
        subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt",
                        "ec_paramgen_curve:prime256v1", "-nodes", "-subj", "/CN=probe.example",
                        "-addext", "subjectAltName=DNS:probe.example,IP:127.0.0.1",
                        "-addext", "basicConstraints=critical,CA:FALSE",
                        "-days", "1", "-keyout", key, "-out", cert], check=True)
        der = Path(directory) / "origin.der"
        der.write_bytes(ssl.PEM_cert_to_DER_cert(cert.read_text()))
        async with server("127.0.0.1", 0, cert, key) as service:
            port = service.sockets[0].getsockname()[1]
            ctx = ssl.create_default_context(cafile=str(cert))
            async with connect(f"wss://127.0.0.1:{port}/ws", ssl=ctx, proxy=None) as ws:
                receipts = set()
                for _ in range(2):
                    trial = str(uuid.uuid4())
                    await ws.send(trial)
                    result = json.loads(await asyncio.wait_for(ws.recv(), 5))
                    assert result["trial"] == trial
                    receipts.add(uuid.UUID(result["receipt"]))
                assert len(receipts) == 2
            process = await asyncio.create_subprocess_exec(
                "cargo", "test", "--locked", "tests::https_origin", "--", "--ignored", "--exact",
                cwd=Path(__file__).resolve().parents[1] / "core",
                env=dict(os.environ, TEST_PORT=str(port), TEST_CERT=str(der), TRIAL=str(uuid.uuid4()), TRIAL_RPK=str(uuid.uuid4())))
            if await process.wait():
                raise RuntimeError("HTTPS over CONNECT failed")


if __name__ == "__main__":
    asyncio.run(test())
