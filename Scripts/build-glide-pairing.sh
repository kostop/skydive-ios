#!/bin/bash
# Work on a private build copy. Keep DeviceHub's pinned checkout and verification intact.
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root/.build/devicehub"
python3 BuildSupport/bootstrap_idevice.py
out="$PWD/../glide-pairing"
mkdir -p "$out"/{Rust,Vendor}
cp -R Scripts BuildSupport "$out/"
rsync -a --exclude=.git Vendor/idevice/ "$out/Vendor/idevice/"
cp -R Rust/{Cargo.toml,Cargo.lock,DeviceHubFFI} "$out/Rust/"
cd "$out"
python3 - "$project_root" <<'PY'
import hashlib
import json
from pathlib import Path
import subprocess
import sys

project = Path(sys.argv[1])
lock = Path('Rust/Cargo.lock')
lock_spec = json.loads((project / 'dependencies.json').read_text())['deviceHub']['rustLockPatch']
lock_patch = project / lock_spec['path']
if hashlib.sha256(lock.read_bytes()).hexdigest() != lock_spec['before']:
    raise SystemExit('Pinned Device Hub Cargo.lock checksum differs.')
if hashlib.sha256(lock_patch.read_bytes()).hexdigest() != lock_spec['sha256']:
    raise SystemExit('Device Hub Cargo.lock patch checksum differs.')
subprocess.run(['patch', '--batch', '--forward', '-F', '0', str(lock), str(lock_patch)], check=True)
if hashlib.sha256(lock.read_bytes()).hexdigest() != lock_spec['after']:
    raise SystemExit('Patched Device Hub Cargo.lock checksum differs.')

def patch(path, changes):
    p = Path(path)
    s = p.read_text()
    for before,after in changes:
        assert s.count(before)==1, before
        s = s.replace(before,after)
    p.write_text(s)
patch('Vendor/idevice/idevice/Cargo.toml', [
('rsa = { version = "0.9", optional = true, features = ["sha2"] }',
 'rsa = { version = "0.9", optional = true, features = ["sha2"] }\nrand_core = { version = "0.6", optional = true, features = ["getrandom"] }'),
('  "dep:sha2",\n  "dep:rsa",\n]\nrestore = [', '  "dep:sha2",\n  "dep:rand_core",\n]\nrestore = [')])
# Remote pairing uses Ed25519. Import its signing trait and the OS RNG directly.
patch('Vendor/idevice/idevice/src/remote_pairing/mod.rs', [
('use ed25519_dalek::{Signature, VerifyingKey};', 'use ed25519_dalek::{Signature, Signer, VerifyingKey};'),
('use rsa::{rand_core::OsRng, signature::SignerMut};', 'use rand_core::OsRng;')])
patch('Vendor/idevice/idevice/src/remote_pairing/rp_pairing_file.rs', [
('use rsa::rand_core::OsRng;', 'use rand_core::OsRng;')])
patch('Vendor/idevice/idevice/src/remote_pairing/responder.rs', [
('use rsa::signature::SignerMut as _;', 'use ed25519_dalek::Signer as _;'),
('    inner: R,\n    host_info: PairableHostInfo,','    inner: R,\n    pending_code: Option<Zeroizing<String>>,\n    host_info: PairableHostInfo,'),
('            sequence_number: 0,','            pending_code: None,\n            sequence_number: 0,'),
('    pub fn new(inner: R, host_info: PairableHostInfo) -> Self {','''    pub fn new_code() -> Zeroizing<String> {
        Zeroizing::new(format!("{:06}", rand::rng().random_range(0..1_000_000)))
    }

    pub fn with_code(mut self, code: Zeroizing<String>) -> Self {
        self.pending_code = Some(code);
        self
    }

    pub fn new(inner: R, host_info: PairableHostInfo) -> Self {'''),
('let pin = format!("{:06}", rand::rng().random_range(0..1_000_000));','let pin = self.pending_code.take().unwrap_or_else(Self::new_code);'),
('deliver_pin_before_m2(pin, pin_callback,','deliver_pin_before_m2(pin.to_string(), pin_callback,')])
patch('Rust/DeviceHubFFI/src/protocol.rs',[
('    let deadline = tokio::time::sleep(Duration::from_secs(120));\n    tokio::pin!(deadline);\n',''),
("                _ = &mut deadline => break 'probe Ok(()),\n",""),
('            tokio::time::sleep(Duration::from_secs(1)).await;\n            Ok::<(), PublicFailure>(())','            tokio::time::sleep(Duration::from_millis(65)).await;\n            Ok::<(), PublicFailure>(())'),
('                     ControlCommand::ReleaseAllInput)','''                     ControlCommand::HardwareButton(_) | ControlCommand::Rotate(_) | ControlCommand::ReleaseAllInput)'''),
('''async fn handle_keyboard_intent_with_sink(
    intent: KeyboardIntent,
    cleanup: &mut InputCleanupState,
    sink: &mut impl KeyboardStateSink,
) -> Result<(), PublicFailure> {
    let previous = cleanup.pressed_keys.clone();
    let mut next = previous.clone();
    match intent {
        KeyboardIntent::Down { usage, modifiers } => {
            if next.insert(usage, modifiers).is_some() {
                return Err(invalid_keyboard_transition());
            }
            sink.replace(keyboard_usages(&next)?)
                .await
                .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
            cleanup.pressed_keys = next;
        }
        KeyboardIntent::Up { usage, modifiers } => {
            if next.get(&usage) != Some(&modifiers) {
                return Err(invalid_keyboard_transition());
            }
            next.remove(&usage);
            sink.replace(keyboard_usages(&next)?)
                .await
                .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
            cleanup.pressed_keys = next;
        }
        KeyboardIntent::CancelAll => {
            sink.replace(BTreeSet::new())
                .await
                .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
            cleanup.pressed_keys.clear();
        }
        KeyboardIntent::Tap { usage, modifiers } => {
            if next.insert(usage, modifiers).is_some() {
                return Err(invalid_keyboard_transition());
            }
            sink.replace(keyboard_usages(&next)?)
                .await
                .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
            cleanup.pressed_keys = next;
            tokio::time::sleep(INPUT_TAP_HOLD).await;
            sink.replace(keyboard_usages(&previous)?)
                .await
                .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
            cleanup.pressed_keys = previous;
        }
    }
    Ok(())
}''', '''fn modifier_only_usages(
    base: &BTreeMap<u16, u8>,
    modifiers: u8,
) -> Result<BTreeSet<KeyboardUsage>, PublicFailure> {
    let mut usages = keyboard_usages(base)?;
    for bit in 0..8 {
        if modifiers & (1 << bit) != 0 {
            usages.insert(
                KeyboardUsage::new(0xE0 + bit)
                    .map_err(|error| classify_hid_error(error.into(), "keyboard_input"))?,
            );
        }
    }
    Ok(usages)
}

async fn handle_keyboard_intent_with_sink(
    intent: KeyboardIntent,
    cleanup: &mut InputCleanupState,
    sink: &mut impl KeyboardStateSink,
) -> Result<(), PublicFailure> {
    const MODIFIER_SETTLE_DOWN: Duration = Duration::from_millis(25);
    const MODIFIER_SETTLE_UP: Duration = Duration::from_millis(20);
    const SWITCHER_PULSE_UP: Duration = Duration::from_millis(40);
    let previous = cleanup.pressed_keys.clone();
    let mut next = previous.clone();
    match intent {
        KeyboardIntent::Down { usage, modifiers } => {
            // Repeating Ctrl+Space Down while Ctrl+Space is already held pulses Space
            // up/down while keeping Left Control held, allowing MRU keyboard cycling on iOS.
            if usage == 0x2C && modifiers == 0x01 && previous.get(&usage) == Some(&modifiers) {
                let mut without_space = previous.clone();
                without_space.remove(&usage);
                sink.replace(modifier_only_usages(&without_space, modifiers)?)
                    .await
                    .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
                tokio::time::sleep(SWITCHER_PULSE_UP).await;
                sink.replace(keyboard_usages(&previous)?)
                    .await
                    .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
                tokio::time::sleep(INPUT_TAP_HOLD).await;
                return Ok(());
            }
            if next.insert(usage, modifiers).is_some() {
                return Err(invalid_keyboard_transition());
            }
            if modifiers != 0 {
                let mod_only = modifier_only_usages(&previous, modifiers)?;
                sink.replace(mod_only)
                    .await
                    .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
                tokio::time::sleep(MODIFIER_SETTLE_DOWN).await;
            }
            sink.replace(keyboard_usages(&next)?)
                .await
                .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
            cleanup.pressed_keys = next;
        }
        KeyboardIntent::Up { usage, modifiers } => {
            if next.get(&usage) != Some(&modifiers) {
                return Err(invalid_keyboard_transition());
            }
            next.remove(&usage);
            if modifiers != 0 {
                let mod_only = modifier_only_usages(&next, modifiers)?;
                sink.replace(mod_only)
                    .await
                    .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
                tokio::time::sleep(MODIFIER_SETTLE_UP).await;
            }
            sink.replace(keyboard_usages(&next)?)
                .await
                .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
            cleanup.pressed_keys = next;
        }
        KeyboardIntent::CancelAll => {
            sink.replace(BTreeSet::new())
                .await
                .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
            cleanup.pressed_keys.clear();
        }
        KeyboardIntent::Tap { usage, modifiers } => {
            if next.insert(usage, modifiers).is_some() {
                return Err(invalid_keyboard_transition());
            }
            // Send modifier DOWN before the key edge so iOS UniversalHID registers
            // Command/Control/Option/Shift before processing the lower usage index.
            let mod_only = if modifiers != 0 {
                let set = modifier_only_usages(&previous, modifiers)?;
                sink.replace(set.clone())
                    .await
                    .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
                tokio::time::sleep(MODIFIER_SETTLE_DOWN).await;
                Some(set)
            } else {
                None
            };
            sink.replace(keyboard_usages(&next)?)
                .await
                .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
            cleanup.pressed_keys = next;
            tokio::time::sleep(INPUT_TAP_HOLD).await;
            if let Some(mod_only) = mod_only {
                sink.replace(mod_only)
                    .await
                    .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
                tokio::time::sleep(MODIFIER_SETTLE_UP).await;
            }
            sink.replace(keyboard_usages(&previous)?)
                .await
                .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
            cleanup.pressed_keys = previous;
        }
    }
    Ok(())
}'''),
('    let screenshot = stage(\n        SCREENSHOT_TIMEOUT,','''    read_probe_frame(&mut screenshot_client, emitter).await
}

async fn read_probe_frame(
    screenshot_client: &mut ScreenCaptureServiceClient<Box<dyn idevice::ReadWrite>>,
    emitter: &EventEmitter,
) -> Result<crate::png::PngDimensions, PublicFailure> {
    let screenshot = stage(
        SCREENSHOT_TIMEOUT,'''),
("    let result = 'probe: loop {", """    let mut screen = open_screenshot_service(readiness, adapter, handshake).await?;
    let result = 'probe: loop {"""),
('            let dimensions = capture_screenshot(readiness, adapter, handshake, emitter).await?;', '''            // Reuse the service between frames. Reconnect if iOS closes it.
            let dimensions = match read_probe_frame(&mut screen, emitter).await {
                Ok(frame) => frame,
                Err(_) => {
                    screen = open_screenshot_service(readiness, adapter, handshake).await?;
                    read_probe_frame(&mut screen, emitter).await?
                }
            };'''),
('    emitter.listener_ready(port)?;', '''    emitter.listener_ready(port)?;
    let code = PairableHost::<RpPairingSocket<TcpStream>>::new_code();
    emitter.pairing_code(code.to_string())?;'''),
('let mut host = PairableHost::new(socket, host_info);','let mut host = PairableHost::new(socket, host_info).with_code(code);')])
# The dependency in this build directory is the verified snapshot with the change above.
p=Path('Scripts/build-protocol-xcframework.sh')
s=p.read_text().replace('python3 "$REPOSITORY_ROOT/BuildSupport/bootstrap_idevice.py"','')
p.write_text(s)
PY
python3 ../../Scripts/enable-quick-launch.py
bash Scripts/build-protocol-xcframework.sh
rsync -a Rust/Artifacts/DeviceHubFFI.xcframework/ ../devicehub/Rust/Artifacts/DeviceHubFFI.xcframework/
