//! C interface used by the Swift app. See `include/elsewhere_core.h`.

mod device;
mod error;
mod pairing;
mod profile;
mod refresh;

use std::{
    ffi::{CStr, CString, c_char, c_void},
    future::Future,
    panic::{AssertUnwindSafe, catch_unwind},
    sync::OnceLock,
};

use serde_json::{Value, json};
use tokio::runtime::Runtime;

use error::{Error, Result};

fn runtime() -> &'static Runtime {
    static RUNTIME: OnceLock<Runtime> = OnceLock::new();
    RUNTIME.get_or_init(|| {
        // Both libraries expect a process-wide TLS provider, and are built with ring.
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
        let _ = isideload::init();
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
            .expect("tokio runtime")
    })
}

fn respond(result: Result<Value>) -> *mut c_char {
    let body = match result {
        Ok(data) => json!({ "ok": true, "data": data }),
        Err(e) => json!({ "ok": false, "code": e.code, "error": e.message }),
    };
    // serde_json escapes NUL bytes, so this cannot fail.
    CString::new(body.to_string())
        .unwrap_or_default()
        .into_raw()
}

/// Runs `work` to completion. A panic must never unwind into Swift.
fn run<F: Future<Output = Result<Value>>>(work: F) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| runtime().block_on(work)))
        .unwrap_or_else(|_| Err(Error::new("internal", "The core stopped unexpectedly.")));
    respond(result)
}

/// # Safety
/// `ptr` must be NULL or a valid NUL-terminated string.
unsafe fn text(ptr: *const c_char) -> Result<String> {
    if ptr.is_null() {
        return Err(Error::new("argument", "Missing argument."));
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map(str::to_owned)
        .map_err(|_| Error::new("argument", "Argument is not valid text."))
}

/// # Safety
/// `json` must be NULL or a pointer returned by this library that has not been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ew_free(json: *mut c_char) {
    if !json.is_null() {
        drop(unsafe { CString::from_raw(json) });
    }
}

/// # Safety
/// All arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ew_session_open(
    pairing_path: *const c_char,
    address: *const c_char,
    ports_json: *const c_char,
) -> *mut c_char {
    let args = unsafe { (text(pairing_path), text(address), text(ports_json)) };
    run(async move {
        let ports: Vec<u16> = serde_json::from_str(&args.2?)
            .map_err(|_| Error::new("argument", "Invalid port list."))?;
        device::open(&args.0?, &args.1?, &ports).await
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn ew_session_close() -> *mut c_char {
    run(device::close())
}

/// # Safety
/// `directory` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ew_image_mount(directory: *const c_char) -> *mut c_char {
    let directory = unsafe { text(directory) };
    run(async move { device::mount_image(&directory?).await })
}

#[unsafe(no_mangle)]
pub extern "C" fn ew_location_set(latitude: f64, longitude: f64) -> *mut c_char {
    run(device::set_location(latitude, longitude))
}

#[unsafe(no_mangle)]
pub extern "C" fn ew_location_clear() -> *mut c_char {
    run(device::clear_location())
}

#[unsafe(no_mangle)]
pub extern "C" fn ew_location_status() -> *mut c_char {
    respond(Ok(device::location_status()))
}

/// # Safety
/// `host_name` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ew_pair_begin(host_name: *const c_char) -> *mut c_char {
    let name = unsafe { text(host_name) };
    run(async move { pairing::begin(&name?).await })
}

/// # Safety
/// `output_path` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ew_pair_wait(output_path: *const c_char) -> *mut c_char {
    let path = unsafe { text(output_path) };
    run(async move { pairing::wait(&path?).await })
}

#[unsafe(no_mangle)]
pub extern "C" fn ew_pair_cancel() {
    pairing::cancel();
}

/// # Safety
/// `profile_path` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ew_profile_info(profile_path: *const c_char) -> *mut c_char {
    let path = unsafe { text(profile_path) };
    run(async move { Ok(profile::Profile::read(&path?)?.summary()) })
}

/// # Safety
/// Both arguments must be valid NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ew_profile_installed(
    profile_path: *const c_char,
    executable_path: *const c_char,
) -> *mut c_char {
    let args = unsafe { (text(profile_path), text(executable_path)) };
    run(async move { refresh::installed(&args.0?, &args.1?).await })
}

/// Renews the profile. `callback` receives progress and two-factor requests on
/// a background thread, only while this call is running.
///
/// # Safety
/// `request_json` must be a valid NUL-terminated string, and `context` must stay
/// valid until this returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ew_profile_refresh(
    request_json: *const c_char,
    callback: extern "C" fn(*mut c_void, *const c_char),
    context: *mut c_void,
) -> *mut c_char {
    let request = unsafe { text(request_json) };
    // Pointers are not Send. The caller guarantees the context may cross threads.
    let context = context as usize;
    let emit = move |event: Value| {
        let json = CString::new(event.to_string()).unwrap_or_default();
        callback(context as *mut c_void, json.as_ptr());
    };
    run(async move {
        let request = serde_json::from_str(&request?)
            .map_err(|_| Error::new("argument", "Invalid refresh request."))?;
        refresh::refresh(request, emit).await
    })
}

/// # Safety
/// `answer_json` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ew_two_factor_answer(answer_json: *const c_char) -> *mut c_char {
    respond(unsafe { text(answer_json) }.and_then(|a| refresh::answer(&a)))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(raw: *mut c_char) -> Value {
        let value = serde_json::from_str(unsafe { CStr::from_ptr(raw) }.to_str().unwrap()).unwrap();
        unsafe { ew_free(raw) };
        value
    }

    fn open(path: &str, ports: &str) -> Value {
        let args = [path, "127.0.0.1", ports].map(|a| CString::new(a).unwrap());
        read(unsafe { ew_session_open(args[0].as_ptr(), args[1].as_ptr(), args[2].as_ptr()) })
    }

    #[test]
    fn explains_what_is_missing() {
        let folder = std::env::temp_dir().join(format!("elsewhere-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let file = folder.join("pairing.plist");
        let path = file.to_str().unwrap();

        assert_eq!(open(path, "[1]")["code"], "pairing");
        std::fs::write(&file, "not a pairing file").unwrap();
        assert_eq!(open(path, "[1]")["code"], "pairing");
        assert_eq!(open(path, "oops")["code"], "argument");

        let pairing = idevice::remote_pairing::RpPairingFile::generate("test");
        std::fs::write(&file, pairing.to_bytes()).unwrap();
        assert_eq!(open(path, "[1]")["code"], "vpn");
        std::fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn needs_a_session() {
        assert_eq!(read(ew_location_set(59.33, 18.07))["code"], "disconnected");
        assert_eq!(read(ew_location_set(91.0, 0.0))["code"], "argument");
        assert_eq!(read(ew_location_set(f64::NAN, 0.0))["code"], "argument");
        assert_eq!(read(ew_location_clear())["ok"], true);
        assert_eq!(read(ew_location_status())["data"]["active"], false);
        assert_eq!(read(ew_session_close())["ok"], true);
        assert_eq!(
            read(unsafe { ew_profile_info(std::ptr::null()) })["code"],
            "argument"
        );
    }

    #[test]
    fn pairing_can_be_cancelled() {
        let name = CString::new("Elsewhere").unwrap();
        let begun = read(unsafe { ew_pair_begin(name.as_ptr()) });
        assert!(begun["data"]["port"].as_u64().unwrap() > 0);
        assert_eq!(begun["data"]["txt"]["name"], "Elsewhere");

        let waiting = std::thread::spawn(|| {
            let path = CString::new("/nonexistent/pairing.plist").unwrap();
            read(unsafe { ew_pair_wait(path.as_ptr()) })
        });
        std::thread::sleep(std::time::Duration::from_millis(200));
        ew_pair_cancel();
        assert_eq!(waiting.join().unwrap()["code"], "cancelled");
    }

    #[test]
    fn two_factor_answers_need_a_question() {
        for json in [
            "{}",
            r#"{"action":"submit"}"#,
            r#"{"action":"submit","code":"123456"}"#,
        ] {
            let json = CString::new(json).unwrap();
            assert_eq!(
                read(unsafe { ew_two_factor_answer(json.as_ptr()) })["code"],
                "argument"
            );
        }
    }
}
