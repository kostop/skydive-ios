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
('''                     ControlCommand::HardwareButton(crate::model::HardwareButtonIntent {
                         button: DhHardwareButton::Home, phase: DhButtonPhase::Tap
                     }) | ControlCommand::ReleaseAllInput)''','''                     ControlCommand::HardwareButton(_) | ControlCommand::Rotate(_) | ControlCommand::ReleaseAllInput)'''),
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
    const MODIFIER_SETTLE_DOWN: Duration = Duration::from_millis(40);
    const MODIFIER_SETTLE_UP: Duration = Duration::from_millis(40);
    const SWITCHER_HUD_OPEN_WAIT: Duration = Duration::from_millis(260);
    const SWITCHER_SPACE_HOLD: Duration = Duration::from_millis(55);
    const SWITCHER_RELEASE_SETTLE: Duration = Duration::from_millis(90);
    let previous = cleanup.pressed_keys.clone();
    let mut next = previous.clone();
    match intent {
        KeyboardIntent::Down { usage, modifiers } => {
            // Ctrl+Space Down taps Space cleanly while leaving Left Control held so
            // iOS opens the Input Switcher HUD and advances one slot per repeat Down.
            if usage == 0x2C && modifiers == 0x01 {
                if previous.get(&usage) == Some(&modifiers) {
                    let mut without_space = previous.clone();
                    without_space.remove(&usage);
                    // Commands may already be queued behind lazy HID attach. Time the
                    // HUD from the actual HID reports, not from enqueueing the commands.
                    tokio::time::sleep(SWITCHER_HUD_OPEN_WAIT).await;
                    sink.replace(keyboard_usages(&previous)?)
                        .await
                        .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
                    tokio::time::sleep(SWITCHER_SPACE_HOLD).await;
                    sink.replace(modifier_only_usages(&without_space, modifiers)?)
                        .await
                        .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
                    return Ok(());
                }
                if next.insert(usage, modifiers).is_some() {
                    return Err(invalid_keyboard_transition());
                }
                let ctrl_only = modifier_only_usages(&previous, modifiers)?;
                sink.replace(ctrl_only.clone())
                    .await
                    .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
                tokio::time::sleep(MODIFIER_SETTLE_DOWN).await;
                sink.replace(keyboard_usages(&next)?)
                    .await
                    .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
                tokio::time::sleep(SWITCHER_SPACE_HOLD).await;
                sink.replace(ctrl_only)
                    .await
                    .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
                cleanup.pressed_keys = next;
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
            if usage == 0x2C && modifiers == 0x01 {
                tokio::time::sleep(SWITCHER_RELEASE_SETTLE).await;
                sink.replace(keyboard_usages(&next)?)
                    .await
                    .map_err(|error| classify_hid_error(error, "keyboard_input"))?;
                cleanup.pressed_keys = next;
                return Ok(());
            }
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
('''    let keyboard_service_id = stage(INPUT_TIMEOUT, input_service_connection_failed(),
        universal_hid.create_keyboard_service(&KeyboardServiceConfiguration::default())).await?;
    tokio::time::sleep(Duration::from_millis(300)).await;''', '''    // Create the virtual USB HID keyboard lazily on a dedicated connection and
    // drop it when idle or on ReleaseAllInput so iOS never stays stuck in
    // external-keyboard mode hiding the on-screen keyboard and Globe switcher.
    let mut kb_adapter = adapter.clone();
    let mut kb_handshake = handshake.clone();
    let mut keyboard_hid: Option<(UniversalHidServiceClient<Box<dyn idevice::ReadWrite>>, u64)> = None;
    let keyboard_idle = tokio::time::sleep(Duration::from_secs(86400));
    tokio::pin!(keyboard_idle);
    let mut keyboard_idle_armed = false;'''),
('''                command = controls.receive() => {
                    let Some(command) = command else {
                        break 'probe Err(PublicFailure::new("control_channel_closed",
                            "png_input", false, "The input channel closed."));
                    };
                    // The PNG runtime admits touch, keyboard and cleanup only.
                    if !png_input_command_allowed(&command) {
                        break 'probe Err(PublicFailure::new("unsupported_probe_command",
                            "png_input", false, "This runtime accepts touch, keyboard and cleanup."));
                    }
                    if let Err(failure) = handle_control_command(command, None, 0,
                        &mut universal_hid, keyboard_service_id, &mut indigo_hid,
                        &mut orientation, &mut cleanup).await {
                        break 'probe Err(failure);
                    }
                }''', '''                _ = &mut keyboard_idle, if keyboard_idle_armed => {
                    keyboard_idle_armed = false;
                    if cleanup.pressed_keys.is_empty() {
                        if let Some((mut kb_client, kb_id)) = keyboard_hid.take() {
                            let _ = kb_client.cancel_keyboard(kb_id, None).await;
                            drop(kb_client);
                        }
                    }
                }
                command = controls.receive() => {
                    let Some(command) = command else {
                        break 'probe Err(PublicFailure::new("control_channel_closed",
                            "png_input", false, "The input channel closed."));
                    };
                    // The PNG runtime admits touch, keyboard and cleanup only.
                    if !png_input_command_allowed(&command) {
                        break 'probe Err(PublicFailure::new("unsupported_probe_command",
                            "png_input", false, "This runtime accepts touch, keyboard and cleanup."));
                    }
                    last_input_at = tokio::time::Instant::now();
                    static_frames = 0;
                    match command {
                        ControlCommand::Keyboard(intent) => {
                            if keyboard_hid.is_none() {
                                let mut kb_client = match stage(
                                    INPUT_TIMEOUT,
                                    input_service_connection_failed(),
                                    UniversalHidServiceClient::connect_rsd(&mut kb_adapter, &mut kb_handshake),
                                ).await {
                                    Ok(client) => client,
                                    Err(failure) => break 'probe Err(failure),
                                };
                                let kb_id = match stage(
                                    INPUT_TIMEOUT,
                                    input_service_connection_failed(),
                                    kb_client.create_keyboard_service(&KeyboardServiceConfiguration::default()),
                                ).await {
                                    Ok(id) => id,
                                    Err(failure) => break 'probe Err(failure),
                                };
                                tokio::time::sleep(Duration::from_millis(320)).await;
                                keyboard_hid = Some((kb_client, kb_id));
                            }
                            let (kb_client, kb_id) = keyboard_hid.as_mut().unwrap();
                            if let Err(failure) = handle_control_command(
                                ControlCommand::Keyboard(intent), None, 0,
                                kb_client, *kb_id, &mut indigo_hid,
                                &mut orientation, &mut cleanup
                            ).await {
                                if let Some((mut kb_client, kb_id)) = keyboard_hid.take() {
                                    let _ = kb_client.cancel_keyboard(kb_id, None).await;
                                    cleanup.pressed_keys.clear();
                                    drop(kb_client);
                                }
                                break 'probe Err(failure);
                            }
                            if cleanup.pressed_keys.is_empty() {
                                keyboard_idle.as_mut().reset(
                                    tokio::time::Instant::now() + Duration::from_millis(2500)
                                );
                                keyboard_idle_armed = true;
                            } else {
                                keyboard_idle_armed = false;
                            }
                        }
                        ControlCommand::ReleaseAllInput => {
                            const RELEASE_ALL_SETTLE: Duration = Duration::from_millis(60);
                            keyboard_idle_armed = false;
                            if let Some((mut kb_client, kb_id)) = keyboard_hid.take() {
                                // Give iOS time to process the last release report before detaching.
                                tokio::time::sleep(RELEASE_ALL_SETTLE).await;
                                let _ = kb_client.cancel_keyboard(kb_id, None).await;
                                cleanup.pressed_keys.clear();
                                drop(kb_client);
                            }
                            if let Err(failure) = release_all_inputs_bounded(
                                &mut cleanup, &mut universal_hid, 0, &mut indigo_hid
                            ).await {
                                break 'probe Err(failure);
                            }
                        }
                        other => {
                            if let Err(failure) = handle_control_command(
                                other, None, 0,
                                &mut universal_hid, 0, &mut indigo_hid,
                                &mut orientation, &mut cleanup
                            ).await {
                                break 'probe Err(failure);
                            }
                        }
                    }
                }'''),
('    cleanup_inputs(&mut cleanup, &mut universal_hid, keyboard_service_id, &mut indigo_hid).await;', '''    if let Some((mut kb_client, kb_id)) = keyboard_hid.take() {
        let _ = kb_client.cancel_keyboard(kb_id, None).await;
        cleanup.pressed_keys.clear();
        drop(kb_client);
    }
    cleanup_inputs(&mut cleanup, &mut universal_hid, 0, &mut indigo_hid).await;'''),
('''                        if let Err(failure) = release_all_inputs_bounded(
                            &mut cleanup, &mut universal_hid, keyboard_service_id, &mut indigo_hid,
                        ).await {''', '''                        // Rotation makes old coordinates unsafe: drop the lazy keyboard too.
                        keyboard_idle_armed = false;
                        if let Some((mut kb_client, kb_id)) = keyboard_hid.take() {
                            let _ = kb_client.cancel_keyboard(kb_id, None).await;
                            cleanup.pressed_keys.clear();
                            drop(kb_client);
                        }
                        if let Err(failure) = release_all_inputs_bounded(
                            &mut cleanup, &mut universal_hid, 0, &mut indigo_hid,
                        ).await {'''),
# The motion sensor reports how the phone is held, not how the app is drawn: games
# force landscape while the phone lies flat or stays upright. Let the screenshot
# shape decide portrait vs landscape and use the sensor only to pick the side.
('''    let mut previous_orientation = stage(INPUT_TIMEOUT, orientation_state_failed(),
        orientation.current_orientation()).await?;''', '''    // Fail early if the orientation service is unusable; each frame re-reads it below.
    stage(INPUT_TIMEOUT, orientation_state_failed(), orientation.current_orientation()).await?;
    let mut last_landscape = DhOrientation::LandscapeLeft;
    let mut previous_display: Option<DhOrientation> = None;'''),
('''    let mut next_capture = tokio::time::Instant::now();''', '''    let mut next_capture = tokio::time::Instant::now();
    let mut last_input_at = tokio::time::Instant::now();
    let mut prev_frame_sig: (usize, u64) = (0, 0);
    let mut static_frames: u32 = 0;'''),
('''                    if probe_orientation_matches(dimensions, &previous_orientation, &after) {
                        if let Err(failure) = publish_probe_screenshot(emitter, screenshot, dimensions, &after) {''', '''                    let frame_sig = {
                        let len = screenshot.len();
                        let mut hash: u64 = 0xcbf29ce484222325 ^ (len as u64);
                        if len > 0 {
                            let step = (len / 64).max(1);
                            let mut idx = 0usize;
                            while idx < len {
                                hash ^= screenshot[idx] as u64;
                                hash = hash.wrapping_mul(0x100000001b3);
                                idx += step;
                            }
                        }
                        (len, hash)
                    };
                    if frame_sig == prev_frame_sig {
                        static_frames = static_frames.saturating_add(1);
                    } else {
                        prev_frame_sig = frame_sig;
                        static_frames = 0;
                    }
                    if let Ok(side @ (DhOrientation::LandscapeLeft | DhOrientation::LandscapeRight)) =
                        effective_orientation(&after.orientation, &after.non_flat_orientation) {
                        last_landscape = side;
                    }
                    // Publish once two consecutive frames agree, so input never targets a
                    // half-rotated screen.
                    let display = probe_display_orientation(dimensions, &after, last_landscape);
                    let stable = display.is_some() && display == previous_display;
                    previous_display = display;
                    if let (true, Some(display)) = (stable, display) {
                        if let Err(failure) = publish_probe_screenshot(emitter, screenshot, dimensions, &after, display) {'''),
('''                    next_capture = tokio::time::Instant::now() + Duration::from_millis(65);''', '''                    let capture_delay_ms = if !stable {
                        80
                    } else if last_input_at.elapsed() < Duration::from_millis(2500) {
                        110
                    } else if static_frames < 4 {
                        220
                    } else {
                        500
                    };
                    next_capture = tokio::time::Instant::now() + Duration::from_millis(capture_delay_ms);'''),
('                    previous_orientation = after;\n', ''),
('''    after: &OrientationState,
) -> Result<(), PublicFailure> {
    let mut geometry = DhDisplayGeometry {''', '''    after: &OrientationState,
    display: DhOrientation,
) -> Result<(), PublicFailure> {
    let mut geometry = DhDisplayGeometry {'''),
('''    update_geometry_orientation(&mut geometry, after)?;
    emitter.display_geometry(geometry)?;
    emitter.screenshot(screenshot, dimensions)?;''', '''    geometry.orientation = display as u32;
    geometry.non_flat_orientation = orientation_value(&after.non_flat_orientation) as u32;
    geometry.orientation_locked = u8::from(after.locked);
    emitter.display_geometry(geometry)?;
    emitter.screenshot(screenshot, dimensions)?;'''),
('''fn probe_orientation_matches(
    dimensions: crate::png::PngDimensions,
    before: &OrientationState,
    after: &OrientationState,
) -> bool {
    let Ok(before_orientation) = effective_orientation(&before.orientation, &before.non_flat_orientation) else {
        return false;
    };
    let Ok(after_orientation) = effective_orientation(&after.orientation, &after.non_flat_orientation) else {
        return false;
    };
    let landscape = matches!(after_orientation, DhOrientation::LandscapeLeft | DhOrientation::LandscapeRight);
    before_orientation == after_orientation
        && if landscape { dimensions.width > dimensions.height } else { dimensions.width < dimensions.height }
}''', '''/// Orientation of a captured screenshot. Its shape decides portrait vs landscape;
/// the sensor only chooses the landscape side, falling back to the last side seen
/// (initially Dynamic Island on the left, which iOS uses for landscape-only apps
/// while the phone is upright or flat). Face ID iPhones never draw upside down.
fn probe_display_orientation(
    dimensions: crate::png::PngDimensions,
    sensor: &OrientationState,
    last_landscape: DhOrientation,
) -> Option<DhOrientation> {
    if dimensions.width == dimensions.height {
        return None;
    }
    if dimensions.width < dimensions.height {
        return Some(DhOrientation::Portrait);
    }
    Some(match effective_orientation(&sensor.orientation, &sensor.non_flat_orientation) {
        Ok(side @ (DhOrientation::LandscapeLeft | DhOrientation::LandscapeRight)) => side,
        _ => last_landscape,
    })
}'''),
('''        assert!(probe_orientation_matches(wide, &left, &left));
        assert!(probe_orientation_matches(wide, &right, &right));
        assert!(probe_orientation_matches(tall, &portrait, &portrait));
        assert!(!probe_orientation_matches(wide, &left, &right));
        assert!(!probe_orientation_matches(wide, &portrait, &portrait));
        assert!(!probe_orientation_matches(tall, &right, &right));''', '''        let square = crate::png::PngDimensions { width: 1000, height: 1000 };
        let fallback = DhOrientation::LandscapeLeft;
        assert!(probe_display_orientation(wide, &left, fallback) == Some(DhOrientation::LandscapeLeft));
        assert!(probe_display_orientation(wide, &right, fallback) == Some(DhOrientation::LandscapeRight));
        // Games force landscape while the phone is upright or lying flat.
        assert!(probe_display_orientation(wide, &portrait, fallback) == Some(fallback));
        assert!(probe_display_orientation(wide, &portrait, DhOrientation::LandscapeRight) == Some(DhOrientation::LandscapeRight));
        assert!(probe_display_orientation(tall, &right, fallback) == Some(DhOrientation::Portrait));
        assert!(probe_display_orientation(square, &left, fallback).is_none());'''),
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
