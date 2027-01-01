//! Computer-side control over a paired iPhone: RPPairing -> TLS-PSK -> RSD.
//!
//! The app acts as the host that the iPhone paired with. Once the loopback VPN
//! routes 10.7.0.1 back to this app, we can open the RemotePairing tunnel and
//! talk to lockdown / installation_proxy / screenshotr / diagnostics_relay.

use std::ffi::c_char;
use std::net::IpAddr;
use std::ptr;
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use idevice::remote_pairing::{
    connect_tls_psk_tunnel_native, RemotePairingClient, RpPairingFile, RpPairingSocket,
};
use idevice::diagnostics_relay::DiagnosticsRelayClient;
use idevice::installation_proxy::InstallationProxyClient;
use idevice::lockdown::LockdownClient;
use idevice::rsd::RsdHandshake;
use idevice::screenshotr::ScreenshotService;
use idevice::tcp::handle::AdapterHandle;
use idevice::RsdService;
use serde_json::{json, Value};
use tokio::net::TcpStream;

const RSD_PORT: u16 = 49152;
const DEFAULT_DEVICE_IP: &str = "10.7.0.1";

struct DeviceSession {
    adapter: AdapterHandle,
    handshake: RsdHandshake,
}

static SESSION: Mutex<Option<DeviceSession>> = Mutex::new(None);
static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();

fn runtime() -> &'static tokio::runtime::Runtime {
    RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .expect("device runtime")
    })
}

fn error_out(out: *mut *mut c_char, message: impl Into<String>) {
    if !out.is_null() {
        let value = std::ffi::CString::new(message.into()).unwrap_or_default();
        unsafe {
            *out = value.into_raw();
        }
    }
}

fn string_out(out: *mut *mut c_char, message: String) {
    if !out.is_null() {
        let value = std::ffi::CString::new(message).unwrap_or_default();
        unsafe {
            *out = value.into_raw();
        }
    }
}

async fn connect_device(
    pairing: RpPairingFile,
    device_ip: IpAddr,
    host: String,
) -> Result<DeviceSession, String> {
    let stream = tokio::time::timeout(
        Duration::from_secs(8),
        TcpStream::connect((device_ip, RSD_PORT)),
    )
    .await
    .map_err(|_| format!("连接 {device_ip}:{RSD_PORT} 超时（回环 VPN 是否已连接？）"))?
    .map_err(|e| format!("无法连接 {device_ip}:{RSD_PORT}：{e}"))?;

    let mut rpc = RemotePairingClient::new(RpPairingSocket::new(stream), &host);
    let mut pairing = pairing;
    rpc.attempt_pair_verify()
        .await
        .map_err(|e| format!("pair-verify 失败：{e}"))?;
    rpc.validate_pairing(&mut pairing)
        .await
        .map_err(|e| format!("配对校验失败（配对文件可能已失效，需要重新配对）：{e}"))?;

    let tunnel_port = rpc
        .create_tcp_listener()
        .await
        .map_err(|e| format!("设备未开放隧道端口：{e}"))?;

    let tunnel_stream = tokio::time::timeout(
        Duration::from_secs(8),
        TcpStream::connect((device_ip, tunnel_port)),
    )
    .await
    .map_err(|_| format!("连接隧道端口 {device_ip}:{tunnel_port} 超时"))?
    .map_err(|e| format!("无法连接隧道端口 {tunnel_port}：{e}"))?;

    let tunnel = connect_tls_psk_tunnel_native(tunnel_stream, rpc.encryption_key())
        .await
        .map_err(|e| format!("TLS-PSK/CDTunnel 握手失败：{e}"))?;

    let client_ip: IpAddr = tunnel
        .info
        .client_address
        .parse()
        .map_err(|e| format!("无效的客户端隧道地址：{e}"))?;
    let server_ip: IpAddr = tunnel
        .info
        .server_address
        .parse()
        .map_err(|e| format!("无效的设备隧道地址：{e}"))?;
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = if tunnel.info.server_rsd_port == 0 {
        RSD_PORT
    } else {
        tunnel.info.server_rsd_port
    };

    let raw = tunnel.into_inner();
    let mut adapter = idevice::tcp::adapter::Adapter::new(Box::new(raw), client_ip, server_ip);
    adapter.set_mss(mtu.min(8192).saturating_sub(60));
    let mut adapter = adapter.to_async_handle();
    let rsd_stream = adapter
        .connect(rsd_port)
        .await
        .map_err(|e| format!("无法连接设备 RSD 服务：{e}"))?;
    let handshake = RsdHandshake::new(rsd_stream)
        .await
        .map_err(|e| format!("RSD 握手失败：{e}"))?;

    Ok(DeviceSession { adapter, handshake })
}

#[no_mangle]
pub unsafe extern "C" fn ib_device_connect(
    pairing: *const u8,
    pairing_len: usize,
    device_ip: *const c_char,
    host_name: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    if pairing.is_null() || pairing_len == 0 {
        error_out(error, "配对文件为空");
        return 1;
    }
    let pairing_bytes = unsafe { std::slice::from_raw_parts(pairing, pairing_len) };
    let pairing_file = match RpPairingFile::from_bytes(pairing_bytes) {
        Ok(file) => file,
        Err(e) => {
            error_out(error, format!("无法读取配对文件：{e}"));
            return 1;
        }
    };
    let ip_text = crate::req_str(device_ip)
        .unwrap_or(DEFAULT_DEVICE_IP)
        .trim()
        .to_string();
    let device_ip: IpAddr = match ip_text.parse() {
        Ok(ip) => ip,
        Err(e) => {
            error_out(error, format!("无效的设备地址 {ip_text}：{e}"));
            return 1;
        }
    };
    let host = crate::req_str(host_name)
        .unwrap_or("iBridge")
        .to_string();

    let result = runtime().block_on(connect_device(pairing_file, device_ip, host));
    match result {
        Ok(session) => {
            if let Ok(mut slot) = SESSION.lock() {
                *slot = Some(session);
            }
            0
        }
        Err(message) => {
            error_out(error, message);
            1
        }
    }
}

#[no_mangle]
pub extern "C" fn ib_device_disconnect() {
    if let Ok(mut slot) = SESSION.lock() {
        *slot = None;
    }
}

#[no_mangle]
pub extern "C" fn ib_device_connected() -> i32 {
    SESSION
        .lock()
        .map(|slot| if slot.is_some() { 1 } else { 0 })
        .unwrap_or(0)
}

fn plist_string(value: &plist::Value) -> String {
    match value {
        plist::Value::String(v) => v.clone(),
        plist::Value::Integer(v) => v.to_string(),
        plist::Value::Real(v) => v.to_string(),
        plist::Value::Boolean(v) => v.to_string(),
        plist::Value::Data(v) => v
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<Vec<_>>()
            .join(""),
        other => format!("{other:?}"),
    }
}

async fn with_session<T, F, Fut>(action: F) -> Result<T, String>
where
    F: FnOnce(DeviceSession) -> Fut,
    Fut: std::future::Future<Output = Result<(DeviceSession, T), String>>,
{
    let session = SESSION
        .lock()
        .map_err(|_| "设备会话锁失败".to_string())?
        .take()
        .ok_or_else(|| "尚未连接设备".to_string())?;
    let result = action(session).await;
    match result {
        Ok((session, value)) => {
            if let Ok(mut slot) = SESSION.lock() {
                *slot = Some(session);
            }
            Ok(value)
        }
        Err(e) => Err(e),
    }
}

#[no_mangle]
pub unsafe extern "C" fn ib_device_info(out_json: *mut *mut c_char, error: *mut *mut c_char) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut lockdown = session
            .handshake
            .connect::<LockdownClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 lockdown 失败：{e}"))?;
        let keys = [
            "DeviceName",
            "ProductType",
            "ProductVersion",
            "BuildVersion",
            "SerialNumber",
            "UniqueDeviceID",
            "CPUArchitecture",
            "HardwareModel",
            "ModelNumber",
            "RegionInfo",
        ];
        let mut map = serde_json::Map::new();
        for key in keys {
            if let Ok(value) = lockdown.get_value(Some(key), None).await {
                map.insert(key.to_string(), Value::String(plist_string(&value)));
            }
        }
        Ok((session, Value::Object(map)))
    }));
    match result {
        Ok(value) => {
            string_out(out_json, value.to_string());
            0
        }
        Err(message) => {
            error_out(error, message);
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn ib_device_list_apps(
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<InstallationProxyClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 installation_proxy 失败：{e}"))?;
        let apps = client
            .get_apps(Some("User"), None)
            .await
            .map_err(|e| format!("读取应用列表失败：{e}"))?;
        let mut list: Vec<Value> = apps
            .into_iter()
            .map(|(bundle_id, info)| {
                let dict = info.as_dictionary();
                let get = |key: &str| {
                    dict.and_then(|d| d.get(key))
                        .and_then(|v| v.as_string())
                        .unwrap_or("")
                        .to_string()
                };
                json!({
                    "bundle_id": bundle_id,
                    "name": get("CFBundleDisplayName").is_empty().then(|| get("CFBundleName")).filter(|s| !s.is_empty()).unwrap_or_else(|| bundle_id.clone()),
                    "version": get("CFBundleShortVersionString"),
                    "type": get("ApplicationType"),
                })
            })
            .collect();
        list.sort_by(|a, b| {
            a["name"]
                .as_str()
                .unwrap_or("")
                .cmp(b["name"].as_str().unwrap_or(""))
        });
        Ok((session, Value::Array(list)))
    }));
    match result {
        Ok(value) => {
            string_out(out_json, value.to_string());
            0
        }
        Err(message) => {
            error_out(error, message);
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn ib_device_screenshot(
    out_data: *mut *mut u8,
    out_len: *mut usize,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut service = session
            .handshake
            .connect::<ScreenshotService>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 screenshotr 失败：{e}"))?;
        let data = service
            .take_screenshot()
            .await
            .map_err(|e| format!("截图失败：{e}"))?;
        Ok((session, data))
    }));
    match result {
        Ok(data) => {
            let boxed = data.into_boxed_slice();
            if !out_len.is_null() {
                unsafe {
                    *out_len = boxed.len();
                }
            }
            if !out_data.is_null() {
                unsafe {
                    *out_data = Box::into_raw(boxed) as *mut u8;
                }
            }
            0
        }
        Err(message) => {
            error_out(error, message);
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn ib_device_power(
    action: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let action = crate::req_str(action).unwrap_or("").trim().to_string();
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut relay = session
            .handshake
            .connect::<DiagnosticsRelayClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 diagnostics_relay 失败：{e}"))?;
        match action.as_str() {
            "restart" => relay.restart().await.map_err(|e| format!("重启失败：{e}"))?,
            "shutdown" => relay.shutdown().await.map_err(|e| format!("关机失败：{e}"))?,
            "sleep" => relay.sleep().await.map_err(|e| format!("休眠失败：{e}"))?,
            other => return Err(format!("未知电源操作：{other}")),
        }
        Ok((session, ()))
    }));
    match result {
        Ok(()) => 0,
        Err(message) => {
            error_out(error, message);
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn ib_device_free_string(pointer: *mut c_char) {
    if !pointer.is_null() {
        drop(unsafe { std::ffi::CString::from_raw(pointer) });
    }
}

#[no_mangle]
pub unsafe extern "C" fn ib_device_free_bytes(bytes: *mut u8, len: usize) {
    if !bytes.is_null() {
        drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(bytes, len)) });
    }
}
