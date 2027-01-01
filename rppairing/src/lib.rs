//! On-device Remote Pairing (RPPairing) host for iOS 27+.
//!
//! The app advertises a `_remotepairing-pairable-host._tcp` Bonjour service
//! pointing at this TCP listener. The iPhone pairs with it from
//! Settings > Privacy & Security > Developer Mode, and this module returns the
//! resulting RPPairing plist bytes. Protocol implementation: idevice (MIT).

mod device;
mod sign;
mod wireguard;

use std::ffi::{c_char, c_void, CStr, CString};
use std::net::{Ipv4Addr, TcpListener};
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use idevice::remote_pairing::{PairableHost, PairableHostInfo, RpPairingFile, RpPairingSocket};
use tokio::sync::Notify;
use tokio::task::JoinSet;

const HOST_MODEL: &str = "Mac17,7";

pub(crate) fn cstr(value: &str) -> *mut c_char {
    CString::new(value).unwrap_or_default().into_raw()
}

pub(crate) fn req_str<'a>(pointer: *const c_char) -> Option<&'a str> {
    if pointer.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(pointer) }.to_str().ok()
}

#[no_mangle]
pub extern "C" fn ib_loopback_start() {
    wireguard::start();
}

#[no_mangle]
pub extern "C" fn ib_loopback_stop() {
    wireguard::stop();
}

#[no_mangle]
pub unsafe extern "C" fn ib_loopback_status(out_seen_ms: *mut i64) -> i32 {
    wireguard::status_ffi(out_seen_ms)
}

#[no_mangle]
pub extern "C" fn ib_loopback_config() -> *mut c_char {
    wireguard::config_ffi()
}

pub type IbRpPinCallback = Option<extern "C" fn(pin: *const c_char, context: *mut c_void)>;

#[derive(Clone, Copy)]
struct PinSink {
    callback: IbRpPinCallback,
    context: *mut c_void,
}

unsafe impl Send for PinSink {}
unsafe impl Sync for PinSink {}

impl PinSink {
    fn show(&self, pin: String) {
        if let (Some(callback), Ok(value)) = (self.callback, CString::new(pin)) {
            callback(value.as_ptr(), self.context);
        }
    }
}

enum Failure {
    Cancelled,
    Error(String),
}

fn set_error(out: *mut *mut c_char, message: impl Into<Vec<u8>>) {
    if !out.is_null() {
        let value = CString::new(message.into()).unwrap_or_default();
        unsafe {
            *out = value.into_raw();
        }
    }
}

pub struct IbRpPairing {
    port: u16,
    service_name: CString,
    txt: Vec<(CString, CString)>,
    listener: Mutex<Option<TcpListener>>,
    identity: Mutex<Option<(RpPairingFile, PairableHostInfo)>>,
    cancelled: AtomicBool,
    cancel: Notify,
}

#[no_mangle]
pub unsafe extern "C" fn ib_rp_new(name: *const c_char, error: *mut *mut c_char) -> *mut IbRpPairing {
    if name.is_null() {
        set_error(error, "missing host name");
        return ptr::null_mut();
    }
    let name = match unsafe { CStr::from_ptr(name) }.to_str() {
        Ok(value) if !value.is_empty() => value.to_string(),
        _ => {
            set_error(error, "invalid host name");
            return ptr::null_mut();
        }
    };

    let listener = match TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0)) {
        Ok(listener) => listener,
        Err(e) => {
            set_error(error, format!("could not open pairing port: {e}"));
            return ptr::null_mut();
        }
    };
    let port = match listener
        .local_addr()
        .and_then(|addr| listener.set_nonblocking(true).map(|_| addr.port()))
    {
        Ok(port) => port,
        Err(e) => {
            set_error(error, format!("could not open pairing port: {e}"));
            return ptr::null_mut();
        }
    };

    let pairing_file = RpPairingFile::generate(&name);
    let host_info = PairableHostInfo::generate(&name, HOST_MODEL);
    let identifier = pairing_file.identifier.clone();
    let txt = host_info
        .mdns_txt_records(&identifier)
        .into_iter()
        .filter_map(|(key, value)| Some((CString::new(key).ok()?, CString::new(value).ok()?)))
        .collect();

    Box::into_raw(Box::new(IbRpPairing {
        port,
        service_name: CString::new(identifier).unwrap_or_default(),
        txt,
        listener: Mutex::new(Some(listener)),
        identity: Mutex::new(Some((pairing_file, host_info))),
        cancelled: AtomicBool::new(false),
        cancel: Notify::new(),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn ib_rp_port(session: *const IbRpPairing) -> u16 {
    unsafe { &*session }.port
}

#[no_mangle]
pub unsafe extern "C" fn ib_rp_service_name(session: *const IbRpPairing) -> *const c_char {
    unsafe { &*session }.service_name.as_ptr()
}

#[no_mangle]
pub unsafe extern "C" fn ib_rp_txt_count(session: *const IbRpPairing) -> usize {
    unsafe { &*session }.txt.len()
}

#[no_mangle]
pub unsafe extern "C" fn ib_rp_txt_key(session: *const IbRpPairing, index: usize) -> *const c_char {
    unsafe { &*session }
        .txt
        .get(index)
        .map_or(ptr::null(), |(key, _)| key.as_ptr())
}

#[no_mangle]
pub unsafe extern "C" fn ib_rp_txt_value(session: *const IbRpPairing, index: usize) -> *const c_char {
    unsafe { &*session }
        .txt
        .get(index)
        .map_or(ptr::null(), |(_, value)| value.as_ptr())
}

#[no_mangle]
pub unsafe extern "C" fn ib_rp_accept(
    session: *const IbRpPairing,
    pin_callback: IbRpPinCallback,
    pin_context: *mut c_void,
    out_plist: *mut *mut u8,
    out_len: *mut usize,
    out_device_name: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let session = unsafe { &*session };
    let listener = session.listener.lock().ok().and_then(|mut value| value.take());
    let identity = session.identity.lock().ok().and_then(|mut value| value.take());
    let (Some(listener), Some((pairing_file, host_info))) = (listener, identity) else {
        set_error(error, "this pairing session has already been used");
        return 1;
    };

    let runtime = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(e) => {
            set_error(error, format!("could not start pairing runtime: {e}"));
            return 1;
        }
    };

    let sink = PinSink {
        callback: pin_callback,
        context: pin_context,
    };

    match runtime.block_on(accept_pairing(session, listener, pairing_file, host_info, sink)) {
        Ok((file, device_name)) => {
            let bytes = file.to_bytes().into_boxed_slice();
            if !out_len.is_null() {
                unsafe {
                    *out_len = bytes.len();
                }
            }
            if !out_plist.is_null() {
                unsafe {
                    *out_plist = Box::into_raw(bytes) as *mut u8;
                }
            }
            if !out_device_name.is_null() {
                unsafe {
                    *out_device_name = CString::new(device_name).unwrap_or_default().into_raw();
                }
            }
            0
        }
        Err(Failure::Cancelled) => 2,
        Err(Failure::Error(message)) => {
            set_error(error, message);
            1
        }
    }
}

async fn attempt_pairing(
    stream: tokio::net::TcpStream,
    mut file: RpPairingFile,
    host_info: PairableHostInfo,
    sink: PinSink,
    pin_shown: Arc<AtomicBool>,
) -> Result<(RpPairingFile, String), idevice::IdeviceError> {
    let mut host = PairableHost::new(RpPairingSocket::new_device(stream), host_info);
    let peer = host
        .accept(&mut file, |pin| {
            pin_shown.store(true, Ordering::SeqCst);
            sink.show(pin);
            async {}
        })
        .await?;
    Ok((file, peer.name))
}

async fn accept_pairing(
    session: &IbRpPairing,
    listener: TcpListener,
    pairing_file: RpPairingFile,
    host_info: PairableHostInfo,
    sink: PinSink,
) -> Result<(RpPairingFile, String), Failure> {
    let listener = tokio::net::TcpListener::from_std(listener)
        .map_err(|e| Failure::Error(format!("could not listen for device: {e}")))?;
    let pin_shown = Arc::new(AtomicBool::new(false));

    let pair = async {
        let mut attempts = JoinSet::new();
        loop {
            tokio::select! {
                connection = listener.accept() => {
                    let (stream, _) = connection
                        .map_err(|e| Failure::Error(format!("could not accept device connection: {e}")))?;
                    attempts.spawn(attempt_pairing(
                        stream,
                        pairing_file.clone(),
                        host_info.clone(),
                        sink,
                        pin_shown.clone(),
                    ));
                }
                Some(done) = attempts.join_next() => match done {
                    Ok(Ok(paired)) => return Ok(paired),
                    _ if !pin_shown.load(Ordering::SeqCst) => continue,
                    Ok(Err(e)) => return Err(Failure::Error(format!("pairing failed: {e}"))),
                    Err(e) => return Err(Failure::Error(format!("pairing failed: {e}"))),
                },
            }
        }
    };

    if session.cancelled.load(Ordering::SeqCst) {
        return Err(Failure::Cancelled);
    }
    tokio::select! {
        biased;
        _ = session.cancel.notified() => Err(Failure::Cancelled),
        result = pair => result,
    }
}

#[no_mangle]
pub unsafe extern "C" fn ib_rp_cancel(session: *const IbRpPairing) {
    let session = unsafe { &*session };
    session.cancelled.store(true, Ordering::SeqCst);
    session.cancel.notify_one();
}

#[no_mangle]
pub unsafe extern "C" fn ib_rp_free(session: *mut IbRpPairing) {
    if !session.is_null() {
        drop(unsafe { Box::from_raw(session) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn ib_rp_bytes_free(bytes: *mut u8, len: usize) {
    if !bytes.is_null() {
        drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(bytes, len)) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn ib_rp_string_free(string: *mut c_char) {
    if !string.is_null() {
        drop(unsafe { CString::from_raw(string) });
    }
}
