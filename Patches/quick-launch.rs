// Any valid iOS bundle ID can be launched through the active paired screenshot session.
mod quick_launch {
    use std::ffi::{CStr, c_char};
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    use tokio::sync::Notify;
    static WAKE: Notify = Notify::const_new();

    struct Request {
        picked: Option<Instant>,
        finished: Option<Instant>,
        id: u64,
        bundle: String,
        created: Instant,
        status: i32,
    }
    static SLOT: Mutex<(bool, u64, Option<Request>)> = Mutex::new((false, 0, None));

    pub(super) struct Owner;
    impl Owner {
        pub(super) fn register() -> Option<Self> {
            let mut slot = SLOT.lock().ok()?;
            if slot.0 { return None; }
            slot.0 = true;
            Some(Self)
        }

        pub(super) fn next(&self) -> Option<(u64, String)> {
            let mut slot = SLOT.lock().ok()?;
            let r = slot.2.as_mut()?;
            if r.status != 0 { return None; }
            if r.created.elapsed() > Duration::from_millis(1200) {
                r.status = -1;
                return None;
            }
            r.picked = Some(Instant::now());
            r.status = 2;
            Some((r.id, r.bundle.clone()))
        }
    }
    impl Drop for Owner {
        fn drop(&mut self) {
            if let Ok(mut slot) = SLOT.lock() {
                slot.0 = false;
                slot.2 = None;
            }
        }
    }

    fn enqueue(bundle: String) -> u64 {
        let Ok(mut slot) = SLOT.lock() else { return 0 };
        if !slot.0 || slot.2.is_some() { return 0; }
        slot.1 = slot.1.wrapping_add(1).max(1);
        slot.2 = Some(Request { id: slot.1, bundle, created: Instant::now(), status: 0, picked: None, finished: None });
        WAKE.notify_one();
        slot.1
    }

    /// Start a fixed launch target (kept for compatibility).
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_begin(target: u32) -> u64 {
        let bundle = match target {
            1 => "com.apple.mobiletimer",
            2 => "com.spotify.client",
            3 => "com.apple.Maps",
            5 => "com.tencent.xin",
            6 => "com.meituan.imeituan",
            _ => return 0,
        };
        enqueue(bundle.to_owned())
    }

    /// Start launching any arbitrary valid iOS bundle ID.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_bundle(bundle: *const c_char) -> u64 {
        if bundle.is_null() { return 0; }
        let Ok(raw) = unsafe { CStr::from_ptr(bundle) }.to_str() else { return 0 };
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.len() > 256
            || !trimmed.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_')) {
            return 0;
        }
        enqueue(trimmed.to_owned())
    }

    /// Zero pending, one accepted, negative unavailable/connection/rejection/timeout.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_poll(id: u64, clear: bool) -> i32 {
        let Ok(mut slot) = SLOT.lock() else { return -1 };
        let Some(r) = slot.2.as_ref().filter(|r| r.id == id) else { return -1 };
        let status = r.status;
        if clear { slot.2 = None; }
        if status == 2 { 0 } else { status }
    }

    pub(super) fn finish(id: u64, status: i32) {
        if let Ok(mut slot) = SLOT.lock() {
            if let Some(r) = slot.2.as_mut().filter(|r| r.id == id) {
                r.finished = Some(Instant::now());
                r.status = status;
            }
        }
    }

    /// Only advertise the app service when this phone exposes it.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_available() -> bool {
        SLOT.lock().is_ok_and(|slot| slot.0)
    }

    /// Monotonic queue or service time. No app identifiers are recorded.
    #[unsafe(no_mangle)]
    pub extern "C" fn skydive_launch_ms(id: u64, service: bool) -> i32 {
        let Ok(slot) = SLOT.lock() else { return -1 };
        let Some(r) = slot.2.as_ref().filter(|r| r.id == id) else { return -1 };
        let Some(picked) = r.picked else { return -1 };
        let elapsed = if service {
            r.finished.unwrap_or_else(Instant::now).duration_since(picked)
        } else { picked.duration_since(r.created) };
        elapsed.as_millis().min(i32::MAX as u128) as i32
    }

    pub(super) async fn serve(mut adapter: super::tcp::handle::AdapterHandle,
                              mut handshake: super::RsdHandshake) {
        use idevice::{RsdService, core_device::AppServiceClient};
        use tokio::time::timeout;
        if super::require_prepared_service(&handshake, &AppServiceClient::rsd_service_name()).is_err() {
            return std::future::pending().await;
        }
        let Some(owner) = Owner::register() else { return std::future::pending().await };
        let mut client = None;
        loop {
            // Prewarm when first polled. Never replay a possibly delivered
            // command. Discard an interrupted XPC stream before the next use.
            if client.is_none() {
                client = timeout(Duration::from_millis(850),
                    AppServiceClient::connect_rsd(&mut adapter, &mut handshake)).await.ok().and_then(Result::ok);
            }
            WAKE.notified().await;
            let Some((id, bundle)) = owner.next() else { continue };
            let Some(active) = client.as_mut() else {
                finish(id, -2);
                continue;
            };
            let result = timeout(Duration::from_millis(2500),
                active.launch_application(&bundle, &[], false, false, None, None, None)).await;
            let status = match result {
                Ok(Ok(_)) => 1,
                Ok(Err(_)) => -3,
                Err(_) => -4,
            };
            if status != 1 { client = None; }
            finish(id, status);
        }
    }

    #[cfg(test)]
    #[test]
    fn scoped_requests() {
        assert_eq!(skydive_launch_begin(1), 0);
        let owner = Owner::register().unwrap();
        assert!(Owner::register().is_none());
        assert!(skydive_launch_available());
        let rt = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
        rt.block_on(async {
            let id = skydive_launch_begin(3);
            tokio::time::timeout(Duration::from_millis(50), WAKE.notified()).await.unwrap();
            assert_eq!(owner.next(), Some((id, "com.apple.Maps".to_owned())));
            finish(id, 1);
            assert!(skydive_launch_ms(id, false) >= 0 && skydive_launch_ms(id, true) >= 0);
            skydive_launch_poll(id, true);
        });
        assert_eq!(skydive_launch_begin(4), 0);
        let first = skydive_launch_begin(1);
        assert_ne!(first, 0);
        assert_eq!(skydive_launch_begin(2), 0);
        assert_eq!(owner.next(), Some((first, "com.apple.mobiletimer".to_owned())));
        assert_eq!(owner.next(), None);
        skydive_launch_poll(first, true);
        let second = skydive_launch_begin(2);
        finish(first, 1);
        assert_eq!(skydive_launch_poll(second, false), 0);
        assert_eq!(owner.next(), Some((second, "com.spotify.client".to_owned())));
        finish(second, 1);
        assert_eq!(skydive_launch_poll(second, false), 1);
        drop(owner);
        assert!(!skydive_launch_available());
        assert_eq!(skydive_launch_poll(second, false), -1);
    }
}
