#!/usr/bin/env python3
"""Patch this repository into a free-account (Personal Team) build.

A free Apple ID cannot sign the Network Extensions / Packet Tunnel
capability, so this variant:
  * removes the embedded GlideTunnel packet-tunnel extension target,
  * removes the host app's Network Extension entitlement,
  * skips starting the embedded tunnel at runtime and relies on an external
    loopback VPN app (such as LocalDevVPN) providing the 10.7.0.1 route,
  * sets PROBE_BUNDLE_ID to a configurable identifier (default:
    com.example.skydive) so free signing tools keep a predictable bundle ID
    and BGTaskSchedulerPermittedIdentifiers derives cleanly from it.
"""

import argparse
import os
import pathlib
import re
import sys


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "root",
        nargs="?",
        default=".",
        help="Path to the repository root (default: current directory)",
    )
    parser.add_argument(
        "--bundle-id",
        default=os.environ.get("PROBE_BUNDLE_ID", "com.example.skydive"),
        help="Target CFBundleIdentifier (default: $PROBE_BUNDLE_ID or com.example.skydive)",
    )
    return parser.parse_args()


def validate_bundle_id(bundle_id: str) -> str:
    bundle_id = bundle_id.strip()
    if not re.fullmatch(r"[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+", bundle_id):
        raise SystemExit(f"invalid bundle identifier: {bundle_id!r}")
    return bundle_id


def edit(root: pathlib.Path, relpath: str, transform) -> None:
    path = root / relpath
    text = path.read_text(encoding="utf-8")
    new = transform(text)
    if new == text:
        raise SystemExit(f"patch made no change to {relpath}")
    with path.open("w", encoding="utf-8", newline="\n") as fh:
        fh.write(new)
    print(f"patched {relpath}")


def must_replace(text: str, old: str, new: str, label: str) -> str:
    if old not in text:
        raise SystemExit(f"expected text not found: {label}")
    return text.replace(old, new, 1)


def patch_project(text: str) -> str:
    lines = text.splitlines(keepends=True)
    out, skipping, removed = [], False, 0
    for line in lines:
        if line == "  GlideTunnel:\n":
            skipping, removed = True, removed + 1
            continue
        if skipping and line == "  SkydiveActivity:\n":
            skipping = False
        if not skipping:
            out.append(line)
    if removed != 1 or skipping:
        raise SystemExit(f"GlideTunnel target block not removed (removed={removed})")
    text = "".join(out)
    text = must_replace(
        text,
        "      - target: GlideTunnel\n        embed: true\n",
        "",
        "GlideTunnel dependency",
    )
    text = must_replace(
        text,
        "        CODE_SIGN_ENTITLEMENTS: Templates/EmbeddedTunnel/Host.entitlements\n",
        "",
        "host entitlements",
    )
    if "GlideTunnel" in text or "Host.entitlements" in text:
        raise SystemExit("project.yml still references the embedded tunnel")
    return text


def patch_setup(text: str) -> str:
    text = must_replace(
        text,
        '            do { try await model.localConnection.connect(displayName:"Skydive") }\n'
        "            catch {\n"
        '                if !Task.isCancelled { fail(String(localized: "Allow Skydive to add a VPN configuration. If another VPN is active, pause it first.", bundle: .skydive, locale: .skydive)) }\n'
        "                return\n"
        "            }\n",
        "            // Free-account build: the tunnel comes from LocalDevVPN,\n"
        "            // which the user connects before starting setup.\n",
        "setup tunnel connect",
    )
    text = must_replace(
        text,
        "else if model.localConnection.status == .connected && model.initialized && !model.hasSession {",
        "else if model.initialized && !model.hasSession {",
        "setup onAppear tunnel status",
    )
    text = must_replace(
        text,
        'item("shield",String(localized: "VPN configuration", bundle: .skydive, locale: .skydive),String(localized: "Tap Allow to connect Skydive to this phone. This can replace another active VPN. Your regular internet traffic stays outside Skydive.", bundle: .skydive, locale: .skydive))',
        'item("shield",String(localized: "LocalDevVPN", bundle: .skydive, locale: .skydive),String(localized: "Open LocalDevVPN and tap Connect before you continue. Keep it connected while Skydive controls this iPhone.", bundle: .skydive, locale: .skydive))',
        "setup VPN instructions",
    )
    return text


def main() -> None:
    args = parse_args()
    root = pathlib.Path(args.root).resolve()
    bundle_id = validate_bundle_id(args.bundle_id)

    edit(root, "project.yml", patch_project)
    edit(
        root,
        "Config/Project.xcconfig",
        lambda t: must_replace(
            t,
            "PROBE_BUNDLE_ID = com.raynan.celluse",
            f"PROBE_BUNDLE_ID = {bundle_id}",
            "bundle id",
        ),
    )
    edit(
        root,
        "Examples/CellUseDemo/GlideReconnect.swift",
        lambda t: must_replace(
            t,
            '        do { try await localConnection.connect(displayName:"Skydive") }\n'
            "        catch { try Task.checkCancellation(); throw GlideReconnectError.tunnel }\n",
            "        // Free-account build: LocalDevVPN must already be connected;\n"
            "        // it provides the 10.7.0.1 route this app targets.\n",
            "reconnect tunnel connect",
        ),
    )
    edit(root, "Examples/CellUseDemo/PhoneSetup.swift", patch_setup)
    print(f"free-account patch complete (bundle_id={bundle_id})")


if __name__ == "__main__":
    main()
