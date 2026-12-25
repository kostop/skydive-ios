#!/usr/bin/env python3
"""Stdio-to-Streamable-HTTP bridge for Skydive iOS's built-in MCP Server.

Use this bridge when your MCP client only speaks stdio, or when you keep
Skydive's MCP server in Loopback-Only mode (`127.0.0.1:47892`) and connect
over USB via `usbmuxd` (requires `pymobiledevice3` for `--usb` mode).

Examples:
  # Over Wi-Fi / LAN / Tailscale (Streamable HTTP clients can connect directly
  # without this script):
  SKYDIVE_MCP_TOKEN=<token> python3 Scripts/skydive-mcp-bridge.py \\
      --url http://192.0.2.10:47892/mcp

  # Over USB cable (works with Loopback-Only 127.0.0.1 mode, no LAN exposure):
  SKYDIVE_MCP_TOKEN=<token> python3 Scripts/skydive-mcp-bridge.py --usb
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import sys
import urllib.error
import urllib.request
from typing import Any


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__)
    mode = p.add_mutually_exclusive_group()
    mode.add_argument(
        "--url",
        default=os.environ.get("SKYDIVE_MCP_URL", ""),
        help="Skydive MCP endpoint URL (e.g. http://192.0.2.10:47892/mcp). Defaults to $SKYDIVE_MCP_URL.",
    )
    mode.add_argument(
        "--usb",
        action="store_true",
        help="Connect directly to the iPhone over USB (usbmuxd -> 127.0.0.1:<port>) using pymobiledevice3.",
    )
    p.add_argument(
        "--port",
        type=int,
        default=int(os.environ.get("SKYDIVE_MCP_PORT", "47892")),
        help="Target port on iPhone when using --usb (default: 47892).",
    )
    p.add_argument(
        "--udid",
        default=os.environ.get("SKYDIVE_UDID", ""),
        help="Optional USB device UDID when multiple iPhones are attached.",
    )
    p.add_argument(
        "--token",
        default=os.environ.get("SKYDIVE_MCP_TOKEN", ""),
        help="Bearer token from Skydive -> Settings -> MCP Server (prefer $SKYDIVE_MCP_TOKEN env var).",
    )
    p.add_argument(
        "--timeout",
        type=float,
        default=150.0,
        help="Per-request timeout in seconds (default: 150).",
    )
    p.add_argument(
        "--self-test",
        action="store_true",
        help="Run a local parser/framing self-test and exit.",
    )
    return p.parse_args()


def _http_post_url(url: str, token: str, payload: bytes, timeout: float) -> tuple[int, bytes]:
    req = urllib.request.Request(
        url,
        data=payload,
        method="POST",
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json; charset=utf-8",
            "Accept": "application/json",
            "User-Agent": "skydive-mcp-bridge/1",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()


def _parse_http_response(raw: bytes) -> tuple[int, bytes]:
    sep = raw.find(b"\r\n\r\n")
    if sep < 0:
        raise RuntimeError("Malformed HTTP response from Skydive MCP server")
    head = raw[:sep].decode("utf-8", errors="replace")
    body = raw[sep + 4 :]
    first_line = head.splitlines()[0] if head else ""
    parts = first_line.split(" ", 2)
    status = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 500
    return status, body


async def _http_post_usb(port: int, udid: str, token: str, payload: bytes, timeout: float) -> tuple[int, bytes]:
    try:
        from pymobiledevice3.usbmux import list_devices, select_device
    except ImportError as exc:
        raise RuntimeError("USB mode requires pymobiledevice3 (pip install pymobiledevice3)") from exc

    devices = await list_devices()
    usb_devices = [d for d in devices if getattr(d, "connection_type", "USB") == "USB"]
    if not usb_devices:
        raise RuntimeError("No USB iPhone detected by usbmuxd")
    if udid:
        target = next((d for d in usb_devices if d.serial == udid), None)
        if target is None:
            raise RuntimeError("Requested USB iPhone UDID not found")
    else:
        target = usb_devices[0]

    sock = await target.connect(port)
    sock.settimeout(timeout)
    try:
        req = (
            f"POST /mcp HTTP/1.1\r\n"
            f"Host: 127.0.0.1:{port}\r\n"
            f"Authorization: Bearer {token}\r\n"
            f"Content-Type: application/json; charset=utf-8\r\n"
            f"Accept: application/json\r\n"
            f"Content-Length: {len(payload)}\r\n"
            f"Connection: close\r\n\r\n"
        ).encode("utf-8") + payload
        sock.sendall(req)
        chunks = []
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
        return _parse_http_response(b"".join(chunks))
    finally:
        sock.close()


def _rpc_error(req_id: Any, code: int, message: str) -> bytes:
    return json.dumps(
        {"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}},
        ensure_ascii=False,
    ).encode("utf-8")


def _self_test() -> None:
    sample = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\n\r\n{\"ok\":true}"
    status, body = _parse_http_response(sample)
    assert status == 200 and json.loads(body.decode("utf-8")) == {"ok": True}
    err = json.loads(_rpc_error(1, -32000, "demo").decode("utf-8"))
    assert err["id"] == 1 and err["error"]["code"] == -32000
    print("skydive-mcp-bridge self-test OK")


def main() -> None:
    args = parse_args()
    if args.self_test:
        _self_test()
        return

    if not args.token:
        raise SystemExit("Missing Bearer token: set SKYDIVE_MCP_TOKEN or pass --token.")
    if not args.usb and not args.url:
        raise SystemExit("Specify --url http://<IPHONE_IP>:47892/mcp (or SKYDIVE_MCP_URL) or --usb.")

    stdin = sys.stdin.buffer
    stdout = sys.stdout.buffer

    for raw_line in stdin:
        line = raw_line.strip()
        if not line:
            continue
        req_id: Any = None
        is_notification = False
        try:
            obj = json.loads(line.decode("utf-8"))
            if isinstance(obj, dict):
                if "id" in obj:
                    req_id = obj["id"]
                else:
                    is_notification = True
        except Exception:
            pass

        try:
            if args.usb:
                status, body = asyncio.run(_http_post_usb(args.port, args.udid, args.token, line, args.timeout))
            else:
                status, body = _http_post_url(args.url, args.token, line, args.timeout)
        except Exception as exc:
            if not is_notification:
                stdout.write(_rpc_error(req_id, -32000, f"Skydive MCP transport error: {exc}") + b"\n")
                stdout.flush()
            continue

        if is_notification or status in (202, 204) or not body.strip():
            continue

        if status == 401:
            stdout.write(_rpc_error(req_id, -32001, "Unauthorized: check SKYDIVE_MCP_TOKEN.") + b"\n")
            stdout.flush()
            continue

        # Normalize to single-line NDJSON for MCP stdio clients.
        try:
            parsed = json.loads(body.decode("utf-8"))
            stdout.write(json.dumps(parsed, ensure_ascii=False).encode("utf-8") + b"\n")
        except Exception:
            stdout.write(_rpc_error(req_id, -32002, f"Unexpected HTTP {status} from Skydive MCP server.") + b"\n")
        stdout.flush()


if __name__ == "__main__":
    main()
