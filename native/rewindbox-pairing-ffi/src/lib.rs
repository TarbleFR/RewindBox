//! Original RewindBox C FFI wrapper for iOS 27+ on-device Remote Pairing.
//!
//! Uses only MIT-licensed `jkcoxson/idevice` (`remote_pairing` feature),
//! MIT-licensed `tokio`, and MIT/Apache-2.0 `socket2`.

use std::ffi::{CStr, CString};
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddrV6};
use std::os::raw::{c_char, c_void};
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

use idevice::remote_pairing::{
    PairableHost, PairableHostInfo, RpPairingFile, RpPairingSocket,
};
use socket2::{Domain, Protocol, Socket, Type};
use tokio::net::TcpListener;
use tokio::sync::Notify;

#[used]
#[no_mangle]
pub static REWINDBOX_PAIRING_MARKER: [u8; 32] = *b"REWINDBOX_ON_DEVICE_PAIRING_V1\0\0";

static VERSION_MARKER: &[u8] = b"REWINDBOX_ON_DEVICE_PAIRING_V1\0";

#[repr(C)]
pub struct RewindBoxRpPairResult {
    /// 0 = success, 1 = cancelled, <0 = error
    pub status: i32,
    pub error_message: *mut c_char,
    pub plist_bytes: *mut u8,
    pub plist_len: usize,
}

pub struct RewindBoxRpPairSession {
    cancelled: Arc<AtomicBool>,
    notify: Arc<Notify>,
}

pub type RewindBoxRpPairReadyCallback = Option<
    extern "C" fn(
        service_id: *const c_char,
        port: u16,
        txt_keys: *const *const c_char,
        txt_values: *const *const c_char,
        txt_count: usize,
        context: *mut c_void,
    ),
>;

pub type RewindBoxRpPairPinCallback =
    Option<extern "C" fn(pin: *const c_char, context: *mut c_void)>;

struct RawContext(*mut c_void);
unsafe impl Send for RawContext {}
unsafe impl Sync for RawContext {}

fn error_result(status: i32, message: impl AsRef<str>) -> RewindBoxRpPairResult {
    let c_msg = CString::new(message.as_ref().replace('\0', " "))
        .unwrap_or_else(|_| CString::new("pairing error").expect("static string"));
    RewindBoxRpPairResult {
        status,
        error_message: c_msg.into_raw(),
        plist_bytes: null_mut(),
        plist_len: 0,
    }
}

fn cancelled_result() -> RewindBoxRpPairResult {
    RewindBoxRpPairResult {
        status: 1,
        error_message: null_mut(),
        plist_bytes: null_mut(),
        plist_len: 0,
    }
}

fn zeroize_slice(bytes: &mut [u8]) {
    for b in bytes.iter_mut() {
        // Volatile write prevents the compiler from eliding the zeroization.
        unsafe { std::ptr::write_volatile(b, 0) };
    }
    std::sync::atomic::compiler_fence(Ordering::SeqCst);
}

fn bind_dual_stack_listener() -> Result<TcpListener, String> {
    let try_v6 = (|| -> Result<TcpListener, std::io::Error> {
        let socket = Socket::new(Domain::IPV6, Type::STREAM, Some(Protocol::TCP))?;
        socket.set_only_v6(false)?;
        socket.set_reuse_address(true)?;
        socket.set_nonblocking(true)?;
        let addr = SocketAddrV6::new(Ipv6Addr::UNSPECIFIED, 0, 0, 0);
        socket.bind(&addr.into())?;
        socket.listen(8)?;
        let std_listener: std::net::TcpListener = socket.into();
        TcpListener::from_std(std_listener)
    })();
    if let Ok(listener) = try_v6 {
        return Ok(listener);
    }

    let socket = Socket::new(Domain::IPV4, Type::STREAM, Some(Protocol::TCP))
        .map_err(|e| format!("tcp socket creation failed: {e}"))?;
    socket
        .set_reuse_address(true)
        .map_err(|e| format!("tcp set_reuse_address failed: {e}"))?;
    socket
        .set_nonblocking(true)
        .map_err(|e| format!("tcp set_nonblocking failed: {e}"))?;
    let addr = std::net::SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, 0);
    socket
        .bind(&addr.into())
        .map_err(|e| format!("tcp bind failed: {e}"))?;
    socket
        .listen(8)
        .map_err(|e| format!("tcp listen failed: {e}"))?;
    let std_listener: std::net::TcpListener = socket.into();
    TcpListener::from_std(std_listener).map_err(|e| format!("tokio listener failed: {e}"))
}

async fn wait_cancelled(cancelled: Arc<AtomicBool>, notify: Arc<Notify>) {
    loop {
        let notified = notify.notified();
        if cancelled.load(Ordering::SeqCst) {
            return;
        }
        notified.await;
    }
}

#[no_mangle]
pub extern "C" fn rewindbox_rppair_version_marker() -> *const c_char {
    VERSION_MARKER.as_ptr() as *const c_char
}

#[no_mangle]
pub extern "C" fn rewindbox_rppair_session_new() -> *mut RewindBoxRpPairSession {
    Box::into_raw(Box::new(RewindBoxRpPairSession {
        cancelled: Arc::new(AtomicBool::new(false)),
        notify: Arc::new(Notify::new()),
    }))
}

#[no_mangle]
pub extern "C" fn rewindbox_rppair_session_cancel(session: *mut RewindBoxRpPairSession) {
    if session.is_null() {
        return;
    }
    let session = unsafe { &*session };
    session.cancelled.store(true, Ordering::SeqCst);
    session.notify.notify_waiters();
}

#[no_mangle]
pub extern "C" fn rewindbox_rppair_session_free(session: *mut RewindBoxRpPairSession) {
    if session.is_null() {
        return;
    }
    unsafe {
        drop(Box::from_raw(session));
    }
}

#[no_mangle]
pub extern "C" fn rewindbox_rppair_result_free(result: *mut RewindBoxRpPairResult) {
    if result.is_null() {
        return;
    }
    let result = unsafe { &mut *result };
    if !result.error_message.is_null() {
        unsafe {
            drop(CString::from_raw(result.error_message));
        }
        result.error_message = null_mut();
    }
    if !result.plist_bytes.is_null() && result.plist_len > 0 {
        unsafe {
            let mut boxed = Box::from_raw(std::ptr::slice_from_raw_parts_mut(
                result.plist_bytes,
                result.plist_len,
            ));
            zeroize_slice(&mut boxed);
            drop(boxed);
        }
        result.plist_bytes = null_mut();
        result.plist_len = 0;
    }
}

#[no_mangle]
pub extern "C" fn rewindbox_rppair_session_run(
    session: *mut RewindBoxRpPairSession,
    host_name: *const c_char,
    model: *const c_char,
    ready_cb: RewindBoxRpPairReadyCallback,
    pin_cb: RewindBoxRpPairPinCallback,
    context: *mut c_void,
) -> RewindBoxRpPairResult {
    let run_result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if session.is_null() {
            return error_result(-1, "pairing session pointer is null");
        }
        let session_ref = unsafe { &*session };
        let cancelled = Arc::clone(&session_ref.cancelled);
        let notify = Arc::clone(&session_ref.notify);

        if cancelled.load(Ordering::SeqCst) {
            return cancelled_result();
        }

        let name = if host_name.is_null() {
            "RewindBox".to_string()
        } else {
            match unsafe { CStr::from_ptr(host_name) }.to_str() {
                Ok(s) if !s.trim().is_empty() => s.trim().to_string(),
                _ => "RewindBox".to_string(),
            }
        };
        let model_id = if model.is_null() {
            "Mac17,7".to_string()
        } else {
            match unsafe { CStr::from_ptr(model) }.to_str() {
                Ok(s) if !s.trim().is_empty() => s.trim().to_string(),
                _ => "Mac17,7".to_string(),
            }
        };

        let ctx = RawContext(context);

        let runtime = match tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
        {
            Ok(rt) => rt,
            Err(e) => return error_result(-2, format!("tokio runtime init failed: {e}")),
        };

        let outcome: Result<Option<Vec<u8>>, String> = runtime.block_on(async move {
            let listener = bind_dual_stack_listener()?;
            let port = listener
                .local_addr()
                .map_err(|e| format!("local_addr failed: {e}"))?
                .port();

            let mut pairing_file = RpPairingFile::generate(&name);
            let host_info = PairableHostInfo::generate(&name, &model_id);
            let service_id = pairing_file.identifier().to_string();
            let txt = host_info.mdns_txt_records(&service_id);

            if let Some(cb) = ready_cb {
                let c_service_id = CString::new(service_id.replace('\0', ""))
                    .map_err(|_| "invalid service identifier".to_string())?;
                let c_keys: Vec<CString> = txt
                    .iter()
                    .map(|(k, _)| CString::new(k.replace('\0', "")).unwrap_or_default())
                    .collect();
                let c_vals: Vec<CString> = txt
                    .iter()
                    .map(|(_, v)| CString::new(v.replace('\0', "")).unwrap_or_default())
                    .collect();
                let key_ptrs: Vec<*const c_char> = c_keys.iter().map(|s| s.as_ptr()).collect();
                let val_ptrs: Vec<*const c_char> = c_vals.iter().map(|s| s.as_ptr()).collect();
                cb(
                    c_service_id.as_ptr(),
                    port,
                    if key_ptrs.is_empty() {
                        null()
                    } else {
                        key_ptrs.as_ptr()
                    },
                    if val_ptrs.is_empty() {
                        null()
                    } else {
                        val_ptrs.as_ptr()
                    },
                    key_ptrs.len(),
                    ctx.0,
                );
            }

            let stream = tokio::select! {
                _ = wait_cancelled(Arc::clone(&cancelled), Arc::clone(&notify)) => {
                    return Ok(None);
                }
                res = listener.accept() => {
                    let (stream, _peer) = res.map_err(|e| format!("accept failed: {e}"))?;
                    stream
                }
            };

            let socket = RpPairingSocket::new_device(stream);
            let mut host = PairableHost::new(socket, host_info);

            let pairing_res = tokio::select! {
                _ = wait_cancelled(Arc::clone(&cancelled), Arc::clone(&notify)) => {
                    return Ok(None);
                }
                res = host.accept(&mut pairing_file, |pin| {
                    let cb = pin_cb;
                    let raw_ctx = ctx.0;
                    async move {
                        if let Some(f) = cb {
                            if let Ok(c_pin) = CString::new(pin.replace('\0', "")) {
                                f(c_pin.as_ptr(), raw_ctx);
                            }
                        }
                    }
                }) => res
            };

            pairing_res.map_err(|e| format!("remote pairing failed: {e}"))?;
            Ok(Some(pairing_file.to_bytes()))
        });

        match outcome {
            Ok(None) => cancelled_result(),
            Ok(Some(bytes)) => {
                let mut boxed = bytes.into_boxed_slice();
                let len = boxed.len();
                let ptr = boxed.as_mut_ptr();
                std::mem::forget(boxed);
                RewindBoxRpPairResult {
                    status: 0,
                    error_message: null_mut(),
                    plist_bytes: ptr,
                    plist_len: len,
                }
            }
            Err(msg) => error_result(-3, msg),
        }
    }));

    match run_result {
        Ok(res) => res,
        Err(_) => error_result(-4, "unexpected panic in pairing runtime"),
    }
}
