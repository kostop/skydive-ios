<div align="center">
  <img src="Docs/Brand/skydive.webp" width="100%" alt="Skydive for iOS — Modified Build">
  <br><br>
  <strong>iOS 27</strong> &nbsp; · &nbsp; Swift 6 &nbsp; · &nbsp; SwiftUI &nbsp; · &nbsp; Metal &nbsp; · &nbsp; WebRTC
  <br><br>
  <a href="#safety-risks--安全风险">Safety Risks / 安全风险</a> &nbsp; · &nbsp;
  <a href="#what-changed-vs-upstream--改版内容">What Changed</a> &nbsp; · &nbsp;
  <a href="#build--构建方式">Build</a> &nbsp; · &nbsp;
  <a href="#first-session">First Session</a> &nbsp; · &nbsp;
  <a href="#credits">Credits</a>
</div>

<br>

> [!CAUTION]
> ## Safety Risks / 安全风险
>
> **请先阅读安全风险再安装或使用 / Read carefully before building or running this modified client.**
>
> 1. **Phone Data Exposure（手机隐私数据暴露）**
>    - Starting a live session streams your **entire iPhone screen** (screenshots/video frames) and **microphone audio** directly to **OpenAI / ChatGPT** (and vision-mode experiments send full screenshots and commands to the configured OpenAI API endpoint).
>    - Screen frames and audio can expose **chats, SMS, photos, contacts, notifications, account details, verification codes (OTP), locations, and payment information**.
>    - **HTTPS / WebRTC transport encryption does NOT hide this data** from OpenAI or any external model provider / cloud service you connect to.
>    - Screenshots, recordings, previews, accessibility trees, OCR and task context may also reach enabled MCP clients, their cloud hosts and external model providers. Redaction is incomplete. Keep secrets out of chat, logs and Git; `.private/` is local only.
> 2. **Elevated Action Risks in This Modified Build（本改版移除了客户端安全拦截，风险显著提高）**
>    - Compared with upstream `JuanQuenga/skydive-ios`, this modified build **disables client-side `computer.safety.*` blocking**, **auto-approves `computer.confirm` prompts**, removes tap edge margins, removes 3-action caps and pre-start confirmation prompts, enables IME-free direct Unicode/Chinese/Emoji keyboard injection (`SkydiveKeyboard.appex`) and multiline/Return/Tab/hotkey input, allows launching arbitrary iOS bundle IDs, URLs, and Shortcuts, and includes an **embedded MCP Server** (`Settings → MCP Server`, enabled on loopback by default; local connections do not require a password). If you enable LAN MCP access, any client on that network holding the Bearer token can trigger autonomous phone actions, read replies, and capture screenshots over plain HTTP on the local network.
>    - Actual harms include **accidental message sending, unauthorized payments or orders, data deletion, unintended account or system-setting changes, prompt injection from untrusted on-screen content (messages, web pages, notifications), credential theft, and runaway actions**.
>    - **Pausing, disconnecting, or stopping a session cannot undo actions already executed on the phone.** Server-side model/platform policies (such as OpenAI's own backend refusal rules) are outside client control and do not guarantee safety either.
> 3. **Precautions（使用防护建议）**
>    - Prefer a **dedicated, non-sensitive test iPhone** rather than a primary device containing banking, work, or private chats.
>    - Prefer manual approval. Smart or automatic approval can permit unintended actions; timeout cannot undo them. Treat all on-screen instructions as untrusted. Restrict remote clients and credentials: unauthorized remote control can compromise your accounts. The MCP listener defaults to loopback, not a trusted identity; disable it when not needed. LAN HTTP is not encrypted.
>    - **Disable sensitive notification previews** on Lock Screen / banners, supervise every session actively, and pause or stop before viewing passwords, verification codes, banking apps, or private conversations.
>    - Restrict access to your ChatGPT account, Apple signing credentials, and DeviceHub pairing records; **never commit personal configs, tokens, certificates, pairing files, or device identifiers to Git** (keep `Config/Local.xcconfig`, `*.mobiledevicepairing`, `*.p12`, `*.mobileprovision`, and `.env` untracked).
> 4. **Tested Device Scope（已测与未验证设备范围）**
>    - Real-device verification for this modified build has only been performed on **iPhone Air / iOS 27.3** (unsigned free-account IPA signed via `iLoader` with `SkydiveKeyboard.appex` preserved, paired over external `LocalDevVPN`): verified installation, launch, `SkydiveKeyboard` `127.0.0.1` local insert, and cross-app background MRU `Ctrl+Space` auto-switching from Simplified Chinese Shuangpin + WeChat Input with direct Chinese/English/Emoji insertion.
>    - **Other iPhone models and iOS versions are unverified.** Upstream DeviceHub / Xcode 27 requirements mandate a physical iPhone running **iOS 27+** with **Developer Mode** enabled; do not assume compatibility with iOS 17–26 or untested iOS 27 builds.

---

> [!NOTE]
> **Modified unofficial iOS client · Based on `JuanQuenga/skydive-ios` v0.30.0 (Build 76, commit `1045601`)**
>
> This repository is an independent fork/modification of [`JuanQuenga/skydive-ios`](https://github.com/JuanQuenga/skydive-ios) under the Apache License 2.0. It has no affiliation with or endorsement from OpenAI, Apple, or the upstream author. It requires a ChatGPT account with Skydive access, and upstream OpenAI protocol changes can break sign-in or live sessions at any time.

## What Changed vs Upstream / 改版内容

This fork removes client-side UI/input/confirmation restrictions in `JuanQuenga/skydive-ios` (`10456012c84261a648005dc594c07bde4c5a5370`) while keeping crash/malformed-input checks and the listening-screen self-tap guard so Skydive does not accidentally tap its own Stop/Pause buttons.

### Summary of Client-Side Modifications (18 source/test files)

| Area | Files | Changes |
|---|---|---|
| **Built-in Streamable HTTP MCP Server & Text Prompts** | `Sources/CellUse/MCPProtocol.swift`<br>`Examples/CellUseDemo/SkydiveMCPServer.swift`<br>`Examples/CellUseDemo/GlideLive.swift`<br>`Examples/CellUseDemo/GlideAccount.swift`<br>`Examples/CellUseDemo/GlideHome.swift`<br>`Scripts/skydive-mcp-bridge.py` | Added a standards-compliant Streamable HTTP MCP server (`POST /mcp`, JSON-RPC 2.0, `2025-03-26`, off by default, loopback-only `127.0.0.1:47892` by default with optional LAN toggle and Keychain-stored 256-bit Bearer token). Supports initial `session.input` and mid-session `input.text.append` typed prompts, `session.created` / `input.accepted` tracking, muted-mic text sessions, 8 MCP tools (`skydive_send_prompt`, `skydive_status`, `skydive_start_session`, `skydive_stop_session`, `skydive_pause`, `skydive_resume`, `skydive_get_replies`, `skydive_screenshot`), an in-app text prompt bar, and a desktop stdio/USB bridge (`Scripts/skydive-mcp-bridge.py`). |
| **Unified Idle Auto-Sleep** | `Sources/CellUse/IdleSleepPolicy.swift`<br>`Tests/CellUseTests/IdleSleepPolicyTests.swift`<br>`Examples/CellUseDemo/GlideLive.swift`<br>`Examples/CellUseDemo/GlideHome.swift`<br>`Runtime/Sources/CellUseRuntime/KeyboardBridge.swift` | Automatically stops the live WebRTC session, microphone capture, and phone-control tunnel after configurable inactivity (default 5 minutes; **Settings → Auto-Sleep**: Off / 3 / 5 / 10 / 15 / 30 min) across voice speech energy, MCP prompts/control, in-app keyboard typing, and `SkydiveKeyboard` writes; leaves the lightweight MCP Server listening so a new MCP prompt can wake it again. |
| **IME-Free Direct Unicode Keyboard Extension** | `Examples/SkydiveKeyboard/KeyboardViewController.swift`<br>`Config/Keyboard.plist`<br>`Runtime/Sources/CellUseRuntime/KeyboardBridge.swift`<br>`project.yml` | Added bundled `SkydiveKeyboard.appex` (`UIInputViewController`, `RequestsOpenAccess=true`, no App Group required) connected to the host app over IPv4 loopback (`127.0.0.1:47891`, NDJSON). Injects arbitrary Chinese, English, Emoji, and multi-line text directly via `textDocumentProxy.insertText(_:)`—completely immune to Shuangpin, Wubi, Pinyin, Sogou, or WeChat IMEs, without touching `UIPasteboard` or switching foreground apps. Includes a built-in **Settings → Skydive Keyboard** setup guide & live tester. |
| **Core Action & Input Protocol** | `Sources/CellUse/PhoneAgent.swift`<br>`Sources/CellUse/PhoneInputDelivery.swift`<br>`Sources/CellUse/PhoneActionRunner.swift`<br>`Runtime/Sources/CellUseRuntime/CellUseRuntime.swift` | Added `PhoneKey`, `PhoneKeyModifiers`, `PhoneButton`, `multiTap`, `longPress`, `key`, `shortcut`, and `button` actions, and unified `.insertText(String)` delivery. `CellUseRuntime.deliverText` sends directly through `SkydiveKeyboardBridge` if active, otherwise auto-cycles installed keyboards via MRU-aware `Ctrl+Space` (holding `Ctrl` while pulsing `Space` 1–5 times), with automatic ASCII HID / clipboard fallback for password fields or before keyboard setup. Raised text payload cap to 32,768 UTF-8 bytes, swipe duration to `0.05...5.0s`, and `PhoneActionRunner.Configuration.valid` upper bounds to `1000` / `2000`. |
| **Rust Bridge, HID Modifier Timing & Arbitrary App Launch** | `Patches/quick-launch.rs`<br>`Examples/CellUseDemo/SkydiveBridge.h`<br>`Scripts/build-glide-pairing.sh`<br>`Examples/CellUseDemo/AppLink.swift` | Fixed `DeviceHubFFI` HID modifier sequencing so `Command`/`Control`/`Option`/`Shift` press down before the key edge and release after the key edge (fixing `Cmd+V`, `Cmd+A`, `Ctrl+Space`, etc., and supporting repeated `Space` pulses while `Ctrl` stays held for iOS MRU keyboard switching). Added `skydive_launch_bundle(const char *)` for arbitrary iOS bundle IDs plus Shortcuts/URLs via `AppLink`, and relaxed `png_input_command_allowed` for all `HardwareButton`/`Rotate`/`ReleaseAllInput` commands. |
| **Live Command Decoder** | `Examples/CellUseDemo/GlideCommands.swift` | Removed 5.5%/95% edge click rejection (clamped finite points to screen bounds); added multi-click (`count` 1..5), right-click -> long-press, modifier `hold`/`release`, `computer.press` modifiers & repeat counts, system/combo `computer.hotkey`, hardware buttons (excluding `lock`), and arbitrary `[[skydive:...]]` bundle IDs / 40+ common app aliases / Shortcuts / URLs. Kept only the listening-screen self-tap guard. |
| **Session Loop & Safety/Confirm Handling** | `Examples/CellUseDemo/GlideLive.swift`<br>`Examples/CellUseDemo/GlideAccount.swift` | Disabled client-side `computer.safety.*` blocking and auto-approved `computer.confirm`; removed permanent `failedLaunches` blacklisting; prevented non-fatal post-connect `error` events from terminating an active session; raised `wait`/`sleep` cap to `10s`; removed client system-prompt prohibitions on sending, ordering, permissions, links, and shortcuts while documenting direct Unicode input via `SkydiveKeyboard` and arbitrary `[[skydive:...]]`. |
| **App UI & On-Device Runner Limits** | `Examples/CellUseDemo/GlideAgent.swift`<br>`Examples/CellUseDemo/GlidePanel.swift`<br>`Examples/CellUseDemo/GlideHome.swift`<br>`Examples/CellUseDemo/OnDeviceAgentRun.swift` | Removed the 3-action cap and 6% tap margins in the local vision runner, removed extra pre-start confirmation alerts, defaulted `shareConsent` and `alarmRoutine` to `true`, and raised `OnDeviceAgentRun` Glide limits to 100 actions / 300s. |
| **Free-Account (LocalDevVPN) Build Support** | `Scripts/patch-free-account.py`<br>`.github/workflows/build-free-ipa.yml` | Added optional free Apple ID patching (removes embedded `GlideTunnel` extension and Network Extension entitlement so Personal Team accounts can sign the IPA and route via external `LocalDevVPN`) and a ready-to-run `xcode-27` GitHub Actions workflow. |
| **Unit Tests** | `Tests/CellUseTests/PhoneInputTests.swift`<br>`Tests/CellUseTests/MCPProtocolTests.swift`<br>`Runtime/Tests/CellUseRuntimeTests/CellUseRuntimeTests.swift` | Updated Swift Testing assertions for unified `.insertText`, relaxed limits, multi-tap, and keyboard shortcuts; added pure-Swift MCP HTTP/Bearer/JSON-RPC tests (`MCPProtocolTests.swift`); and added a real `127.0.0.1` loopback TCP end-to-end test for `SkydiveKeyboardBridge` and ASCII HID fallback. |

> [!NOTE]
> - `Scripts/build-macos.sh` runs `python3 Scripts/test-bootstrap.py`, `swift test`, and `swift test --package-path Runtime` (all updated and verified). Upstream's optional `Scripts/test-live.sh` still reflects upstream's stricter command-rejection assertions.
> - Only client-side restrictions are modified here; OpenAI's server-side model behavior and backend safety policies still apply on the server side.

---

## Build / 构建方式

### Option A: Download Pre-Built or Cloud-Build Unsigned Free-Account IPA (No Mac Required)

If you use a **free Apple ID (Personal Team)** that cannot sign Network Extensions (`GlideTunnel`):

1. **Quick download**: Grab `Skydive-unlocked-free-unsigned.ipa` and `SHA256SUMS` from this repository's **Releases** page (built with generic `CFBundleIdentifier=com.example.skydive`), **or** build your own custom bundle ID via **Actions → Build free-account unsigned IPA** (`.github/workflows/build-free-ipa.yml`):
   - `bundle_id`: Defaults to `com.example.skydive`. Choose your own reverse-DNS bundle ID, or **reuse the exact bundle ID of your previously installed free-account build** to upgrade in place without losing Keychain sign-in or DeviceHub pairing.
   - `publish_release`: Optional toggle to publish the built IPA as a GitHub Release.
2. Sideload and sign `Skydive-unlocked-free-unsigned.ipa` onto your iOS 27 iPhone (for example with `iLoader`, `AltStore`, or `SideStore`).
   - Do **not** pre-append a Team ID to `BGTaskSchedulerPermittedIdentifiers`; sideloading tools rewrite `CFBundleIdentifier` and `BGTaskSchedulerPermittedIdentifiers` automatically during signing.
3. Install and connect **LocalDevVPN** (or another local loopback VPN providing `10.7.0.1`) on the iPhone before opening Skydive and starting pairing or sessions.
4. **Enable the bundled Skydive Keyboard (recommended for Chinese / Shuangpin / Wubi / third-party IMEs)**:
   - When sideloading with a **free Apple ID**, keep `SkydiveKeyboard.appex` enabled (do not strip extensions; verified with `iLoader` on iPhone Air / iOS 27.3 alongside two other dev-signed apps). Paid Apple Developer accounts and Xcode sign `SkydiveKeyboard.appex` automatically with no App Group needed.
   - On the iPhone, open **Settings → General → Keyboard → Keyboards → Add New Keyboard… → Skydive**, then tap **Skydive** and enable **Allow Full Access** (required by iOS so the extension can connect to `127.0.0.1:47891`).
   - Open **Skydive → Settings → Skydive Keyboard** to verify the green `Connected` status and run the one-tap `你好世界 Hello 123` local insert test.

### Option B: Build Locally on macOS with Xcode 27 (Paid Developer Account / Embedded Tunnel)

Use a **physical iPhone running iOS 27** with Developer Mode enabled, macOS with **Xcode 27**, and an Apple development team supporting the Network Extensions capability.

Install Git, Python 3, XcodeGen, ripgrep, and Rust via `rustup` (`cargo` and `rustup` on `PATH`):

```sh
git clone https://github.com/YOUR_OWNER/YOUR_REPO.git
cd YOUR_REPO
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

Edit `Config/Local.xcconfig` (gitignored) with your own bundle ID and team ID:

```xcconfig
PROBE_BUNDLE_ID = com.example.skydive
PROBE_TEAM = YOUR_TEAM_ID
```

Build and test:

```sh
bash Scripts/build-macos.sh
open CellUseDemo.xcodeproj
```

Select the **CellUseDemo** scheme and your iPhone in Xcode, then choose **Product → Run** to sign and install **Skydive**.

To apply the free-account patch locally before running `Scripts/build-macos.sh`:

```sh
python3 Scripts/patch-free-account.py . --bundle-id com.example.skydive
bash Scripts/build-macos.sh
```

---

## MCP Server Usage / MCP 接入方式

Skydive includes an opt-in **Streamable HTTP MCP Server** (`POST /mcp`, MCP `2025-03-26`) so external AI agents (Claude, Codex, Cursor, pi, custom orchestrators) can send high-level Chinese or English prompts straight to Skydive instead of driving individual taps over WDA.

1. Open **Skydive → Settings → MCP Server**, turn on **Enable MCP Server**, and tap **Copy Bearer token** (or **Copy MCP client config JSON**).
   - Keep **Allow LAN / Wi-Fi connections** **OFF** if connecting over USB (recommended — binds `127.0.0.1:47892` only).
   - Turn **Allow LAN / Wi-Fi connections** **ON** only on a trusted LAN / Tailscale network to connect wirelessly via `http://<IPHONE_IP>:47892/mcp`.
2. **Streamable HTTP MCP client** (over trusted LAN / Tailscale):
   ```json
   {
     "mcpServers": {
       "skydive": {
         "url": "http://192.0.2.10:47892/mcp",
         "headers": {
           "Authorization": "Bearer YOUR_SKYDIVE_MCP_TOKEN"
         }
       }
     }
   }
   ```
3. **Stdio / USB-only MCP client** (works even in Loopback-Only mode via `usbmuxd`):
   ```sh
   SKYDIVE_MCP_TOKEN=YOUR_SKYDIVE_MCP_TOKEN python3 Scripts/skydive-mcp-bridge.py --usb
   ```
   Or over Wi-Fi/Tailscale for stdio-only clients:
   ```sh
   SKYDIVE_MCP_TOKEN=YOUR_SKYDIVE_MCP_TOKEN python3 Scripts/skydive-mcp-bridge.py --url http://192.0.2.10:47892/mcp
   ```
4. **Exposed MCP tools**: `skydive_send_prompt`, `skydive_status`, `skydive_start_session`, `skydive_stop_session`, `skydive_pause`, `skydive_resume`, `skydive_get_replies`, `skydive_screenshot`.

> [!NOTE]
> iOS suspends idle background apps. Keep Skydive in the foreground (or already in an active live session with muted-mic audio keepalive via `skydive_start_session`) so MCP requests arrive reliably.

---

## First session

| | On your iPhone |
|:--:|:--|
| **01** | **Connect ChatGPT.** Approve sign-in on OpenAI’s page. The app saves your session in the iPhone Keychain. |
| **02** | **Set up phone control.** Keep Wi-Fi on and your phone upright. Allow Local Network access and connect the local VPN (embedded tunnel for paid builds, or **LocalDevVPN** for free-account builds). If prompted, complete pairing below. |
| **03** | **Start session.** Allow microphone access, wait for **Listening**, and give a voice command. |
| **04** | **Supervise & stop.** Tap the Live Activity to return to Skydive. Choose **Pause** to pause or **Stop session** to finish. |

<details>
<summary><strong>Pair this iPhone for the first time</strong></summary>

In **Settings → Phone control**, tap **Start pairing**. Wait for six digits to appear before leaving Skydive. Open iPhone **Settings → Privacy & Security → Developer Mode**, select **Skydive**, and enter the code. Keep the pairing code private.

Return to Skydive and tap **Done** when the screen and touch checks finish. Future sessions reuse the saved pairing as long as the bundle ID remains the same.

</details>

<details>
<summary><strong>Cellular connections (5G without Wi-Fi) / 纯蜂窝无 Wi-Fi 启动</strong></summary>

iOS rejects new inbound connections to the local RemotePairing port (`49152`) whenever the VPN tunnel is delegated to an active cellular interface (`no cellular`). Once the local session is established offline, restoring 5G keeps phone control alive and allows the OpenAI live session to run over cellular without Wi-Fi.

To automate this with zero extra UI, create a one-tap iOS **Shortcut** (add it to your Home Screen, Action Button, or Siri):
1. **Get Network Details** → Wi-Fi → **Network Name**.
2. **If** Network Name has any value → **Start Skydive**.
3. **Otherwise**: **Set Cellular Data** Off → **Start Skydive** (returns as soon as local control connects) → **Set Cellular Data** On. Skydive automatically waits up to 20 seconds for 5G to return, then starts the live session.

iOS 内核会拒绝通过“底层走蜂窝网络”的 VPN 网卡建立新的本机 RemotePairing（`49152` 端口）连接；但只要在无蜂窝的 1～2 秒内建好本机隧道，随后立刻打开 5G 蜂窝数据即可全程无 Wi-Fi 正常控屏并与 OpenAI 交互。建议在 iPhone「快捷指令」中建一条一键快捷指令放桌面：
1. **获取网络详细信息** → 无线局域网 → **网络名称**；
2. **如果**「网络名称」有值 → 运行 **Start Skydive**；
3. **否则**：**设定蜂窝数据**为「关闭」→ 运行 **Start Skydive**（本机连上后立即返回）→ **设定蜂窝数据**为「打开」。Skydive 会在后台自动等待 5G 恢复（最多 20 秒）并自动进入实时会话。

</details>

<details>
<summary><strong>Using Tailscale or another VPN?</strong></summary>

Phone-control traffic routes back to the iPhone over the local tunnel (`10.7.0.1`). Activating the embedded tunnel or `LocalDevVPN` can disconnect another active VPN such as Tailscale. If you use a proxy/VPN app that supports loopback routing or local proxy settings, ensure both `10.7.0.1` loopback reachability and access to OpenAI endpoints work on your network.

</details>

## Inside the app

| Layer | What it does |
|---|---|
| [SwiftUI](Examples/CellUseDemo/GlideHome.swift) · [Metal](Examples/CellUseDemo/SkydiveGlass.swift) | Renders the glass mark and manages session controls. |
| [WebRTC](Examples/CellUseDemo/GlideLive.swift) | Carries microphone audio, screen frames, commands, and acknowledgments between the phone and Skydive. |
| [Frame processing](Examples/CellUseDemo/SkydiveRenderer.swift) | Resizes screen images off the main thread and skips identical frames when the screen is idle. |
| [Touch & input delivery](Examples/CellUseDemo/GlideCommands.swift) | Decodes live commands into touch, drag, scroll, key/modifier, clipboard paste, hardware button, and app-launch actions. |
| [Live Activity](Examples/SkydiveActivity/SkydiveWidget.swift) | Shows sharing status on the Lock Screen and short replies in the expanded Dynamic Island. |
| [Local diagnostics](Examples/CellUseDemo/GlideDiagnostics.swift) | Records run timings and categories locally (without screenshots, audio, or typed text). |

## Credits

Modified from [JuanQuenga/skydive-ios](https://github.com/JuanQuenga/skydive-ios) (Apache License 2.0, commit `10456012c84261a648005dc594c07bde4c5a5370`), which builds on [cell-use](https://github.com/Raynan00/cell-use/tree/61871a1df2ffe9850c13b599318b6c4e4292daee), [DeviceHub](https://github.com/JaviSoto/device-hub-ios), [idevice](https://github.com/jkcoxson/idevice), and [WebRTC](https://github.com/stasel/WebRTC). The live connection follows [Freefall’s protocol notes](https://github.com/colonelpanic8/freefall/blob/main/docs/protocol.md). Free-account (`LocalDevVPN`) patching is adapted from the community Personal Team build approach.

This project is independent of OpenAI and Apple. See [LICENSE](LICENSE), [NOTICE](NOTICE), and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for license terms and attribution.
