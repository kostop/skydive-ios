#!/usr/bin/env python3
"""Stdio-to-Streamable-HTTP bridge for Skydive iOS's built-in MCP Server.

Use this bridge when your MCP client speaks stdio, or when you keep Skydive's
MCP server in Loopback-Only mode (`127.0.0.1:47892`) and connect over USB via
`usbmuxd` (requires `pymobiledevice3` for `--usb` mode; never uses WDA).

Features in `--usb` mode:
  - Automatically wakes/launches the Skydive iOS app via `pymobiledevice3`
    CoreDevice AppService (no WDA required) if Skydive is asleep or suspended.
  - Supports `skydive_set_switch(enabled=true|false, close_app=false)` directly
    from MCP clients so models can turn Skydive ON/OFF without falling back to
    WDA.
  - Reads Bearer token from `--token`, `$SKYDIVE_MCP_TOKEN`, `--token-file` /
    `$SKYDIVE_MCP_TOKEN_FILE`, or the user-local runtime token file outside any
    Git repository (`%LOCALAPPDATA%/autoiphone/skydive-mcp.token` on Windows or
    `~/.config/skydive-mcp/token` on macOS/Linux).

Examples:
  # Over USB cable (recommended: Loopback-Only 127.0.0.1 mode, no LAN exposure):
  SKYDIVE_MCP_TOKEN=<token> python3 Scripts/skydive-mcp-bridge.py --usb

  # Over Wi-Fi / LAN / Tailscale:
  SKYDIVE_MCP_TOKEN=<token> python3 Scripts/skydive-mcp-bridge.py \
      --url http://192.0.2.10:47892/mcp
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import pathlib
import sys
import time
import urllib.error
import urllib.request
from typing import Any


def _default_token_file() -> pathlib.Path:
    if os.name == "nt":
        base = os.environ.get("LOCALAPPDATA") or str(pathlib.Path.home() / "AppData" / "Local")
        return pathlib.Path(base) / "autoiphone" / "skydive-mcp.token"
    xdg = os.environ.get("XDG_CONFIG_HOME")
    base = pathlib.Path(xdg) if xdg else pathlib.Path.home() / ".config"
    return base / "skydive-mcp" / "token"


def resolve_token(cli_token: str, cli_token_file: str, cli_password: str = "") -> str:
    if cli_password.strip():
        return cli_password.strip()
    if cli_token.strip():
        return cli_token.strip()
    for env_key in ("SKYDIVE_MCP_PASSWORD", "SKYDIVE_MCP_TOKEN"):
        val = os.environ.get(env_key, "").strip()
        if val:
            return val
    cand_paths = []
    if cli_token_file.strip():
        cand_paths.append(pathlib.Path(cli_token_file.strip()).expanduser())
    env_file = os.environ.get("SKYDIVE_MCP_TOKEN_FILE", "").strip()
    if env_file:
        cand_paths.append(pathlib.Path(env_file).expanduser())
    default_tok = _default_token_file()
    cand_paths.append(default_tok.with_name("skydive-mcp.password"))
    cand_paths.append(default_tok)
    for p in cand_paths:
        try:
            if p.is_file():
                val = p.read_text(encoding="utf-8").strip()
                if val:
                    return val
        except OSError:
            continue
    return ""


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__)
    mode = p.add_mutually_exclusive_group()
    mode.add_argument(
        "--auto",
        action="store_true",
        help="Auto-select transport (default): use USB usbmuxd when plugged in, falling back to $SKYDIVE_MCP_URL over Wi-Fi/LAN.",
    )
    mode.add_argument(
        "--url",
        default="",
        help="Force HTTP URL mode (e.g. http://192.0.2.10:47892/mcp). In --auto mode, $SKYDIVE_MCP_URL is used as Wi-Fi fallback.",
    )
    mode.add_argument(
        "--usb",
        action="store_true",
        help="Force direct USB mode (usbmuxd -> 127.0.0.1:<port>) using pymobiledevice3.",
    )
    p.add_argument(
        "--port",
        type=int,
        default=int(os.environ.get("SKYDIVE_MCP_PORT", "47892")),
        help="Target port on iPhone when using USB mode (default: 47892).",
    )
    p.add_argument(
        "--udid",
        default=os.environ.get("SKYDIVE_UDID", ""),
        help="Optional USB device UDID when multiple iPhones are attached.",
    )
    p.add_argument(
        "--bundle-id",
        default=os.environ.get("SKYDIVE_BUNDLE_ID", ""),
        help="Optional installed Skydive CFBundleIdentifier for USB auto-wake (auto-discovered if omitted).",
    )
    p.add_argument(
        "--no-auto-wake",
        action="store_true",
        help="Disable automatic USB wake/launch of Skydive when port 47892 is asleep.",
    )
    p.add_argument(
        "--password",
        default="",
        help="Optional custom MCP password set in Skydive -> Settings -> MCP Server (or $SKYDIVE_MCP_PASSWORD). Not required for default USB loopback mode.",
    )
    p.add_argument(
        "--token",
        default="",
        help="Legacy alias for --password / Bearer token (or $SKYDIVE_MCP_TOKEN).",
    )
    p.add_argument(
        "--token-file",
        default="",
        help="Path to a local file containing the Bearer token (defaults to $SKYDIVE_MCP_TOKEN_FILE or user-local runtime path).",
    )
    p.add_argument(
        "--timeout",
        type=float,
        default=160.0,
        help="Per-request timeout in seconds (default: 160).",
    )
    p.add_argument(
        "--doctor",
        action="store_true",
        help="Run a quick non-intrusive connection health check (USB/URL/token/port) and exit.",
    )
    p.add_argument(
        "--wake",
        action="store_true",
        help="With --doctor, allow waking Skydive over USB if port 47892 is asleep.",
    )
    p.add_argument(
        "--self-test",
        action="store_true",
        help="Run a local parser/framing/switch helper self-test and exit.",
    )
    return p.parse_args(argv)


def _http_post_url(url: str, token: str, payload: bytes, timeout: float) -> tuple[int, bytes]:
    headers = {
        "Content-Type": "application/json; charset=utf-8",
        "Accept": "application/json",
        "User-Agent": "skydive-mcp-bridge/2",
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"
        headers["X-Skydive-Password"] = token
    req = urllib.request.Request(
        url,
        data=payload,
        method="POST",
        headers=headers,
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


def _inspect_switch_call(obj: Any) -> tuple[str | None, dict[str, Any]]:
    if not isinstance(obj, dict) or obj.get("method") != "tools/call":
        return None, {}
    params = obj.get("params")
    if not isinstance(params, dict):
        return None, {}
    name = params.get("name")
    arguments = params.get("arguments")
    return (name if isinstance(name, str) else None), (arguments if isinstance(arguments, dict) else {})


def _is_turn_off_call(obj: Any) -> tuple[bool, bool]:
    """Returns (is_turn_off, wants_close_app)."""
    name, args = _inspect_switch_call(obj)
    if name == "skydive_stop_session":
        return True, False
    if name == "skydive_set_switch" and args.get("enabled") is False:
        return True, bool(args.get("close_app", False))
    return False, False


async def _find_usb_device(udid: str):
    from pymobiledevice3.usbmux import list_devices

    devices = await list_devices()
    usb_devices = [d for d in devices if getattr(d, "connection_type", "USB") == "USB"]
    if not usb_devices:
        raise RuntimeError("No USB iPhone detected by usbmuxd")
    if udid:
        target = next((d for d in usb_devices if d.serial == udid), None)
        if target is None:
            raise RuntimeError("Requested USB iPhone UDID not found")
        return target
    return usb_devices[0]


async def _discover_skydive_bundle_id(udid: str, configured: str) -> str:
    if configured.strip():
        return configured.strip()
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.installation_proxy import InstallationProxyService

    lockdown = await create_using_usbmux(serial=udid or None)
    try:
        proxy = InstallationProxyService(lockdown)
        apps = await proxy.get_apps(application_type="User")
        for bid, info in apps.items():
            name = str(info.get("CFBundleDisplayName") or info.get("CFBundleName") or "")
            if "skydive" in bid.lower() or name.lower() == "skydive" or "cellusedemo" in bid.lower():
                return bid
    finally:
        await lockdown.close()
    raise RuntimeError("Skydive app not found on USB iPhone. Pass --bundle-id explicitly.")


async def _usb_launch_or_kill_skydive(
    udid: str,
    bundle_id: str,
    *,
    kill: bool,
    kill_existing: bool = False,
) -> bool:
    """Wakes/launches or terminates Skydive over USB CoreDevice RSD (never uses WDA)."""
    from pymobiledevice3.remote.userspace_tunnel import UserspaceRsdTunnel
    from pymobiledevice3.remote.core_device.app_service import AppServiceService
    from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
    from pymobiledevice3.services.dvt.instruments.process_control import ProcessControl

    tunnel = UserspaceRsdTunnel(serial=udid or None)
    try:
        rsd = await asyncio.wait_for(tunnel.aopen(), timeout=20.0)
        if kill:
            async with DvtProvider(rsd) as dvt:
                async with ProcessControl(dvt) as control:
                    pid = await control.process_identifier_for_bundle_identifier(bundle_id)
                    if not pid:
                        return False
                    await control.kill(pid)
                    return True
        else:
            async with AppServiceService(rsd) as svc:
                await svc.launch_application(bundle_id, [], kill_existing, False, {})
            return True
    finally:
        try:
            await tunnel.aclose()
        except Exception:
            pass


async def _raw_usb_post(target: Any, port: int, token: str, payload: bytes, timeout: float) -> tuple[int, bytes]:
    sock = await target.connect(port)
    sock.settimeout(timeout)
    try:
        auth_headers = (
            f"Authorization: Bearer {token}\r\nX-Skydive-Password: {token}\r\n"
            if token
            else ""
        )
        req = (
            f"POST /mcp HTTP/1.1\r\n"
            f"Host: 127.0.0.1:{port}\r\n"
            f"{auth_headers}"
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


class _USBBridgeCache:
    """In-memory cache for USB device handle and Skydive bundle ID (no secrets persisted)."""

    def __init__(self) -> None:
        self.device: Any = None
        self.bundle_by_serial: dict[str, str] = {}

    def invalidate_device(self) -> None:
        self.device = None


async def _http_post_usb(
    port: int,
    udid: str,
    token: str,
    payload: bytes,
    timeout: float,
    *,
    bundle_id: str = "",
    auto_wake: bool = True,
    parsed_obj: Any = None,
    cache: _USBBridgeCache | None = None,
) -> tuple[int, bytes]:
    used_cached_dev = False
    if cache is not None and cache.device is not None:
        target = cache.device
        used_cached_dev = True
    else:
        try:
            target = await _find_usb_device(udid)
        except ImportError as exc:
            raise RuntimeError("USB mode requires pymobiledevice3 (pip install pymobiledevice3)") from exc
        if cache is not None:
            cache.device = target

    is_off, wants_close = _is_turn_off_call(parsed_obj)
    try:
        status, body = await _raw_usb_post(target, port, token, payload, timeout)
    except Exception as first_err:
        # If the cached usbmuxd device handle went stale (e.g. cable replug), refresh once.
        if used_cached_dev and cache is not None:
            cache.invalidate_device()
            try:
                target = await _find_usb_device(udid)
                cache.device = target
                status, body = await _raw_usb_post(target, port, token, payload, timeout)
                first_err = None  # type: ignore[assignment]
            except Exception as refreshed_err:
                first_err = refreshed_err

        if first_err is not None:
            if is_off:
                # Already asleep/closed: succeed cleanly without waking Skydive.
                req_id = parsed_obj.get("id") if isinstance(parsed_obj, dict) else None
                msg = "Skydive is already off / asleep (MCP port not listening)."
                return 200, json.dumps(
                    {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {"content": [{"type": "text", "text": msg}], "isError": False},
                    },
                    ensure_ascii=False,
                ).encode("utf-8")

            if not auto_wake:
                raise first_err

            # Fast 2-phase USB CoreDevice wake (never WDA):
            # Phase 1 (1.2s): warm wake (instant when iOS re-binds NWListener on foreground).
            # Phase 2 (6.0s): cold restart (kill_existing=True) if iOS reclaimed the stale socket.
            serial = getattr(target, "serial", "")
            bid = bundle_id.strip() or (cache.bundle_by_serial.get(serial, "") if cache else "")
            if not bid:
                bid = await _discover_skydive_bundle_id(serial, bundle_id)
                if cache is not None and serial:
                    cache.bundle_by_serial[serial] = bid

            last_exc: Exception = first_err
            recovered = False
            for kill_existing, wait_window, poll_step in ((False, 1.2, 0.25), (True, 6.0, 0.30)):
                await _usb_launch_or_kill_skydive(
                    serial, bid, kill=False, kill_existing=kill_existing
                )
                deadline = time.monotonic() + wait_window
                while time.monotonic() < deadline:
                    await asyncio.sleep(poll_step)
                    try:
                        status, body = await _raw_usb_post(target, port, token, payload, timeout)
                        recovered = True
                        break
                    except Exception as exc:
                        last_exc = exc
                if recovered:
                    break
            if not recovered:
                raise RuntimeError(
                    f"Woke Skydive ({bid}) over USB (including cold restart), but MCP port {port} did not become ready: {last_exc}"
                ) from last_exc

    if is_off and wants_close and status == 200:
        try:
            serial = getattr(target, "serial", "")
            bid = bundle_id.strip() or (cache.bundle_by_serial.get(serial, "") if cache else "")
            if not bid:
                bid = await _discover_skydive_bundle_id(serial, bundle_id)
                if cache is not None and serial:
                    cache.bundle_by_serial[serial] = bid
            await asyncio.sleep(0.35)
            await _usb_launch_or_kill_skydive(serial, bid, kill=True)
        except Exception:
            pass

    return status, body


async def _dispatch_request(
    *,
    mode: str,
    fallback_url: str,
    port: int,
    udid: str,
    token: str,
    payload: bytes,
    timeout: float,
    bundle_id: str,
    auto_wake: bool,
    parsed_obj: Any,
    cache: _USBBridgeCache,
) -> tuple[int, bytes]:
    if mode == "url":
        return _http_post_url(fallback_url, token, payload, timeout)
    if mode == "usb":
        return await _http_post_usb(
            port,
            udid,
            token,
            payload,
            timeout,
            bundle_id=bundle_id,
            auto_wake=auto_wake,
            parsed_obj=parsed_obj,
            cache=cache,
        )
    # Auto mode: prefer USB when plugged in, seamlessly fall back to configured Wi-Fi/LAN URL.
    try:
        return await _http_post_usb(
            port,
            udid,
            token,
            payload,
            timeout,
            bundle_id=bundle_id,
            auto_wake=auto_wake,
            parsed_obj=parsed_obj,
            cache=cache,
        )
    except Exception as usb_err:
        if fallback_url:
            return _http_post_url(fallback_url, token, payload, timeout)
        raise usb_err


async def _run_doctor(args: argparse.Namespace) -> int:
    token = resolve_token(args.token, args.token_file, args.password)
    token_source = "none (USB direct)"
    if args.password.strip() or args.token.strip():
        token_source = "cli"
    elif os.environ.get("SKYDIVE_MCP_PASSWORD", "").strip() or os.environ.get("SKYDIVE_MCP_TOKEN", "").strip():
        token_source = "env"
    elif token:
        token_source = "file"

    fallback_url = args.url.strip() or os.environ.get("SKYDIVE_MCP_URL", "").strip()
    report: dict[str, Any] = {
        "auth": token_source,
        "usb_connected": False,
        "usb_port": args.port,
        "usb_port_listening": False,
        "url_configured": bool(fallback_url),
        "skydive_status": None,
    }

    cache = _USBBridgeCache()
    dev = None
    try:
        dev = await _find_usb_device(args.udid)
        report["usb_connected"] = True
        cache.device = dev
        try:
            sock = await dev.connect(args.port)
            sock.close()
            report["usb_port_listening"] = True
        except Exception as exc:
            report["usb_port_error"] = type(exc).__name__
    except Exception as exc:
        report["usb_error"] = str(exc)

    if report["usb_port_listening"] or (report["usb_connected"] and args.wake) or fallback_url:
        probe_payload = json.dumps(
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "skydive_status", "arguments": {}}}
        ).encode("utf-8")
        mode = "url" if args.url.strip() else ("usb" if args.usb else "auto")
        try:
            status, body = await _dispatch_request(
                mode=mode,
                fallback_url=fallback_url,
                port=args.port,
                udid=args.udid,
                token=token,
                payload=probe_payload,
                timeout=min(args.timeout, 15.0),
                bundle_id=args.bundle_id,
                auto_wake=args.wake,
                parsed_obj={"method": "tools/call", "params": {"name": "skydive_status", "arguments": {}}},
                cache=cache,
            )
            if status == 200:
                parsed = json.loads(body.decode("utf-8"))
                txt = parsed.get("result", {}).get("content", [{}])[0].get("text", "")
                try:
                    st = json.loads(txt)
                    report["skydive_status"] = {
                        "signedIn": st.get("signedIn"),
                        "sessionActive": st.get("sessionActive"),
                        "idleSleepSeconds": st.get("idleSleepSeconds"),
                        "mcpAllowLAN": st.get("mcpAllowLAN"),
                    }
                    report["usb_port_listening"] = True
                except Exception:
                    report["skydive_status"] = "ok"
            else:
                report["http_status"] = status
        except Exception as exc:
            report["probe_error"] = str(exc)

    print(json.dumps(report, indent=2, ensure_ascii=False))
    return 0 if (report["usb_connected"] or report["url_configured"]) else 1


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
    assert _is_turn_off_call({"method": "tools/call", "params": {"name": "skydive_set_switch", "arguments": {"enabled": False, "close_app": True}}}) == (True, True)
    assert _is_turn_off_call({"method": "tools/call", "params": {"name": "skydive_set_switch", "arguments": {"enabled": True}}}) == (False, False)
    assert _is_turn_off_call({"method": "tools/call", "params": {"name": "skydive_stop_session", "arguments": {}}}) == (True, False)
    print("skydive-mcp-bridge self-test OK")


def main() -> None:
    args = parse_args()
    if args.self_test:
        _self_test()
        return

    loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)
    try:
        if args.doctor:
            raise SystemExit(loop.run_until_complete(_run_doctor(args)))

        token = resolve_token(args.token, args.token_file, args.password)
        fallback_url = args.url.strip() or os.environ.get("SKYDIVE_MCP_URL", "").strip()
        if args.url.strip():
            mode = "url"
            if not token:
                raise SystemExit(
                    "LAN / --url mode requires your MCP password: pass --password or set SKYDIVE_MCP_PASSWORD."
                )
        elif args.usb:
            mode = "usb"
        else:
            mode = "auto"

        cache = _USBBridgeCache()
        stdin = sys.stdin.buffer
        stdout = sys.stdout.buffer

        for raw_line in stdin:
            line = raw_line.strip()
            if not line:
                continue
            req_id: Any = None
            is_notification = False
            parsed_obj: Any = None
            try:
                obj = json.loads(line.decode("utf-8"))
                if isinstance(obj, dict):
                    parsed_obj = obj
                    if "id" in obj:
                        req_id = obj["id"]
                    else:
                        is_notification = True
            except Exception:
                pass

            try:
                status, body = loop.run_until_complete(
                    _dispatch_request(
                        mode=mode,
                        fallback_url=fallback_url,
                        port=args.port,
                        udid=args.udid,
                        token=token,
                        payload=line,
                        timeout=args.timeout,
                        bundle_id=args.bundle_id,
                        auto_wake=not args.no_auto_wake,
                        parsed_obj=parsed_obj,
                        cache=cache,
                    )
                )
            except Exception as exc:
                if not is_notification:
                    stdout.write(_rpc_error(req_id, -32000, f"Skydive MCP transport error: {exc}") + b"\n")
                    stdout.flush()
                continue

            if is_notification or status in (202, 204) or not body.strip():
                continue

            if status == 401:
                stdout.write(
                    _rpc_error(
                        req_id,
                        -32001,
                        "Unauthorized: set your MCP password with --password / SKYDIVE_MCP_PASSWORD, "
                        "or turn off 'Require password on USB' in Skydive Settings.",
                    )
                    + b"\n"
                )
                stdout.flush()
                continue

            # Normalize to single-line NDJSON for MCP stdio clients.
            try:
                parsed = json.loads(body.decode("utf-8"))
                stdout.write(json.dumps(parsed, ensure_ascii=False).encode("utf-8") + b"\n")
            except Exception:
                stdout.write(_rpc_error(req_id, -32002, f"Unexpected HTTP {status} from Skydive MCP server.") + b"\n")
            stdout.flush()
    finally:
        loop.close()


if __name__ == "__main__":
    main()
