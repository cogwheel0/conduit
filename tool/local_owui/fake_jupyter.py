"""A fake Jupyter server for Open WebUI's code execution (Run on a code
block, `POST /api/v1/utils/code/execute`), where no Jupyter can be
installed. It speaks the part of Jupyter Server's API that Open WebUI's
`execute_code_jupyter` uses: `POST /api/kernels` (a kernel id), the
kernel's `channels` websocket (one `execute_request` in, its messages
out), and `DELETE /api/kernels/{id}`. A token, when given, is required as
`?token=`.

Nothing is run. The answer depends on what the code holds:

- `raise`: an `error` message with a coloured traceback (`ValueError`);
- `sleep`: no messages at all, so Open WebUI's own time limit
  (`CODE_EXECUTION_JUPYTER_TIMEOUT`) ends the run ("Execution timed out.");
- `plot`: a `display_data` with a small PNG (a green square);
- anything else: each `print("...")` argument on stdout, and the last
  line's text as the `execute_result` when it is a bare number.

Run it with the Open WebUI venv's Python (it needs aiohttp):

    $VENV/bin/python -I fake_jupyter.py --port 8197 [--token T]

then point the server at it (Admin Settings › Code Execution, or
`POST /api/v1/configs/code_execution`): engine `jupyter`, URL
`http://127.0.0.1:8197`, auth `token` with the same token or none.
Every request is logged to stdout. All synthetic.
"""

import argparse
import asyncio
import base64
import json
import re
import struct
import uuid
import zlib

from aiohttp import WSMsgType, web


def _png(size=24, rgb=(40, 160, 90)):
    """A solid square, as a PNG."""
    row = b"\x00" + bytes(rgb) * size
    raw = row * size

    def chunk(kind, data):
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body))

    header = struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", header)
        + chunk(b"IDAT", zlib.compress(raw))
        + chunk(b"IEND", b"")
    )


PICTURE = base64.b64encode(_png()).decode()

TRACEBACK = [
    "\x1b[0;31m---------------------------------------------------------------------------\x1b[0m",
    "\x1b[0;31mValueError\x1b[0m                                Traceback (most recent call last)",
    "Cell \x1b[0;32mIn[1], line 1\x1b[0m\n\x1b[0;32m----> 1\x1b[0m \x1b[38;5;28;01mraise\x1b[39;00m \x1b[38;5;167;01mValueError\x1b[39;00m(\x1b[38;5;124m\"\x1b[39m\x1b[38;5;124mno synthetic data\x1b[39m\x1b[38;5;124m\"\x1b[39m)",
    "\x1b[0;31mValueError\x1b[0m: no synthetic data",
]


def replies(code):
    """The (msg_type, content) messages a kernel would send for `code`."""
    if "sleep" in code:
        return None
    out = [("status", {"execution_state": "busy"})]
    if "raise" in code:
        out.append(
            (
                "error",
                {"ename": "ValueError", "evalue": "no synthetic data", "traceback": TRACEBACK},
            )
        )
    elif "plot" in code:
        out.append(("display_data", {"data": {"image/png": PICTURE, "text/plain": "<Figure>"}, "metadata": {}}))
    else:
        printed = "".join(f"{m}\n" for m in re.findall(r'print\(["\']([^"\']*)["\']\)', code))
        if printed:
            out.append(("stream", {"name": "stdout", "text": printed}))
        last = code.strip().splitlines()[-1] if code.strip() else ""
        if re.fullmatch(r"\d+(\.\d+)?", last.strip()):
            out.append(("execute_result", {"data": {"text/plain": last.strip()}, "metadata": {}, "execution_count": 1}))
    out.append(("status", {"execution_state": "idle"}))
    return out


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=8197)
    parser.add_argument("--token", default="")
    args = parser.parse_args()
    kernels = set()

    def allowed(request):
        return not args.token or request.query.get("token") == args.token

    async def start_kernel(request):
        if not allowed(request):
            return web.json_response({"message": "Forbidden"}, status=403)
        kernel = str(uuid.uuid4())
        kernels.add(kernel)
        print(json.dumps({"start": kernel}), flush=True)
        return web.json_response({"id": kernel, "name": "python3"}, status=201)

    async def stop_kernel(request):
        kernels.discard(request.match_info["kernel"])
        print(json.dumps({"stop": request.match_info["kernel"]}), flush=True)
        return web.Response(status=204)

    async def channels(request):
        if not allowed(request) or request.match_info["kernel"] not in kernels:
            return web.json_response({"message": "Not found"}, status=404)
        ws = web.WebSocketResponse()
        await ws.prepare(request)
        async for message in ws:
            if message.type != WSMsgType.TEXT:
                continue
            sent = json.loads(message.data)
            header = sent.get("header", {})
            if header.get("msg_type") != "execute_request":
                continue
            code = sent.get("content", {}).get("code", "")
            print(json.dumps({"execute": code}), flush=True)
            answer = replies(code)
            if answer is None:
                # Open WebUI's limit ends the wait; the socket stays quiet.
                continue
            for kind, content in answer:
                await ws.send_str(
                    json.dumps(
                        {
                            "header": {"msg_id": uuid.uuid4().hex, "msg_type": kind},
                            "parent_header": {"msg_id": header.get("msg_id")},
                            "msg_type": kind,
                            "content": content,
                            "metadata": {},
                            "channel": "iopub",
                        }
                    )
                )
                await asyncio.sleep(0)
        return ws

    app = web.Application()
    app.router.add_post("/api/kernels", start_kernel)
    app.router.add_delete("/api/kernels/{kernel}", stop_kernel)
    app.router.add_get("/api/kernels/{kernel}/channels", channels)
    web.run_app(app, host="127.0.0.1", port=args.port, print=None)


if __name__ == "__main__":
    main()
