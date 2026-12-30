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
  python3 Scripts/skydive-mcp-bridge.py --usb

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
        help="MCP password from Skydive -> Settings -> MCP Server (or $SKYDIVE_MCP_PASSWORD). Only required for LAN / Wi-Fi connections.",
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
    if name == "skydive_direct_disconnect":
        return True, bool(args.get("close_app", False))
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
    deadline: float,
    kill_existing: bool = False,
) -> bool:
    """Wakes/launches or terminates Skydive over USB CoreDevice RSD (never uses WDA)."""
    from pymobiledevice3.remote.userspace_tunnel import UserspaceRsdTunnel
    from pymobiledevice3.remote.core_device.app_service import AppServiceService
    from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
    from pymobiledevice3.services.dvt.instruments.process_control import ProcessControl

    tunnel = UserspaceRsdTunnel(serial=udid or None)
    try:
        rsd = await asyncio.wait_for(tunnel.aopen(), timeout=min(20.0, _usb_time_left(deadline)))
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


class _USBConnectError(RuntimeError):
    """No request bytes were sent to Skydive."""


class _USBPortClosedError(_USBConnectError):
    """Confirmed pre-send port refusal on a connected USB iPhone."""


class _USBRequestOutcomeUnknown(RuntimeError):
    """A submitted request must not be replayed over USB or Wi-Fi."""


class _USBDeadlineExceeded(TimeoutError):
    """The overall USB budget elapsed before starting another operation."""


def _usb_time_left(deadline: float) -> float:
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise _USBDeadlineExceeded("Skydive USB recovery deadline elapsed")
    return remaining


async def _usb_bounded(deadline: float, operation, /, *args, **kwargs):
    remaining = _usb_time_left(deadline)
    task = asyncio.create_task(operation(*args, **kwargs))
    try:
        done, _ = await asyncio.wait({task}, timeout=remaining)
        if done:
            return task.result()
        raise _USBDeadlineExceeded("Skydive USB recovery deadline elapsed")
    finally:
        if not task.done():
            # Cancellation still closes the tunnel, but a slow close must not
            # extend the MCP request's deadline.
            task.cancel()
            task.add_done_callback(lambda finished: None if finished.cancelled() else finished.exception())


_USB_PING = b'{"jsonrpc":"2.0","id":0,"method":"ping"}'
_FAST_RPC_METHODS = frozenset({"initialize", "notifications/initialized", "tools/list", "ping"})
_FAST_TOOLS = frozenset({
    "skydive_status", "skydive_get_replies", "skydive_screenshot",
    "skydive_pause", "skydive_resume", "skydive_set_settings",
})


def _is_fast_request(obj: Any) -> bool:
    method = obj.get("method") if isinstance(obj, dict) else None
    if method == "tools/call":
        name, _ = _inspect_switch_call(obj)
        return name in _FAST_TOOLS
    return isinstance(method, str) and method in _FAST_RPC_METHODS


async def _raw_usb_post(target: Any, port: int, token: str, payload: bytes, timeout: float) -> tuple[int, bytes]:
    deadline = time.monotonic() + timeout
    try:
        sock = await asyncio.wait_for(target.connect(port), timeout=min(timeout, 2.0))
    except Exception as exc:
        if isinstance(exc, ConnectionRefusedError) or type(exc).__name__ == "ConnectionFailedError":
            raise _USBPortClosedError(str(exc) or f"USB port {port} refused connection") from exc
        raise _USBConnectError(str(exc) or "USB connection timed out") from exc

    def set_remaining_timeout() -> None:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("Timed out waiting for Skydive over USB")
        sock.settimeout(remaining)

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
        try:
            set_remaining_timeout()
        except TimeoutError as exc:
            raise _USBConnectError(str(exc)) from exc
        sock.sendall(req)
        chunks = []
        while True:
            set_remaining_timeout()
            chunk = sock.recv(65536)
            if not chunk:
                break
            chunks.append(chunk)
        return _parse_http_response(b"".join(chunks))
    finally:
        sock.close()


class _USBBridgeCache:
    """In-memory USB device, bundle ID, and recent MCP responsiveness."""

    def __init__(self) -> None:
        self.device: Any = None
        self.bundle_by_serial: dict[str, str] = {}
        self.last_ok_monotonic: float | None = None

    def invalidate_device(self) -> None:
        self.device = None
        self.last_ok_monotonic = None


async def _http_post_usb(
    port: int,
    udid: str,
    token: str,
    payload: bytes,
    deadline: float,
    *,
    bundle_id: str = "",
    auto_wake: bool = True,
    parsed_obj: Any = None,
    cache: _USBBridgeCache | None = None,
) -> tuple[int, bytes]:
    if cache is None:
        cache = _USBBridgeCache()
    used_cached_dev = cache.device is not None
    target = cache.device
    if target is None:
        try:
            target = await _usb_bounded(deadline, _find_usb_device, udid)
        except ImportError as exc:
            raise RuntimeError("USB mode requires pymobiledevice3 (pip install pymobiledevice3)") from exc
        cache.device = target

    async def post(data: bytes, request_deadline: float) -> tuple[int, bytes]:
        nonlocal target, used_cached_dev
        try:
            status, body = await _raw_usb_post(target, port, token, data, _usb_time_left(request_deadline))
        except _USBConnectError:
            cache.invalidate_device()
            if not used_cached_dev:
                raise
            # Replugging can stale the cached handle. Refresh only if no bytes
            # could have reached the app, never after a response timeout.
            used_cached_dev = False
            try:
                target = await _usb_bounded(request_deadline, _find_usb_device, udid)
            except Exception as exc:
                raise _USBConnectError(str(exc)) from exc
            cache.device = target
            try:
                status, body = await _raw_usb_post(target, port, token, data, _usb_time_left(request_deadline))
            except _USBConnectError:
                cache.invalidate_device()
                raise
        except Exception:
            cache.last_ok_monotonic = None
            raise
        if status in (200, 202, 401):
            cache.last_ok_monotonic = time.monotonic()
        return status, body

    async def app_identity() -> tuple[str, str]:
        serial = getattr(target, "serial", "")
        bid = bundle_id.strip() or cache.bundle_by_serial.get(serial, "")
        if not bid:
            bid = await _usb_bounded(deadline, _discover_skydive_bundle_id, serial, bundle_id)
            if serial:
                cache.bundle_by_serial[serial] = bid
        return serial, bid

    async def ping(probe_deadline: float) -> None:
        status, _ = await post(_USB_PING, min(probe_deadline, time.monotonic() + 2.0))
        if status not in (200, 401):
            raise RuntimeError(f"USB MCP ping returned HTTP {status}")

    async def wake(first_err: Exception) -> None:
        serial, bid = await app_identity()
        last_exc = first_err
        # A backgrounded app can accept TCP but not answer HTTP. Probe only with
        # ping during warm wake and cold restart, never with the original call.
        for kill_existing, wait_window, poll_step in ((False, 1.2, 0.25), (True, 6.0, 0.30)):
            now = time.monotonic()
            if now >= deadline:
                break
            # Don't let a stalled warm launch eat the cold-restart budget.
            phase_deadline = deadline if kill_existing else now + min(6.0, (deadline - now) / 2)
            try:
                await _usb_bounded(phase_deadline, _usb_launch_or_kill_skydive, serial, bid,
                                   kill=False, deadline=phase_deadline, kill_existing=kill_existing)
            except Exception as exc:
                last_exc = exc
                continue
            poll_deadline = min(phase_deadline, time.monotonic() + wait_window)
            while time.monotonic() < poll_deadline:
                await asyncio.sleep(min(poll_step, poll_deadline - time.monotonic()))
                try:
                    await ping(poll_deadline)
                    return
                except Exception as exc:
                    last_exc = exc
        raise RuntimeError(
            f"Woke Skydive ({bid}) over USB (including cold restart), but MCP port {port} did not become ready: {last_exc}"
        ) from last_exc

    is_off, wants_close = _is_turn_off_call(parsed_obj)
    if is_off:
        try:
            status, body = await post(payload, min(deadline, time.monotonic() + 3.0))
        except _USBPortClosedError:
            # Confirmed pre-send port refusal on a connected iPhone: app is already off / asleep.
            req_id = parsed_obj.get("id")
            msg = "Skydive is already off / asleep (MCP port not listening)."
            return 200, json.dumps({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {"content": [{"type": "text", "text": msg}], "isError": False},
            }, ensure_ascii=False).encode("utf-8")
        except (_USBConnectError, _USBDeadlineExceeded):
            raise
        except Exception as exc:
            raise _USBRequestOutcomeUnknown(
                f"No response to USB stop request; Skydive may have received it: {exc}"
            ) from exc
        if wants_close and status == 200:
            try:
                serial, bid = await app_identity()
                await asyncio.sleep(min(0.35, _usb_time_left(deadline)))
                await _usb_bounded(deadline, _usb_launch_or_kill_skydive, serial, bid, kill=True, deadline=deadline)
                cache.last_ok_monotonic = None
            except Exception:
                pass
        return status, body

    if _is_fast_request(parsed_obj):
        if auto_wake:
            try:
                return await post(payload, min(deadline, time.monotonic() + 3.0))
            except Exception as exc:
                await wake(exc)
        return await post(payload, deadline)

    if auto_wake:
        try:
            await ping(deadline)
        except Exception as exc:
            await wake(exc)

    async def submit() -> tuple[int, bytes]:
        try:
            return await post(payload, deadline)
        except (_USBConnectError, _USBDeadlineExceeded):
            raise
        except Exception as exc:
            raise _USBRequestOutcomeUnknown(
                f"No response to USB request; Skydive may have received it: {exc}"
            ) from exc

    try:
        return await submit()
    except _USBConnectError as exc:
        if not auto_wake:
            raise
        await wake(exc)
        return await submit()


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
    # Mount/control calls must finish well before the MCP client's mount timeout.
    deadline = time.monotonic() + (min(timeout, 22.0) if _is_fast_request(parsed_obj) else timeout)
    try:
        return await _http_post_usb(
            port,
            udid,
            token,
            payload,
            deadline,
            bundle_id=bundle_id,
            auto_wake=auto_wake,
            parsed_obj=parsed_obj,
            cache=cache,
        )
    except _USBRequestOutcomeUnknown:
        raise
    except Exception:
        if mode == "auto" and fallback_url:
            return _http_post_url(fallback_url, token, payload, _usb_time_left(deadline))
        raise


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
    assert _is_turn_off_call({"method": "tools/call", "params": {"name": "skydive_direct_disconnect", "arguments": {}}}) == (True, False)
    assert _is_turn_off_call({"method": "tools/call", "params": {"name": "skydive_direct_disconnect", "arguments": {"close_app": True}}}) == (True, True)

    from types import SimpleNamespace
    from unittest.mock import AsyncMock, patch

    module = sys.modules[__name__]

    async def check_usb() -> None:
        probe = {"jsonrpc": "2.0", "id": 1, "method": "tools/list"}
        prompt = {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                  "params": {"name": "skydive_send_prompt", "arguments": {"prompt": "Synthetic prompt"}}}
        probe_bytes = json.dumps(probe).encode()
        prompt_bytes = json.dumps(prompt).encode()
        cache = _USBBridgeCache()
        cache.device = SimpleNamespace(serial="")
        clock = 100.0

        async def advance_clock(delay: float) -> None:
            nonlocal clock
            clock += delay

        async def dispatch(obj, payload, bundle_id="com.example.skydive"):
            return await _dispatch_request(mode="auto", fallback_url="http://192.0.2.10:47892/mcp",
                                           port=47892, udid="", token="", payload=payload, timeout=160,
                                           bundle_id=bundle_id, auto_wake=True, parsed_obj=obj, cache=cache)

        async def post_probe(target, port, token, data, timeout):
            if launch.await_count == 0 and data == probe_bytes:
                await advance_clock(timeout)
                raise TimeoutError("suspended")
            return (401 if data == _USB_PING else 200), b"{}"

        async def post_prompt(target, port, token, data, timeout):
            if data == _USB_PING:
                if launch.await_count == 0 or not launch.call_args.kwargs["kill_existing"]:
                    await advance_clock(timeout)
                    raise TimeoutError("suspended")
                return 200, b"{}"
            raise TimeoutError("app accepted the prompt but did not reply")

        launch = AsyncMock()
        raw = AsyncMock(side_effect=post_probe)
        with (
            patch.object(module, "time", SimpleNamespace(monotonic=lambda: clock)),
            patch.object(asyncio, "sleep", side_effect=advance_clock),
            patch.object(module, "_raw_usb_post", raw),
            patch.object(module, "_usb_launch_or_kill_skydive", launch),
            patch.object(module, "_find_usb_device", AsyncMock(return_value=cache.device)),
            patch.object(module, "_discover_skydive_bundle_id", AsyncMock(return_value="com.example.skydive")) as discover,
            patch.object(module, "_http_post_url") as wifi,
        ):
            status, _ = await dispatch(probe, probe_bytes)
            assert status == 200 and cache.last_ok_monotonic == clock
            assert [call.args[-2] for call in raw.call_args_list] == [probe_bytes, _USB_PING, probe_bytes]
            assert raw.call_args_list[0].args[-1] == 3.0
            assert 0 < raw.call_args_list[1].args[-1] <= 2.0
            assert raw.call_args.args[-1] == 122.0 - clock
            assert [call.kwargs["kill_existing"] for call in launch.call_args_list] == [False]

            # Even a just-observed response doesn't replace the prompt liveness probe.
            raw.reset_mock()
            launch.reset_mock()
            raw.side_effect = post_prompt
            try:
                await dispatch(prompt, prompt_bytes)
            except _USBRequestOutcomeUnknown:
                pass
            else:
                raise AssertionError("An unanswered prompt should report an unknown outcome")
            assert [call.args[-2] for call in raw.call_args_list] == [_USB_PING, _USB_PING, _USB_PING, prompt_bytes]
            assert raw.call_args_list[0].args[-1] == 2.0
            assert [call.kwargs["kill_existing"] for call in launch.call_args_list] == [False, True]
            wifi.assert_not_called()

            # A refusal before sending can wake and retry, even after ping succeeded.
            raw.reset_mock(side_effect=True)
            launch.reset_mock()
            raw.side_effect = [(200, b"{}"), _USBConnectError("asleep"), _USBConnectError("asleep"),
                               (200, b"{}"), (202, b"")]
            status, _ = await dispatch(prompt, prompt_bytes)
            assert status == 202 and cache.last_ok_monotonic == clock
            assert [call.args[-2] for call in raw.call_args_list] == [
                _USB_PING, prompt_bytes, prompt_bytes, _USB_PING, prompt_bytes,
            ]
            assert [call.kwargs["kill_existing"] for call in launch.call_args_list] == [False]
            wifi.assert_not_called()

            # Slow discovery and both launch phases leave only the unused mount budget for retry.
            start = clock

            async def slow_discovery(*_args):
                await advance_clock(4.0)
                return "com.example.skydive"

            async def slow_launch(*_args, deadline, kill_existing, **_kwargs):
                if not kill_existing:
                    await advance_clock(deadline - clock)
                    raise TimeoutError("warm launch stalled")
                await advance_clock(deadline - clock - 0.75)

            async def budgeted_post(target, port, token, data, timeout):
                assert clock + timeout <= start + 22.0
                if data == probe_bytes:
                    await advance_clock(timeout)
                    if launch.await_count == 0:
                        raise TimeoutError("suspended")
                return 200, b"{}"

            cache.device = SimpleNamespace(serial="")
            discover.side_effect = slow_discovery
            launch.reset_mock()
            launch.side_effect = slow_launch
            raw.reset_mock()
            raw.side_effect = budgeted_post
            assert (await dispatch(probe, probe_bytes, bundle_id=""))[0] == 200
            assert [call.kwargs["kill_existing"] for call in launch.call_args_list] == [False, True]
            assert 0 < raw.call_args.args[-1] < 1.0
            assert clock - start == 22.0
            wifi.assert_not_called()

    asyncio.run(check_usb())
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

            if is_notification:
                continue

            if status == 401:
                stdout.write(
                    _rpc_error(
                        req_id,
                        -32001,
                        "Unauthorized: LAN / Wi-Fi connections require your MCP password (--password / SKYDIVE_MCP_PASSWORD). "
                        "If connecting over USB, update Skydive on your iPhone so loopback USB connects without a password.",
                    )
                    + b"\n"
                )
                stdout.flush()
                continue

            if status in (202, 204) or not body.strip():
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
