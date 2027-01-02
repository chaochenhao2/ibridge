//! Computer-side control over a paired iPhone: RPPairing -> TLS-PSK -> RSD.
//!
//! The app acts as the host that the iPhone paired with. Once the loopback VPN
//! routes 10.7.0.1 back to this app, we can open the RemotePairing tunnel and
//! talk to lockdown / installation_proxy / screenshotr / diagnostics_relay.

use std::ffi::c_char;
use std::net::IpAddr;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use idevice::remote_pairing::{
    connect_tls_psk_tunnel_native, RemotePairingClient, RpPairingFile, RpPairingSocket,
};
use idevice::afc::opcode::AfcFopenMode;
use idevice::afc::AfcClient;
use futures_util::StreamExt;
use idevice::core_device::display_stream::{
    build_screen_audio_offer, build_screen_video_offer, build_start_audio_parameters,
    build_start_video_parameters, CallInfoBlob, DisplayServiceClient, HevcDepacketizer,
    RtpPacket,
};
use idevice::core_device::{
    AppServiceClient, ButtonState, ConfigurationServiceClient, DiagnostisServiceClient,
    IndigoHidClient, OrientationServiceClient, PasteboardServiceClient, RotationDirection,
    UniversalHidServiceClient, UserInterfaceStyle,
};
use idevice::crashreportcopymobile::CrashReportCopyMobileClient;
use idevice::house_arrest::HouseArrestClient;
use idevice::misagent::MisagentClient;
use idevice::pcapd::PcapdClient;
use idevice::dvt::device_info::DeviceInfoClient;
use idevice::dvt::energy_monitor::{EnergyMonitorClient, EnergySample};
use idevice::dvt::graphics::GraphicsClient;
use idevice::dvt::location_simulation::LocationSimulationClient;
use idevice::dvt::network_monitor::{NetworkEvent, NetworkMonitorClient};
use idevice::dvt::process_control::ProcessControlClient;
use idevice::dvt::sysmontap::{SysmontapClient, SysmontapConfig, SysmontapSample};
use idevice::dvt::remote_server::RemoteServerClient;
use idevice::mobile_image_mounter::ImageMounter;
use idevice::mobilebackup2::{FsBackupDelegate, MobileBackup2Client};
use idevice::notification_proxy::NotificationProxyClient;
use idevice::os_trace_relay::{LogLevel, OsTraceRelayClient};
use idevice::debug_proxy::{DebugProxyClient, DebugserverCommand};
use idevice::diagnostics_relay::DiagnosticsRelayClient;
use idevice::installation_proxy::InstallationProxyClient;
use idevice::lockdown::LockdownClient;
use idevice::rsd::RsdHandshake;
use idevice::screenshotr::ScreenshotService;
use idevice::springboardservices::SpringBoardServicesClient;
use idevice::syslog_relay::SyslogRelayClient;
use idevice::tcp::handle::AdapterHandle;
use idevice::{ReadWrite, RsdService};
use serde_json::{json, Value};
use tokio::net::TcpStream;

const RSD_PORT: u16 = 49152;
const DEFAULT_DEVICE_IP: &str = "10.7.0.1";

struct DeviceSession {
    adapter: AdapterHandle,
    handshake: RsdHandshake,
}

static SESSION: Mutex<Option<DeviceSession>> = Mutex::new(None);
static DEBUG_SESSION: Mutex<Option<DebugProxyClient<Box<dyn ReadWrite>>>> = Mutex::new(None);
static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
static DISPLAY_STOP: AtomicBool = AtomicBool::new(false);
static DISPLAY_ACTIVE: AtomicBool = AtomicBool::new(false);
static DISPLAY_DISCARD: AtomicBool = AtomicBool::new(false);
pub type IbFrameCallback =
    Option<unsafe extern "C" fn(*mut std::ffi::c_void, *const u8, usize)>;

pub(crate) fn runtime() -> &'static tokio::runtime::Runtime {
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
    DISPLAY_STOP.store(true, Ordering::Relaxed);
    DISPLAY_DISCARD.store(true, Ordering::Relaxed);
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
pub unsafe extern "C" fn ib_device_launch_app(
    bundle_id: *const c_char,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let bundle = crate::req_str(bundle_id).unwrap_or("").trim().to_string();
    if bundle.is_empty() {
        error_out(error, "应用 Bundle ID 为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut service = session
            .handshake
            .connect::<AppServiceClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 appservice 失败：{e}"))?;
        let launched = service
            .launch_application(bundle, &[], true, false, None, None, None)
            .await
            .map_err(|e| format!("启动应用失败：{e}"))?;
        Ok((session, json!({"pid": launched.pid})))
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
pub unsafe extern "C" fn ib_device_uninstall_app(
    bundle_id: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let bundle = crate::req_str(bundle_id).unwrap_or("").trim().to_string();
    if bundle.is_empty() {
        error_out(error, "应用 Bundle ID 为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<InstallationProxyClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 installation_proxy 失败：{e}"))?;
        client
            .uninstall(bundle, None)
            .await
            .map_err(|e| format!("卸载应用失败：{e}"))?;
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
pub unsafe extern "C" fn ib_device_list_dir(
    path: *const c_char,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let path = crate::req_str(path).unwrap_or("/").trim().to_string();
    let path = if path.is_empty() { "/".to_string() } else { path };
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut afc = session
            .handshake
            .connect::<AfcClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 AFC 失败：{e}"))?;
        let names = afc
            .list_dir(path.clone())
            .await
            .map_err(|e| format!("读取目录失败：{e}"))?;
        let mut entries = Vec::new();
        for name in names {
            if name == "." || name == ".." {
                continue;
            }
            let full = if path == "/" {
                format!("/{name}")
            } else {
                format!("{}/{}", path.trim_end_matches('/'), name)
            };
            let (size, kind) = match afc.get_file_info_raw(full).await {
                Ok(info) => (
                    info.get("st_size").cloned().unwrap_or_default(),
                    info.get("st_ifmt").cloned().unwrap_or_default(),
                ),
                Err(_) => (String::new(), String::new()),
            };
            entries.push(json!({"name": name, "size": size, "type": kind}));
        }
        Ok((session, Value::Array(entries)))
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
pub unsafe extern "C" fn ib_device_read_file(
    path: *const c_char,
    out_data: *mut *mut u8,
    out_len: *mut usize,
    error: *mut *mut c_char,
) -> i32 {
    let path = crate::req_str(path).unwrap_or("").trim().to_string();
    if path.is_empty() {
        error_out(error, "文件路径为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut afc = session
            .handshake
            .connect::<AfcClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 AFC 失败：{e}"))?;
        let mut file = afc
            .open(path, AfcFopenMode::RdOnly)
            .await
            .map_err(|e| format!("打开文件失败：{e}"))?;
        let data = file
            .read_entire()
            .await
            .map_err(|e| format!("读取文件失败：{e}"))?;
        let _ = file.close().await;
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
pub unsafe extern "C" fn ib_device_write_file(
    path: *const c_char,
    data: *const u8,
    data_len: usize,
    error: *mut *mut c_char,
) -> i32 {
    let path = crate::req_str(path).unwrap_or("").trim().to_string();
    if path.is_empty() || data.is_null() {
        error_out(error, "文件路径或数据为空");
        return 1;
    }
    let bytes = unsafe { std::slice::from_raw_parts(data, data_len) }.to_vec();
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut afc = session
            .handshake
            .connect::<AfcClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 AFC 失败：{e}"))?;
        let mut file = afc
            .open(path, AfcFopenMode::WrOnly)
            .await
            .map_err(|e| format!("打开文件写入失败：{e}"))?;
        file.write_entire(&bytes)
            .await
            .map_err(|e| format!("写入文件失败：{e}"))?;
        let _ = file.close().await;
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
pub unsafe extern "C" fn ib_device_syslog(
    max_lines: i32,
    timeout_ms: i32,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let max_lines = max_lines.max(1) as usize;
    let timeout = Duration::from_millis(timeout_ms.max(100) as u64);
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<SyslogRelayClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 syslog_relay 失败：{e}"))?;
        let deadline = Instant::now() + timeout;
        let mut lines = Vec::new();
        while lines.len() < max_lines {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            match tokio::time::timeout(left.min(Duration::from_millis(800)), client.next()).await {
                Ok(Ok(line)) => lines.push(line),
                _ => break,
            }
        }
        Ok((session, json!(lines)))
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

fn extract_ipa(path: &str) -> Result<(std::path::PathBuf, std::path::PathBuf), String> {
    let file = std::fs::File::open(path).map_err(|e| format!("无法打开 IPA：{e}"))?;
    let mut archive =
        zip::ZipArchive::new(file).map_err(|e| format!("无法读取 IPA 压缩包：{e}"))?;
    let temp = std::env::temp_dir().join(format!("ibridge-ipa-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&temp);
    std::fs::create_dir_all(&temp).map_err(|e| format!("无法创建临时目录：{e}"))?;
    let mut app_name: Option<String> = None;

    for index in 0..archive.len() {
        let mut entry = archive
            .by_index(index)
            .map_err(|e| format!("读取 IPA 条目失败：{e}"))?;
        let name = entry.name().to_string();
        let Some(rest) = name.strip_prefix("Payload/") else {
            continue;
        };
        let mut components = rest.split('/');
        let Some(app) = components.next() else {
            continue;
        };
        if !app.ends_with(".app") {
            continue;
        }
        if app_name.is_none() {
            app_name = Some(app.to_string());
        }
        if app_name.as_deref() != Some(app) {
            continue;
        }
        let relative = components.collect::<Vec<_>>().join("/");
        let destination = if relative.is_empty() {
            temp.join(app)
        } else {
            temp.join(app).join(&relative)
        };
        if entry.is_dir() || name.ends_with('/') {
            std::fs::create_dir_all(&destination)
                .map_err(|e| format!("创建目录失败：{e}"))?;
        } else {
            if let Some(parent) = destination.parent() {
                std::fs::create_dir_all(parent).map_err(|e| format!("创建目录失败：{e}"))?;
            }
            let mut output =
                std::fs::File::create(&destination).map_err(|e| format!("写入文件失败：{e}"))?;
            std::io::copy(&mut entry, &mut output)
                .map_err(|e| format!("解压文件失败：{e}"))?;
        }
    }

    let app = app_name.ok_or_else(|| "IPA 中没有 Payload/*.app".to_string())?;
    let app_dir = temp.join(&app);
    Ok((temp, app_dir))
}

fn collect_upload_tree(
    root: &std::path::Path,
    current: &std::path::Path,
    dirs: &mut Vec<String>,
    files: &mut Vec<(String, std::path::PathBuf)>,
) -> Result<(), String> {
    let entries = std::fs::read_dir(current).map_err(|e| format!("读取目录失败：{e}"))?;
    for entry in entries {
        let entry = entry.map_err(|e| format!("读取目录项失败：{e}"))?;
        let path = entry.path();
        let relative = path
            .strip_prefix(root)
            .map_err(|e| format!("路径计算失败：{e}"))?
            .to_string_lossy()
            .replace('\\', "/");
        if path.is_dir() {
            dirs.push(relative);
            collect_upload_tree(root, &path, dirs, files)?;
        } else if path.is_file() {
            files.push((relative, path));
        }
    }
    Ok(())
}

async fn upload_app_bundle(
    afc: &mut AfcClient,
    remote_root: &str,
    local_root: &std::path::Path,
) -> Result<(), String> {
    let mut dirs = Vec::new();
    let mut files = Vec::new();
    collect_upload_tree(local_root, local_root, &mut dirs, &mut files)?;
    let _ = afc.mk_dir(remote_root).await;
    for dir in dirs {
        let _ = afc.mk_dir(format!("{remote_root}/{dir}")).await;
    }
    for (relative, path) in files {
        let bytes = std::fs::read(&path).map_err(|e| format!("读取文件失败：{e}"))?;
        let remote_path = format!("{remote_root}/{relative}");
        let mut file = afc
            .open(remote_path.clone(), AfcFopenMode::WrOnly)
            .await
            .map_err(|e| format!("上传 {remote_path} 失败：{e}"))?;
        file.write_entire(&bytes)
            .await
            .map_err(|e| format!("写入 {remote_path} 失败：{e}"))?;
        let _ = file.close().await;
    }
    Ok(())
}

pub type IbProgressCallback = Option<unsafe extern "C" fn(*mut std::ffi::c_void, u32)>;

#[derive(Clone, Copy)]
struct ProgressBridge {
    callback: IbProgressCallback,
    context: usize,
}

pub(crate) async fn install_local_app(local_app: &std::path::Path) -> Result<(), String> {
    install_local_app_progress(local_app, None, ptr::null_mut()).await
}

pub(crate) async fn install_local_app_progress(
    local_app: &std::path::Path,
    callback: IbProgressCallback,
    context: *mut std::ffi::c_void,
) -> Result<(), String> {
    let app_name = local_app
        .file_name()
        .map(|v| v.to_string_lossy().to_string())
        .unwrap_or_else(|| "App.app".to_string());
    let remote_root = format!("/PublicStaging/{app_name}");
    let local = local_app.to_path_buf();
    let bridge = ProgressBridge {
        callback,
        context: context as usize,
    };
    with_session(|mut session| async move {
        let mut afc = session
            .handshake
            .connect::<AfcClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 AFC 失败：{e}"))?;
        upload_app_bundle(&mut afc, &remote_root, &local).await?;

        let mut client = session
            .handshake
            .connect::<InstallationProxyClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 installation_proxy 失败：{e}"))?;
        let mut options = plist::Dictionary::new();
        options.insert(
            "PackageType".to_string(),
            plist::Value::String("Developer".to_string()),
        );
        client
            .install_with_callback(
                remote_root.clone(),
                Some(plist::Value::Dictionary(options)),
                move |(percent, _state)| {
                    let bridge = bridge;
                    async move {
                        if let Some(callback) = bridge.callback {
                            unsafe {
                                callback(
                                    bridge.context as *mut std::ffi::c_void,
                                    percent.min(100) as u32,
                                );
                            }
                        }
                    }
                },
                (),
            )
            .await
            .map_err(|e| format!("安装失败：{e}"))?;
        Ok((session, ()))
    })
    .await
}

#[no_mangle]
pub unsafe extern "C" fn ib_device_install_ipa_progress(
    ipa_path: *const c_char,
    callback: IbProgressCallback,
    context: *mut std::ffi::c_void,
    error: *mut *mut c_char,
) -> i32 {
    let path = crate::req_str(ipa_path).unwrap_or("").trim().to_string();
    if path.is_empty() {
        error_out(error, "IPA 路径为空");
        return 1;
    }
    let (temp, app_dir) = match extract_ipa(&path) {
        Ok(value) => value,
        Err(message) => {
            error_out(error, message);
            return 1;
        }
    };
    let result = runtime().block_on(install_local_app_progress(&app_dir, callback, context));
    let _ = std::fs::remove_dir_all(&temp);
    match result {
        Ok(()) => 0,
        Err(message) => {
            error_out(error, message);
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn ib_device_install_ipa(
    ipa_path: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let path = crate::req_str(ipa_path).unwrap_or("").trim().to_string();
    if path.is_empty() {
        error_out(error, "IPA 路径为空");
        return 1;
    }
    let (temp, app_dir) = match extract_ipa(&path) {
        Ok(value) => value,
        Err(message) => {
            error_out(error, message);
            return 1;
        }
    };
    let result = runtime().block_on(install_local_app(&app_dir));
    let _ = std::fs::remove_dir_all(&temp);
    match result {
        Ok(()) => 0,
        Err(message) => {
            error_out(error, message);
            1
        }
    }
}

#[no_mangle]
pub extern "C" fn ib_device_tap(x: i32, y: i32, error: *mut *mut c_char) -> i32 {
    if x < 0 || y < 0 {
        error_out(error, "坐标不能为负数");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut hid = session
            .handshake
            .connect::<UniversalHidServiceClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 HID 服务失败：{e}"))?;
        hid.tap(x as u16, y as u16)
            .await
            .map_err(|e| format!("点击失败：{e}"))?;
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
pub extern "C" fn ib_device_swipe(
    x1: i32,
    y1: i32,
    x2: i32,
    y2: i32,
    steps: i32,
    delay_ms: i32,
    error: *mut *mut c_char,
) -> i32 {
    if x1 < 0 || y1 < 0 || x2 < 0 || y2 < 0 {
        error_out(error, "坐标不能为负数");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut hid = session
            .handshake
            .connect::<UniversalHidServiceClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 HID 服务失败：{e}"))?;
        hid.drag(
            x1 as u16,
            y1 as u16,
            x2 as u16,
            y2 as u16,
            steps.max(1) as u32,
            delay_ms.max(1) as u64,
        )
        .await
        .map_err(|e| format!("滑动失败：{e}"))?;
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

fn hid_key(ch: char) -> Option<(u64, bool)> {
    match ch {
        'a'..='z' => Some((0x04 + (ch as u64 - 'a' as u64), false)),
        'A'..='Z' => Some((0x04 + (ch as u64 - 'A' as u64), true)),
        '1'..='9' => Some((0x1E + (ch as u64 - '1' as u64), false)),
        '0' => Some((0x27, false)),
        ' ' => Some((0x2C, false)),
        '\n' => Some((0x28, false)),
        '\t' => Some((0x2B, false)),
        '-' => Some((0x2D, false)),
        '_' => Some((0x2D, true)),
        '=' => Some((0x2E, false)),
        '+' => Some((0x2E, true)),
        '[' => Some((0x2F, false)),
        '{' => Some((0x2F, true)),
        ']' => Some((0x30, false)),
        '}' => Some((0x30, true)),
        '\\' => Some((0x31, false)),
        '|' => Some((0x31, true)),
        ';' => Some((0x33, false)),
        ':' => Some((0x33, true)),
        '\'' => Some((0x34, false)),
        '"' => Some((0x34, true)),
        '`' => Some((0x35, false)),
        '~' => Some((0x35, true)),
        ',' => Some((0x36, false)),
        '<' => Some((0x36, true)),
        '.' => Some((0x37, false)),
        '>' => Some((0x37, true)),
        '/' => Some((0x38, false)),
        '?' => Some((0x38, true)),
        '!' => Some((0x1E, true)),
        '@' => Some((0x1F, true)),
        '#' => Some((0x20, true)),
        '$' => Some((0x21, true)),
        '%' => Some((0x22, true)),
        '^' => Some((0x23, true)),
        '&' => Some((0x24, true)),
        '*' => Some((0x25, true)),
        '(' => Some((0x26, true)),
        ')' => Some((0x27, true)),
        _ => None,
    }
}

#[no_mangle]
pub extern "C" fn ib_device_type_text(text: *const c_char, error: *mut *mut c_char) -> i32 {
    let text = crate::req_str(text).unwrap_or("").to_string();
    if text.is_empty() {
        error_out(error, "输入文本为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut hid = session
            .handshake
            .connect::<IndigoHidClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 Indigo HID 失败：{e}"))?;
        for ch in text.chars() {
            let Some((usage, shift)) = hid_key(ch) else {
                return Err(format!("暂不支持输入字符：{ch}"));
            };
            if shift {
                hid.send_keyboard(0xE1, ButtonState::Down)
                    .await
                    .map_err(|e| format!("按键失败：{e}"))?;
            }
            hid.send_keyboard(usage, ButtonState::Down)
                .await
                .map_err(|e| format!("按键失败：{e}"))?;
            hid.send_keyboard(usage, ButtonState::Up)
                .await
                .map_err(|e| format!("按键失败：{e}"))?;
            if shift {
                hid.send_keyboard(0xE1, ButtonState::Up)
                    .await
                    .map_err(|e| format!("按键失败：{e}"))?;
            }
            tokio::time::sleep(Duration::from_millis(8)).await;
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
pub extern "C" fn ib_device_clipboard_get(
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut pasteboard = session
            .handshake
            .connect::<PasteboardServiceClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接剪贴板服务失败：{e}"))?;
        let snapshot = pasteboard
            .get("general")
            .await
            .map_err(|e| format!("读取剪贴板失败：{e}"))?;
        Ok((session, json!({"text": snapshot.text().unwrap_or_default()})))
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
pub extern "C" fn ib_device_clipboard_set(text: *const c_char, error: *mut *mut c_char) -> i32 {
    let text = crate::req_str(text).unwrap_or("").to_string();
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut pasteboard = session
            .handshake
            .connect::<PasteboardServiceClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接剪贴板服务失败：{e}"))?;
        pasteboard
            .set_text(&text, "general")
            .await
            .map_err(|e| format!("写入剪贴板失败：{e}"))?;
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
pub extern "C" fn ib_device_rotate(
    direction: *const c_char,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let direction = crate::req_str(direction).unwrap_or("right").trim().to_lowercase();
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut service = session
            .handshake
            .connect::<OrientationServiceClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接方向服务失败：{e}"))?;
        let dir = if direction == "left" {
            RotationDirection::Left
        } else {
            RotationDirection::Right
        };
        let state = service
            .rotate(dir)
            .await
            .map_err(|e| format!("旋转失败：{e}"))?;
        Ok((session, json!({"orientation": format!("{:?}", state.orientation), "locked": state.locked})))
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
pub extern "C" fn ib_device_processes(
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut service = session
            .handshake
            .connect::<AppServiceClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 appservice 失败：{e}"))?;
        let processes = service
            .list_processes()
            .await
            .map_err(|e| format!("读取进程列表失败：{e}"))?;
        let list: Vec<Value> = processes
            .into_iter()
            .map(|process| {
                json!({
                    "pid": process.pid,
                    "path": process.executable_url.map(|url| url.relative).unwrap_or_default(),
                })
            })
            .collect();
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
pub extern "C" fn ib_device_kill_process(pid: i32, error: *mut *mut c_char) -> i32 {
    if pid <= 0 {
        error_out(error, "无效的 PID");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut service = session
            .handshake
            .connect::<AppServiceClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 appservice 失败：{e}"))?;
        service
            .send_signal(pid as u32, 9)
            .await
            .map_err(|e| format!("结束进程失败：{e}"))?;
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
pub extern "C" fn ib_device_set_location(
    latitude: f64,
    longitude: f64,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut remote = session
            .handshake
            .connect::<RemoteServerClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 DVT 服务失败：{e}"))?;
        let mut location = LocationSimulationClient::new(&mut remote)
            .await
            .map_err(|e| format!("打开定位模拟通道失败：{e}"))?;
        location
            .set(latitude, longitude)
            .await
            .map_err(|e| format!("设置模拟定位失败：{e}"))?;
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
pub extern "C" fn ib_device_clear_location(error: *mut *mut c_char) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut remote = session
            .handshake
            .connect::<RemoteServerClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 DVT 服务失败：{e}"))?;
        let mut location = LocationSimulationClient::new(&mut remote)
            .await
            .map_err(|e| format!("打开定位模拟通道失败：{e}"))?;
        location
            .clear()
            .await
            .map_err(|e| format!("清除模拟定位失败：{e}"))?;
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
pub extern "C" fn ib_device_sysdiagnose(
    out_data: *mut *mut u8,
    out_len: *mut usize,
    out_name: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut service = session
            .handshake
            .connect::<DiagnostisServiceClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接诊断服务失败：{e}"))?;
        let mut response = service
            .capture_sysdiagnose(false)
            .await
            .map_err(|e| format!("启动系统诊断失败：{e}"))?;
        let filename = response.preferred_filename.clone();
        let mut bytes = Vec::with_capacity(response.expected_length);
        while let Some(chunk) = response.stream.next().await {
            let chunk = chunk.map_err(|e| format!("读取诊断数据失败：{e}"))?;
            bytes.extend_from_slice(&chunk);
        }
        Ok((session, (bytes, filename)))
    }));
    match result {
        Ok((bytes, filename)) => {
            let boxed = bytes.into_boxed_slice();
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
            string_out(out_name, filename);
            0
        }
        Err(message) => {
            error_out(error, message);
            1
        }
    }
}

#[no_mangle]
pub extern "C" fn ib_device_backup(
    backup_root: *const c_char,
    udid: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let root = crate::req_str(backup_root).unwrap_or("").trim().to_string();
    let udid = crate::req_str(udid).unwrap_or("").trim().to_string();
    if root.is_empty() {
        error_out(error, "备份目录为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<MobileBackup2Client>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 mobilebackup2 失败：{e}"))?;
        let source = if udid.is_empty() { None } else { Some(udid.as_str()) };
        client
            .backup_from_path(
                std::path::Path::new(&root),
                source,
                None,
                &FsBackupDelegate,
            )
            .await
            .map_err(|e| format!("备份失败：{e}"))?;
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
pub extern "C" fn ib_device_restore(
    backup_root: *const c_char,
    udid: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let root = crate::req_str(backup_root).unwrap_or("").trim().to_string();
    let udid = crate::req_str(udid).unwrap_or("").trim().to_string();
    if root.is_empty() {
        error_out(error, "备份目录为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<MobileBackup2Client>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 mobilebackup2 失败：{e}"))?;
        let source = if udid.is_empty() { None } else { Some(udid.as_str()) };
        client
            .restore_from_path(
                std::path::Path::new(&root),
                source,
                None,
                &FsBackupDelegate,
            )
            .await
            .map_err(|e| format!("恢复失败：{e}"))?;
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
pub extern "C" fn ib_device_button(name: *const c_char, error: *mut *mut c_char) -> i32 {
    let name = crate::req_str(name).unwrap_or("").trim().to_lowercase();
    let (usage_page, usage_code, hold_ms): (u64, u64, u64) = match name.as_str() {
        "home" => (0x0C, 0x40, 80),
        "power" | "lock" | "sleep" => (0x0C, 0x30, 200),
        "volume-up" => (0x0C, 0xE9, 80),
        "volume-down" => (0x0C, 0xEA, 80),
        "mute" => (0x0C, 0xE2, 80),
        "siri" => (0x0C, 0xCF, 1200),
        _ => {
            error_out(error, format!("未知按键：{name}"));
            return 1;
        }
    };
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut hid = session
            .handshake
            .connect::<IndigoHidClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 Indigo HID 失败：{e}"))?;
        hid.send_button(usage_page, usage_code, ButtonState::Down)
            .await
            .map_err(|e| format!("按键按下失败：{e}"))?;
        tokio::time::sleep(Duration::from_millis(hold_ms)).await;
        hid.send_button(usage_page, usage_code, ButtonState::Up)
            .await
            .map_err(|e| format!("按键抬起失败：{e}"))?;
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
pub extern "C" fn ib_device_delete_path(path: *const c_char, error: *mut *mut c_char) -> i32 {
    let path = crate::req_str(path).unwrap_or("").trim().to_string();
    if path.is_empty() || path == "/" {
        error_out(error, "无效路径");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut afc = session
            .handshake
            .connect::<AfcClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 AFC 失败：{e}"))?;
        let is_dir = afc
            .get_file_info_raw(path.clone())
            .await
            .ok()
            .and_then(|info| info.get("st_ifmt").cloned())
            .map(|kind| kind.contains("Directory"))
            .unwrap_or(false);
        if is_dir {
            afc.remove_all(path.clone())
                .await
                .map_err(|e| format!("删除目录失败：{e}"))?;
        } else {
            afc.remove(path.clone())
                .await
                .map_err(|e| format!("删除文件失败：{e}"))?;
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
pub extern "C" fn ib_device_mkdir(path: *const c_char, error: *mut *mut c_char) -> i32 {
    let path = crate::req_str(path).unwrap_or("").trim().to_string();
    if path.is_empty() {
        error_out(error, "路径为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut afc = session
            .handshake
            .connect::<AfcClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 AFC 失败：{e}"))?;
        afc.mk_dir(path)
            .await
            .map_err(|e| format!("创建目录失败：{e}"))?;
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
pub extern "C" fn ib_device_rename(
    source: *const c_char,
    target: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let source = crate::req_str(source).unwrap_or("").trim().to_string();
    let target = crate::req_str(target).unwrap_or("").trim().to_string();
    if source.is_empty() || target.is_empty() {
        error_out(error, "源路径或目标路径为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut afc = session
            .handshake
            .connect::<AfcClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 AFC 失败：{e}"))?;
        afc.rename(source, target)
            .await
            .map_err(|e| format!("重命名失败：{e}"))?;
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
pub extern "C" fn ib_device_developer_mode_status(
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut mounter = session
            .handshake
            .connect::<ImageMounter>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接镜像挂载服务失败：{e}"))?;
        let enabled = mounter
            .query_developer_mode_status()
            .await
            .map_err(|e| format!("查询开发者模式失败：{e}"))?;
        Ok((session, json!({"developer_mode": enabled})))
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
pub extern "C" fn ib_device_lookup_developer_image(
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut mounter = session
            .handshake
            .connect::<ImageMounter>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接镜像挂载服务失败：{e}"))?;
        let signature = mounter
            .lookup_image("Developer")
            .await
            .map_err(|e| format!("查询已挂载镜像失败：{e}"))?;
        Ok((session, json!({"mounted": true, "signature_bytes": signature.len()})))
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
pub extern "C" fn ib_device_mount_developer_image(
    image: *const u8,
    image_len: usize,
    signature: *const u8,
    signature_len: usize,
    error: *mut *mut c_char,
) -> i32 {
    if image.is_null() || image_len == 0 || signature.is_null() || signature_len == 0 {
        error_out(error, "开发者镜像或签名文件为空");
        return 1;
    }
    let image = unsafe { std::slice::from_raw_parts(image, image_len) }.to_vec();
    let signature = unsafe { std::slice::from_raw_parts(signature, signature_len) }.to_vec();
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut mounter = session
            .handshake
            .connect::<ImageMounter>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接镜像挂载服务失败：{e}"))?;
        mounter
            .mount_developer(&image, signature)
            .await
            .map_err(|e| format!("挂载开发者镜像失败（iOS 17+ 可能需要个性化镜像）：{e}"))?;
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
pub extern "C" fn ib_device_unmount_developer_image(error: *mut *mut c_char) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut mounter = session
            .handshake
            .connect::<ImageMounter>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接镜像挂载服务失败：{e}"))?;
        mounter
            .unmount_image("/Developer")
            .await
            .map_err(|e| format!("卸载开发者镜像失败：{e}"))?;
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

fn plist_to_json(value: &plist::Value) -> Value {
    match value {
        plist::Value::String(v) => Value::String(v.clone()),
        plist::Value::Integer(v) => v
            .as_signed()
            .map(|n| Value::from(n))
            .or_else(|| v.as_unsigned().map(Value::from))
            .unwrap_or(Value::Null),
        plist::Value::Real(v) => Value::from(*v),
        plist::Value::Boolean(v) => Value::Bool(*v),
        plist::Value::Data(v) => Value::String(
            v.iter()
                .map(|b| format!("{b:02x}"))
                .collect::<Vec<_>>()
                .join(""),
        ),
        plist::Value::Date(v) => Value::String(format!("{v:?}")),
        plist::Value::Array(items) => Value::Array(items.iter().map(plist_to_json).collect()),
        plist::Value::Dictionary(dict) => {
            let mut map = serde_json::Map::new();
            for (key, item) in dict {
                map.insert(key.clone(), plist_to_json(item));
            }
            Value::Object(map)
        }
        _ => Value::String(format!("{value:?}")),
    }
}

#[no_mangle]
pub extern "C" fn ib_device_diagnostics(
    kind: *const c_char,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let kind = crate::req_str(kind).unwrap_or("battery").trim().to_lowercase();
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut relay = session
            .handshake
            .connect::<DiagnosticsRelayClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 diagnostics_relay 失败：{e}"))?;
        let dict = match kind.as_str() {
            "battery" => relay
                .gasguage()
                .await
                .map_err(|e| format!("读取电池信息失败：{e}"))?,
            "wifi" => relay
                .wifi()
                .await
                .map_err(|e| format!("读取 Wi-Fi 信息失败：{e}"))?,
            "nand" => relay
                .nand()
                .await
                .map_err(|e| format!("读取存储信息失败：{e}"))?,
            "all" => relay
                .all()
                .await
                .map_err(|e| format!("读取诊断信息失败：{e}"))?,
            other => return Err(format!("未知诊断类型：{other}")),
        };
        let value = dict
            .map(|d| plist_to_json(&plist::Value::Dictionary(d)))
            .unwrap_or(Value::Null);
        Ok((session, value))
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
pub extern "C" fn ib_device_app_icon(
    bundle_id: *const c_char,
    out_data: *mut *mut u8,
    out_len: *mut usize,
    error: *mut *mut c_char,
) -> i32 {
    let bundle = crate::req_str(bundle_id).unwrap_or("").trim().to_string();
    if bundle.is_empty() {
        error_out(error, "应用 Bundle ID 为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut service = session
            .handshake
            .connect::<SpringBoardServicesClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 SpringBoard 服务失败：{e}"))?;
        let data = service
            .get_icon_pngdata(bundle)
            .await
            .map_err(|e| format!("获取应用图标失败：{e}"))?;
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
pub extern "C" fn ib_device_debug_connect(error: *mut *mut c_char) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let client = session
            .handshake
            .connect::<DebugProxyClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接调试服务失败：{e}"))?;
        if let Ok(mut slot) = DEBUG_SESSION.lock() {
            *slot = Some(client);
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
pub extern "C" fn ib_device_debug_send(
    command: *const c_char,
    out_response: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let command = crate::req_str(command).unwrap_or("").trim().to_string();
    if command.is_empty() {
        error_out(error, "调试命令为空");
        return 1;
    }
    let client = DEBUG_SESSION.lock().ok().and_then(|mut slot| slot.take());
    let Some(mut client) = client else {
        error_out(error, "尚未连接调试器");
        return 1;
    };
    let result = runtime().block_on(async {
        client
            .send_command(DebugserverCommand::new(command, Vec::new()))
            .await
            .map_err(|e| format!("调试命令失败：{e}"))
    });
    if let Ok(mut slot) = DEBUG_SESSION.lock() {
        *slot = Some(client);
    }
    match result {
        Ok(response) => {
            string_out(out_response, response.unwrap_or_default());
            0
        }
        Err(message) => {
            error_out(error, message);
            1
        }
    }
}

#[no_mangle]
pub extern "C" fn ib_device_debug_disconnect() {
    if let Ok(mut slot) = DEBUG_SESSION.lock() {
        *slot = None;
    }
}

#[no_mangle]
pub extern "C" fn ib_device_jit_attach(
    pid: i32,
    out_response: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    if pid <= 0 {
        error_out(error, "无效的 PID");
        return 1;
    }
    let command = format!("vAttach;{pid:x}");
    let connect = ib_device_debug_connect(error);
    if connect != 0 {
        return connect;
    }
    let c_command = match std::ffi::CString::new(command) {
        Ok(value) => value,
        Err(_) => {
            error_out(error, "调试命令编码失败");
            return 1;
        }
    };
    let status = ib_device_debug_send(c_command.as_ptr(), out_response, error);
    if status == 0 {
        // Give the debugger a moment to attach, then detach so the app keeps running.
        let detach = std::ffi::CString::new("D").unwrap_or_default();
        let mut ignored: *mut c_char = ptr::null_mut();
        let _ = ib_device_debug_send(detach.as_ptr(), &mut ignored, ptr::null_mut());
        if !ignored.is_null() {
            unsafe { drop(std::ffi::CString::from_raw(ignored)) };
        }
        ib_device_debug_disconnect();
    }
    status
}

#[no_mangle]
pub extern "C" fn ib_device_jit_launch(
    bundle_id: *const c_char,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let bundle = crate::req_str(bundle_id).unwrap_or("").trim().to_string();
    if bundle.is_empty() {
        error_out(error, "应用 Bundle ID 为空");
        return 1;
    }
    let launch = runtime().block_on(with_session(|mut session| async move {
        let mut remote = session
            .handshake
            .connect::<RemoteServerClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 DVT 服务失败：{e}"))?;
        let mut control = ProcessControlClient::new(&mut remote)
            .await
            .map_err(|e| format!("打开进程控制通道失败：{e}"))?;
        let pid = control
            .launch_app(bundle, None, None, true, true)
            .await
            .map_err(|e| format!("挂起启动应用失败：{e}"))?;
        let memory_limit_disabled = control.disable_memory_limit(pid).await.is_ok();
        Ok((session, (pid, memory_limit_disabled)))
    }));
    let (pid, memory_limit_disabled) = match launch {
        Ok(value) => value,
        Err(message) => {
            error_out(error, message);
            return 1;
        }
    };
    let connect = ib_device_debug_connect(error);
    if connect != 0 {
        return connect;
    }
    let command = format!("vAttach;{pid:x}");
    let c_command = match std::ffi::CString::new(command) {
        Ok(value) => value,
        Err(_) => {
            error_out(error, "调试命令编码失败");
            return 1;
        }
    };
    let mut attach_response: *mut c_char = ptr::null_mut();
    let status = ib_device_debug_send(c_command.as_ptr(), &mut attach_response, error);
    if !attach_response.is_null() {
        unsafe { drop(std::ffi::CString::from_raw(attach_response)) };
    }
    if status != 0 {
        ib_device_debug_disconnect();
        return status;
    }
    let detach = std::ffi::CString::new("D").unwrap_or_default();
    let mut ignored: *mut c_char = ptr::null_mut();
    let _ = ib_device_debug_send(detach.as_ptr(), &mut ignored, ptr::null_mut());
    if !ignored.is_null() {
        unsafe { drop(std::ffi::CString::from_raw(ignored)) };
    }
    ib_device_debug_disconnect();
    string_out(
        out_json,
        json!({
            "pid": pid,
            "memory_limit_disabled": memory_limit_disabled,
        })
        .to_string(),
    );
    0
}

#[no_mangle]
pub extern "C" fn ib_device_crash_list(
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<CrashReportCopyMobileClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接崩溃日志服务失败：{e}"))?;
        let mut names = client
            .ls(None)
            .await
            .map_err(|e| format!("读取崩溃日志列表失败：{e}"))?;
        names.sort();
        names.reverse();
        let mut entries = Vec::new();
        for name in names {
            let full = format!("/{name}");
            let (size, kind) = match client.afc_client.get_file_info_raw(full).await {
                Ok(info) => (
                    info.get("st_size").cloned().unwrap_or_default(),
                    info.get("st_ifmt").cloned().unwrap_or_default(),
                ),
                Err(_) => (String::new(), String::new()),
            };
            entries.push(json!({"name": name, "size": size, "type": kind}));
        }
        Ok((session, Value::Array(entries)))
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
pub extern "C" fn ib_device_crash_read(
    name: *const c_char,
    out_data: *mut *mut u8,
    out_len: *mut usize,
    error: *mut *mut c_char,
) -> i32 {
    let name = crate::req_str(name)
        .unwrap_or("")
        .trim()
        .trim_start_matches('/')
        .to_string();
    if name.is_empty() {
        error_out(error, "崩溃日志文件名为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<CrashReportCopyMobileClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接崩溃日志服务失败：{e}"))?;
        let data = client
            .pull(name)
            .await
            .map_err(|e| format!("读取崩溃日志失败：{e}"))?;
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
pub extern "C" fn ib_device_crash_delete(
    name: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let name = crate::req_str(name)
        .unwrap_or("")
        .trim()
        .trim_start_matches('/')
        .to_string();
    if name.is_empty() {
        error_out(error, "崩溃日志文件名为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<CrashReportCopyMobileClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接崩溃日志服务失败：{e}"))?;
        client
            .remove(name)
            .await
            .map_err(|e| format!("删除崩溃日志失败：{e}"))?;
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

fn profile_field(data: &[u8], key: &str) -> Option<String> {
    let text = String::from_utf8_lossy(data);
    let marker = format!("<key>{key}</key>");
    let idx = text.find(&marker)?;
    let rest = &text[idx + marker.len()..];
    let start = rest.find("<string>")? + "<string>".len();
    let rest = &rest[start..];
    let end = rest.find("</string>")?;
    Some(rest[..end].trim().to_string())
}

#[no_mangle]
pub extern "C" fn ib_device_profiles_list(
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<MisagentClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 misagent 失败：{e}"))?;
        let profiles = client
            .copy_all()
            .await
            .map_err(|e| format!("读取描述文件失败：{e}"))?;
        let mut entries = Vec::new();
        for (index, data) in profiles.iter().enumerate() {
            let uuid = profile_field(data, "UUID").unwrap_or_default();
            let name = profile_field(data, "Name").unwrap_or_default();
            let team = profile_field(data, "TeamIdentifier").unwrap_or_default();
            entries.push(json!({
                "index": index,
                "size": data.len(),
                "uuid": uuid,
                "name": name,
                "team": team,
            }));
        }
        Ok((session, Value::Array(entries)))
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
pub extern "C" fn ib_device_profile_install(
    data: *const u8,
    data_len: usize,
    error: *mut *mut c_char,
) -> i32 {
    if data.is_null() || data_len == 0 {
        error_out(error, "描述文件数据为空");
        return 1;
    }
    let bytes = unsafe { std::slice::from_raw_parts(data, data_len) }.to_vec();
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<MisagentClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 misagent 失败：{e}"))?;
        client
            .install(bytes)
            .await
            .map_err(|e| format!("安装描述文件失败：{e}"))?;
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
pub extern "C" fn ib_device_profile_remove(
    uuid: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let uuid = crate::req_str(uuid).unwrap_or("").trim().to_string();
    if uuid.is_empty() {
        error_out(error, "描述文件 UUID 为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<MisagentClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 misagent 失败：{e}"))?;
        client
            .remove(&uuid)
            .await
            .map_err(|e| format!("移除描述文件失败：{e}"))?;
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

fn normalize_container_path(path: &str) -> String {
    let trimmed = path.trim();
    if trimmed.is_empty() || trimmed == "/" {
        return "/".to_string();
    }
    if trimmed.starts_with('/') {
        trimmed.to_string()
    } else {
        format!("/{trimmed}")
    }
}

#[no_mangle]
pub extern "C" fn ib_device_container_list(
    bundle_id: *const c_char,
    path: *const c_char,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let bundle = crate::req_str(bundle_id).unwrap_or("").trim().to_string();
    if bundle.is_empty() {
        error_out(error, "应用 Bundle ID 为空");
        return 1;
    }
    let path = normalize_container_path(crate::req_str(path).unwrap_or("/"));
    let result = runtime().block_on(with_session(|mut session| async move {
        let client = session
            .handshake
            .connect::<HouseArrestClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 house_arrest 失败：{e}"))?;
        let mut afc = client
            .vend_container(bundle)
            .await
            .map_err(|e| format!("打开应用容器失败（应用不存在或无权限）：{e}"))?;
        let names = afc
            .list_dir(path.clone())
            .await
            .map_err(|e| format!("读取容器目录失败：{e}"))?;
        let mut entries = Vec::new();
        for name in names {
            if name == "." || name == ".." {
                continue;
            }
            let full = if path == "/" {
                format!("/{name}")
            } else {
                format!("{}/{}", path.trim_end_matches('/'), name)
            };
            let (size, kind) = match afc.get_file_info_raw(full).await {
                Ok(info) => (
                    info.get("st_size").cloned().unwrap_or_default(),
                    info.get("st_ifmt").cloned().unwrap_or_default(),
                ),
                Err(_) => (String::new(), String::new()),
            };
            entries.push(json!({"name": name, "size": size, "type": kind}));
        }
        Ok((session, Value::Array(entries)))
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
pub extern "C" fn ib_device_container_read(
    bundle_id: *const c_char,
    path: *const c_char,
    out_data: *mut *mut u8,
    out_len: *mut usize,
    error: *mut *mut c_char,
) -> i32 {
    let bundle = crate::req_str(bundle_id).unwrap_or("").trim().to_string();
    if bundle.is_empty() {
        error_out(error, "应用 Bundle ID 为空");
        return 1;
    }
    let path = normalize_container_path(crate::req_str(path).unwrap_or(""));
    if path == "/" {
        error_out(error, "容器文件路径为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let client = session
            .handshake
            .connect::<HouseArrestClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 house_arrest 失败：{e}"))?;
        let mut afc = client
            .vend_container(bundle)
            .await
            .map_err(|e| format!("打开应用容器失败（应用不存在或无权限）：{e}"))?;
        let mut file = afc
            .open(path, AfcFopenMode::RdOnly)
            .await
            .map_err(|e| format!("打开容器文件失败：{e}"))?;
        let data = file
            .read_entire()
            .await
            .map_err(|e| format!("读取容器文件失败：{e}"))?;
        let _ = file.close().await;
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
pub extern "C" fn ib_device_container_write(
    bundle_id: *const c_char,
    path: *const c_char,
    data: *const u8,
    data_len: usize,
    error: *mut *mut c_char,
) -> i32 {
    let bundle = crate::req_str(bundle_id).unwrap_or("").trim().to_string();
    if bundle.is_empty() || data.is_null() {
        error_out(error, "应用 Bundle ID 或数据为空");
        return 1;
    }
    let path = normalize_container_path(crate::req_str(path).unwrap_or(""));
    if path == "/" {
        error_out(error, "容器文件路径为空");
        return 1;
    }
    let bytes = unsafe { std::slice::from_raw_parts(data, data_len) }.to_vec();
    let result = runtime().block_on(with_session(|mut session| async move {
        let client = session
            .handshake
            .connect::<HouseArrestClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 house_arrest 失败：{e}"))?;
        let mut afc = client
            .vend_container(bundle)
            .await
            .map_err(|e| format!("打开应用容器失败（应用不存在或无权限）：{e}"))?;
        let mut file = afc
            .open(path, AfcFopenMode::WrOnly)
            .await
            .map_err(|e| format!("打开容器文件写入失败：{e}"))?;
        file.write_entire(&bytes)
            .await
            .map_err(|e| format!("写入容器文件失败：{e}"))?;
        let _ = file.close().await;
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
pub extern "C" fn ib_device_container_delete(
    bundle_id: *const c_char,
    path: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let bundle = crate::req_str(bundle_id).unwrap_or("").trim().to_string();
    if bundle.is_empty() {
        error_out(error, "应用 Bundle ID 为空");
        return 1;
    }
    let path = normalize_container_path(crate::req_str(path).unwrap_or(""));
    if path == "/" {
        error_out(error, "容器路径为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let client = session
            .handshake
            .connect::<HouseArrestClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 house_arrest 失败：{e}"))?;
        let mut afc = client
            .vend_container(bundle)
            .await
            .map_err(|e| format!("打开应用容器失败（应用不存在或无权限）：{e}"))?;
        afc.remove(path)
            .await
            .map_err(|e| format!("删除容器文件失败：{e}"))?;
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

fn write_pcap_global_header(out: &mut Vec<u8>) {
    out.extend_from_slice(&[
        0xa1, 0xb2, 0xc3, 0xd4, // magic number (big-endian)
        0x00, 0x02, // version_major
        0x00, 0x04, // version_minor
        0x00, 0x00, 0x00, 0x00, // thiszone
        0x00, 0x00, 0x00, 0x00, // sigfigs
        0x00, 0x04, 0x00, 0x00, // snaplen
        0x00, 0x00, 0x00, 0x01, // LINKTYPE_ETHERNET
    ]);
}

fn write_pcap_record(out: &mut Vec<u8>, seconds: u32, microseconds: u32, data: &[u8]) {
    out.extend_from_slice(&seconds.to_be_bytes());
    out.extend_from_slice(&microseconds.to_be_bytes());
    let len = data.len() as u32;
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(data);
}

#[no_mangle]
pub extern "C" fn ib_device_pcap_capture(
    duration_ms: i32,
    max_packets: i32,
    out_data: *mut *mut u8,
    out_len: *mut usize,
    error: *mut *mut c_char,
) -> i32 {
    let duration = Duration::from_millis(duration_ms.clamp(500, 60000) as u64);
    let max_packets = max_packets.clamp(1, 5000) as usize;
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<PcapdClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 pcapd 失败（设备可能不支持抓包）：{e}"))?;
        let deadline = Instant::now() + duration;
        let mut buffer = Vec::new();
        write_pcap_global_header(&mut buffer);
        let mut count = 0usize;
        while count < max_packets {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            match tokio::time::timeout(left.min(Duration::from_millis(800)), client.next_packet())
                .await
            {
                Ok(Ok(packet)) => {
                    write_pcap_record(
                        &mut buffer,
                        packet.seconds,
                        packet.microseconds,
                        &packet.data,
                    );
                    count += 1;
                }
                _ => break,
            }
        }
        if count == 0 {
            return Err("未捕获到任何数据包".to_string());
        }
        Ok((session, buffer))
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
pub extern "C" fn ib_device_enter_recovery(error: *mut *mut c_char) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut lockdown = session
            .handshake
            .connect::<LockdownClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 lockdown 失败：{e}"))?;
        lockdown
            .enter_recovery()
            .await
            .map_err(|e| format!("进入恢复模式失败：{e}"))?;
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

fn network_event_json(event: NetworkEvent) -> Value {
    match event {
        NetworkEvent::InterfaceDetection(e) => json!({
            "kind": "interface",
            "index": e.interface_index,
            "name": e.name,
        }),
        NetworkEvent::ConnectionDetection(e) => json!({
            "kind": "connection",
            "pid": e.pid,
            "serial": e.serial_number,
            "local": e.local_address.map(|a| format!("{}:{}", a.addr, a.port)),
            "remote": e.remote_address.map(|a| format!("{}:{}", a.addr, a.port)),
            "recv_buffer_size": e.recv_buffer_size,
            "recv_buffer_used": e.recv_buffer_used,
        }),
        NetworkEvent::ConnectionUpdate(e) => json!({
            "kind": "update",
            "connection": e.connection_serial,
            "rx_packets": e.rx_packets,
            "rx_bytes": e.rx_bytes,
            "tx_packets": e.tx_packets,
            "tx_bytes": e.tx_bytes,
        }),
        NetworkEvent::Unknown(kind) => json!({"kind": "unknown", "type": kind}),
    }
}

#[no_mangle]
pub extern "C" fn ib_device_network_monitor(
    duration_ms: i32,
    max_events: i32,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let duration = Duration::from_millis(duration_ms.clamp(500, 60000) as u64);
    let max_events = max_events.clamp(1, 2000) as usize;
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut remote = session
            .handshake
            .connect::<RemoteServerClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 DVT 服务失败：{e}"))?;
        let mut monitor = NetworkMonitorClient::new(&mut remote)
            .await
            .map_err(|e| format!("打开网络监控通道失败：{e}"))?;
        monitor
            .start_monitoring()
            .await
            .map_err(|e| format!("启动网络监控失败：{e}"))?;
        let deadline = Instant::now() + duration;
        let mut events = Vec::new();
        while events.len() < max_events {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            match tokio::time::timeout(left.min(Duration::from_millis(800)), monitor.next_event())
                .await
            {
                Ok(Ok(event)) => events.push(network_event_json(event)),
                _ => break,
            }
        }
        let _ = monitor.stop_monitoring().await;
        Ok((session, Value::Array(events)))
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

async fn display_stream_session(
    mut session: DeviceSession,
    callback: IbFrameCallback,
    context: *mut std::ffi::c_void,
    display_id: i64,
) -> (DeviceSession, Result<Value, String>) {
    let outcome = async {
        let mut display = session
            .handshake
            .connect::<DisplayServiceClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接显示服务失败：{e}"))?;
        let udp = session
            .adapter
            .bind_udp(0)
            .await
            .map_err(|e| format!("绑定回环 UDP 端口失败：{e}"))?;
        let receiver_ip = session.adapter.host_ip().to_string();
        let sender_ip = session.adapter.peer_ip().to_string();
        let receiver_port = udp.local_port();
        let sender_port = 0u16;
        let call_id = uuid::Uuid::new_v4().to_string();
        let mut call_bytes = [0u8; 4];
        let _ = getrandom::getrandom(&mut call_bytes);
        let call_info = CallInfoBlob {
            call_id: u32::from_le_bytes(call_bytes),
            client_version: 1,
            device_type: "Mac".to_string(),
            framework_version: "AVConference-2110.53".to_string(),
            os_version: "macOS 15.0".to_string(),
            device_name: Some("iBridge".to_string()),
            audio_device_uid: None,
        };
        let client_session_id = uuid::Uuid::new_v4();

        // Device Hub starts an audio stream first to establish the screen-sharing session.
        if let Ok(audio_offer) = build_screen_audio_offer(&call_id, &call_info) {
            let audio_params = build_start_audio_parameters(
                &receiver_ip,
                receiver_port,
                &sender_ip,
                sender_port,
                audio_offer,
                0,
                client_session_id,
            );
            let _ = display.start_media_stream(audio_params).await;
        }

        let mut ssrc_bytes = [0u8; 4];
        let _ = getrandom::getrandom(&mut ssrc_bytes);
        let ssrc = u32::from_le_bytes(ssrc_bytes);
        let video_offer = build_screen_video_offer(&call_id, &call_info, ssrc)
            .map_err(|e| format!("构建视频协商失败：{e}"))?;
        let video_params = build_start_video_parameters(
            &receiver_ip,
            receiver_port,
            &sender_ip,
            sender_port,
            video_offer,
            0,
            display_id,
            client_session_id,
        );
        display
            .start_media_stream(video_params)
            .await
            .map_err(|e| format!("启动屏幕流失败：{e}"))?;

        let mut depacketizer = HevcDepacketizer::new();
        let mut frames = 0u64;
        let mut bytes_total = 0u64;
        let deadline = Instant::now() + Duration::from_secs(3600);
        loop {
            if DISPLAY_STOP.load(Ordering::Relaxed) || Instant::now() >= deadline {
                break;
            }
            match tokio::time::timeout(Duration::from_millis(200), udp.recv()).await {
                Ok(Ok(datagram)) => {
                    if let Some(packet) = RtpPacket::parse(&datagram.data) {
                        if packet.payload_type == 100 {
                            depacketizer.push(
                                packet.sequence_number,
                                packet.timestamp,
                                packet.payload,
                            );
                            let out = depacketizer.take_output();
                            if !out.is_empty() {
                                frames += 1;
                                bytes_total += out.len() as u64;
                                if let Some(callback) = callback {
                                    unsafe { callback(context, out.as_ptr(), out.len()) };
                                }
                            }
                        }
                    }
                }
                Ok(Err(_)) => break,
                Err(_) => continue,
            }
        }
        let _ = display.stop_media_stream().await;
        Ok(json!({"frames": frames, "bytes": bytes_total}))
    }
    .await;
    (session, outcome)
}

#[no_mangle]
pub extern "C" fn ib_device_display_start(
    callback: IbFrameCallback,
    context: *mut std::ffi::c_void,
    display_id: i32,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    if DISPLAY_ACTIVE.swap(true, Ordering::SeqCst) {
        error_out(error, "屏幕镜像已在运行");
        return 1;
    }
    DISPLAY_STOP.store(false, Ordering::Relaxed);
    DISPLAY_DISCARD.store(false, Ordering::Relaxed);
    let session = SESSION.lock().ok().and_then(|mut slot| slot.take());
    let Some(session) = session else {
        DISPLAY_ACTIVE.store(false, Ordering::SeqCst);
        error_out(error, "尚未连接设备");
        return 1;
    };
    let (session, outcome) =
        runtime().block_on(display_stream_session(session, callback, context, display_id as i64));
    DISPLAY_ACTIVE.store(false, Ordering::SeqCst);
    if !DISPLAY_DISCARD.swap(false, Ordering::SeqCst) {
        if let Ok(mut slot) = SESSION.lock() {
            *slot = Some(session);
        }
    }
    match outcome {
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
pub extern "C" fn ib_device_display_stop() {
    DISPLAY_STOP.store(true, Ordering::Relaxed);
}

#[no_mangle]
pub extern "C" fn ib_device_display_active() -> i32 {
    if DISPLAY_ACTIVE.load(Ordering::Relaxed) {
        1
    } else {
        0
    }
}

fn plist_number(value: Option<&plist::Value>) -> f64 {
    match value {
        Some(plist::Value::Real(f)) => *f,
        Some(plist::Value::Integer(i)) => i.as_signed().map(|v| v as f64).unwrap_or(0.0),
        _ => 0.0,
    }
}

fn sysmontap_sample_json(sample: SysmontapSample) -> Value {
    let mut processes: Vec<Value> = Vec::new();
    if let Some(processes_dict) = sample.processes {
        for (pid_key, value) in processes_dict {
            let Some(dict) = value.as_dictionary() else {
                continue;
            };
            let pid = dict
                .get("pid")
                .and_then(|v| match v {
                    plist::Value::Integer(i) => i.as_unsigned(),
                    _ => None,
                })
                .unwrap_or_else(|| pid_key.parse::<u64>().unwrap_or(0));
            let name = dict.get("name").map(plist_string).unwrap_or_default();
            let cpu = plist_number(dict.get("cpuUsage"));
            let mem = plist_number(dict.get("physFootprint"));
            processes.push(json!({
                "pid": pid,
                "name": name,
                "cpu": cpu,
                "mem": mem,
            }));
        }
    }
    processes.sort_by(|a, b| {
        let ac = a["cpu"].as_f64().unwrap_or(0.0);
        let bc = b["cpu"].as_f64().unwrap_or(0.0);
        bc.partial_cmp(&ac).unwrap_or(std::cmp::Ordering::Equal)
    });
    processes.truncate(25);
    let system_cpu = sample
        .system_cpu_usage
        .map(|d| plist_to_json(&plist::Value::Dictionary(d)))
        .unwrap_or(Value::Null);
    let system = sample
        .system
        .map(|items| Value::Array(items.iter().map(plist_to_json).collect()))
        .unwrap_or(Value::Null);
    json!({
        "processes": processes,
        "system_cpu": system_cpu,
        "system": system,
    })
}

#[no_mangle]
pub extern "C" fn ib_device_system_monitor(
    duration_ms: i32,
    max_samples: i32,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let duration = Duration::from_millis(duration_ms.clamp(1000, 30000) as u64);
    let max_samples = max_samples.clamp(1, 60) as usize;
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut remote = session
            .handshake
            .connect::<RemoteServerClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 DVT 服务失败：{e}"))?;
        let wanted = [
            "pid",
            "name",
            "cpuUsage",
            "physFootprint",
            "memResidentSize",
            "memVirtualSize",
            "threadCount",
            "isApp",
            "startAbsTime",
        ];
        let attributes: Vec<String> = {
            let mut info = DeviceInfoClient::new(&mut remote)
                .await
                .map_err(|e| format!("打开设备信息通道失败：{e}"))?;
            let available = info.sysmon_process_attributes().await.unwrap_or_default();
            let filtered: Vec<String> = wanted
                .iter()
                .filter(|name| available.iter().any(|item| item == *name))
                .map(|name| name.to_string())
                .collect();
            if filtered.is_empty() {
                available.into_iter().take(8).collect()
            } else {
                filtered
            }
        };
        let mut tap = SysmontapClient::new(&mut remote)
            .await
            .map_err(|e| format!("打开系统监控通道失败：{e}"))?;
        let config = SysmontapConfig {
            interval_ms: 500,
            process_attributes: attributes,
            system_attributes: Vec::new(),
        };
        tap.set_config(&config)
            .await
            .map_err(|e| format!("配置系统监控失败：{e}"))?;
        tap.start()
            .await
            .map_err(|e| format!("启动系统监控失败：{e}"))?;
        let deadline = Instant::now() + duration;
        let mut samples = Vec::new();
        while samples.len() < max_samples {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            match tokio::time::timeout(
                left.min(Duration::from_millis(1200)),
                tap.next_sample(),
            )
            .await
            {
                Ok(Ok(sample)) => samples.push(sysmontap_sample_json(sample)),
                _ => break,
            }
        }
        let _ = tap.stop().await;
        Ok((session, Value::Array(samples)))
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
pub extern "C" fn ib_device_gpu_monitor(
    duration_ms: i32,
    max_samples: i32,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let duration = Duration::from_millis(duration_ms.clamp(1000, 30000) as u64);
    let max_samples = max_samples.clamp(1, 60) as usize;
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut remote = session
            .handshake
            .connect::<RemoteServerClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 DVT 服务失败：{e}"))?;
        let mut graphics = GraphicsClient::new(&mut remote)
            .await
            .map_err(|e| format!("打开图形监控通道失败：{e}"))?;
        graphics
            .start_sampling(1.0)
            .await
            .map_err(|e| format!("启动图形监控失败：{e}"))?;
        let deadline = Instant::now() + duration;
        let mut samples = Vec::new();
        while samples.len() < max_samples {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            match tokio::time::timeout(left.min(Duration::from_millis(1200)), graphics.sample())
                .await
            {
                Ok(Ok(sample)) => samples.push(json!({
                    "timestamp": sample.timestamp,
                    "fps": sample.fps,
                    "alloc_memory": sample.alloc_system_memory,
                    "in_use_memory": sample.in_use_system_memory,
                    "in_use_driver_memory": sample.in_use_system_memory_driver,
                    "gpu": sample.gpu_bundle_name,
                    "recovery_count": sample.recovery_count,
                })),
                _ => break,
            }
        }
        let _ = graphics.stop_sampling().await;
        Ok((session, Value::Array(samples)))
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

const NOTIFICATION_NAMES: [&str; 10] = [
    "com.apple.mobile.lockdown.device_name_changed",
    "com.apple.mobile.lockdown.timezone_changed",
    "com.apple.mobile.lockdown.disk_usage_changed",
    "com.apple.mobile.application_installed",
    "com.apple.mobile.application_uninstalled",
    "com.apple.mobile.lockdown.trusted_host_attached",
    "com.apple.mobile.lockdown.host_attached",
    "com.apple.mobile.lockdown.host_detached",
    "com.apple.mobile.lockdown.phone_number_changed",
    "com.apple.mobile.lockdown.activation_state",
];

#[no_mangle]
pub extern "C" fn ib_device_notifications(
    duration_ms: i32,
    max_events: i32,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let duration = Duration::from_millis(duration_ms.clamp(500, 60000) as u64);
    let max_events = max_events.clamp(1, 500) as usize;
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<NotificationProxyClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接通知服务失败：{e}"))?;
        client
            .observe_notifications(&NOTIFICATION_NAMES)
            .await
            .map_err(|e| format!("订阅设备通知失败：{e}"))?;
        let deadline = Instant::now() + duration;
        let mut events: Vec<String> = Vec::new();
        let mut consecutive_errors = 0;
        while events.len() < max_events {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            let wait_secs = left.as_secs().clamp(1, 5);
            match client.receive_notification_with_timeout(wait_secs).await {
                Ok(name) => {
                    consecutive_errors = 0;
                    events.push(name);
                }
                Err(_) => {
                    consecutive_errors += 1;
                    if consecutive_errors >= 3 || Instant::now() >= deadline {
                        break;
                    }
                }
            }
        }
        let _ = client.shutdown().await;
        Ok((session, json!(events)))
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
pub extern "C" fn ib_device_post_notification(
    name: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let name = crate::req_str(name).unwrap_or("").trim().to_string();
    if name.is_empty() {
        error_out(error, "通知名称为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut client = session
            .handshake
            .connect::<NotificationProxyClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接通知服务失败：{e}"))?;
        client
            .post_notification(name)
            .await
            .map_err(|e| format!("发送通知失败：{e}"))?;
        let _ = client.shutdown().await;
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
pub extern "C" fn ib_device_oslog(
    pid: i32,
    duration_ms: i32,
    max_lines: i32,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let duration = Duration::from_millis(duration_ms.clamp(500, 30000) as u64);
    let max_lines = max_lines.clamp(1, 2000) as usize;
    let pid = if pid > 0 { Some(pid as u32) } else { None };
    let result = runtime().block_on(with_session(|mut session| async move {
        let client = session
            .handshake
            .connect::<OsTraceRelayClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 os_log 服务失败：{e}"))?;
        let mut receiver = client
            .start_trace(pid)
            .await
            .map_err(|e| format!("启动 os_log 流失败：{e}"))?;
        let deadline = Instant::now() + duration;
        let mut lines: Vec<String> = Vec::new();
        while lines.len() < max_lines {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            match tokio::time::timeout(
                left.min(Duration::from_millis(800)),
                receiver.next(),
            )
            .await
            {
                Ok(Ok(log)) => {
                    let level = match log.level {
                        LogLevel::Notice => "NOTICE",
                        LogLevel::Info => "INFO",
                        LogLevel::Debug => "DEBUG",
                        LogLevel::Error => "ERROR",
                        LogLevel::Fault => "FAULT",
                    };
                    let label = log
                        .label
                        .map(|l| format!(" [{}:{}]", l.subsystem, l.category))
                        .unwrap_or_default();
                    let filename = if log.filename.is_empty() {
                        String::new()
                    } else {
                        format!(" {}", log.filename)
                    };
                    lines.push(format!(
                        "{} {} {}({}){}{}: {}",
                        log.timestamp, level, log.image_name, log.pid, label, filename, log.message
                    ));
                }
                _ => break,
            }
        }
        Ok((session, json!(lines)))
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
pub extern "C" fn ib_device_energy_monitor(
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut remote = session
            .handshake
            .connect::<RemoteServerClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 DVT 服务失败：{e}"))?;
        let mut energy = EnergyMonitorClient::new(&mut remote)
            .await
            .map_err(|e| format!("打开能耗监控通道失败：{e}"))?;
        energy
            .start_sampling(&[])
            .await
            .map_err(|e| format!("启动能耗采样失败：{e}"))?;
        tokio::time::sleep(Duration::from_millis(1200)).await;
        let raw = energy
            .sample_attributes(&[])
            .await
            .map_err(|e| format!("读取能耗采样失败：{e}"))?;
        let _ = energy.stop_sampling(&[]).await;
        let samples = EnergySample::from_bytes(&raw)
            .map_err(|e| format!("解析能耗数据失败：{e}"))?;
        let mut list: Vec<Value> = samples
            .iter()
            .map(|s| {
                json!({
                    "pid": s.pid,
                    "timestamp": s.timestamp,
                    "total": s.total_energy,
                    "cpu": s.cpu_energy,
                    "gpu": s.gpu_energy,
                    "networking": s.networking_energy,
                    "display": s.display_energy,
                    "location": s.location_energy,
                    "appstate": s.appstate_energy,
                })
            })
            .collect();
        list.sort_by(|a, b| {
            let av = a["total"].as_f64().unwrap_or(0.0);
            let bv = b["total"].as_f64().unwrap_or(0.0);
            bv.partial_cmp(&av).unwrap_or(std::cmp::Ordering::Equal)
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
pub extern "C" fn ib_device_dvt_info(
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut remote = session
            .handshake
            .connect::<RemoteServerClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 DVT 服务失败：{e}"))?;
        let mut info = DeviceInfoClient::new(&mut remote)
            .await
            .map_err(|e| format!("打开设备信息通道失败：{e}"))?;
        let hardware = info
            .hardware_information()
            .await
            .map_err(|e| format!("读取硬件信息失败：{e}"))?;
        let network = info
            .network_information()
            .await
            .map_err(|e| format!("读取网络信息失败：{e}"))?;
        Ok((
            session,
            json!({
                "hardware": plist_to_json(&plist::Value::Dictionary(hardware)),
                "network": plist_to_json(&plist::Value::Dictionary(network)),
            }),
        ))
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
pub extern "C" fn ib_device_config_get(
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut config = session
            .handshake
            .connect::<ConfigurationServiceClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接设备配置服务失败：{e}"))?;
        let style = config
            .get_user_interface_style()
            .await
            .map(|s| s.as_str().to_string())
            .unwrap_or_default();
        let text_size = config.get_device_text_size().await.unwrap_or_default();
        let reduce_motion = config.get_reduce_motion().await.unwrap_or(false);
        let show_borders = config.get_show_borders().await.unwrap_or(false);
        let reduce_transparency = config.get_reduce_transparency().await.unwrap_or(false);
        let color_filter = config
            .get_color_filter()
            .await
            .ok()
            .map(|f| {
                json!({
                    "enabled": f.enabled,
                    "type": f.filter_type,
                    "intensity": f.intensity,
                })
            })
            .unwrap_or(Value::Null);
        Ok((
            session,
            json!({
                "ui_style": style,
                "text_size": text_size,
                "reduce_motion": reduce_motion,
                "show_borders": show_borders,
                "reduce_transparency": reduce_transparency,
                "color_filter": color_filter,
            }),
        ))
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

fn parse_switch(value: &str) -> Option<bool> {
    match value.trim().to_lowercase().as_str() {
        "1" | "true" | "on" | "yes" => Some(true),
        "0" | "false" | "off" | "no" => Some(false),
        _ => None,
    }
}

#[no_mangle]
pub extern "C" fn ib_device_config_set(
    key: *const c_char,
    value: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let key = crate::req_str(key).unwrap_or("").trim().to_lowercase();
    let value = crate::req_str(value).unwrap_or("").trim().to_string();
    if key.is_empty() {
        error_out(error, "配置项为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut config = session
            .handshake
            .connect::<ConfigurationServiceClient<Box<dyn ReadWrite>>>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接设备配置服务失败：{e}"))?;
        match key.as_str() {
            "appearance" => {
                let style = match value.to_lowercase().as_str() {
                    "light" => UserInterfaceStyle::Light,
                    "dark" => UserInterfaceStyle::Dark,
                    other => return Err(format!("未知外观：{other}（应为 light 或 dark）")),
                };
                config
                    .set_user_interface_style(style)
                    .await
                    .map_err(|e| format!("设置外观失败：{e}"))?;
            }
            "text_size" => {
                if value.is_empty() {
                    return Err("文字大小为空".to_string());
                }
                config
                    .set_device_text_size(&value)
                    .await
                    .map_err(|e| format!("设置文字大小失败：{e}"))?;
            }
            "reduce_motion" => {
                let enabled = parse_switch(&value).ok_or_else(|| "无效开关值".to_string())?;
                config
                    .set_reduce_motion(enabled)
                    .await
                    .map_err(|e| format!("设置减少动态效果失败：{e}"))?;
            }
            "increase_contrast" => {
                let enabled = parse_switch(&value).ok_or_else(|| "无效开关值".to_string())?;
                config
                    .set_increase_contrast(enabled)
                    .await
                    .map_err(|e| format!("设置增强对比度失败：{e}"))?;
            }
            "reduce_transparency" => {
                let enabled = parse_switch(&value).ok_or_else(|| "无效开关值".to_string())?;
                config
                    .set_reduce_transparency(enabled)
                    .await
                    .map_err(|e| format!("设置降低透明度失败：{e}"))?;
            }
            "show_borders" => {
                let enabled = parse_switch(&value).ok_or_else(|| "无效开关值".to_string())?;
                config
                    .set_show_borders(enabled)
                    .await
                    .map_err(|e| format!("设置布局边框失败：{e}"))?;
            }
            "liquid_glass_opacity" => {
                let opacity: f32 = value
                    .parse()
                    .map_err(|_| "无效透明度数值（0~1）".to_string())?;
                config
                    .set_liquid_glass_opacity(opacity)
                    .await
                    .map_err(|e| format!("设置液态玻璃透明度失败：{e}"))?;
            }
            "color_filter" => {
                let lower = value.to_lowercase();
                if value.is_empty() || lower == "off" || lower == "0" || lower == "false" {
                    config
                        .set_color_filter(false, None, None)
                        .await
                        .map_err(|e| format!("关闭颜色滤镜失败：{e}"))?;
                } else {
                    let mut parts = value.splitn(2, ',');
                    let name = parts.next().unwrap_or("").trim();
                    let intensity = parts
                        .next()
                        .and_then(|v| v.trim().parse::<f32>().ok());
                    if name.is_empty() {
                        return Err("颜色滤镜名称为空".to_string());
                    }
                    config
                        .set_color_filter(true, Some(name), intensity)
                        .await
                        .map_err(|e| format!("设置颜色滤镜失败：{e}"))?;
                }
            }
            other => return Err(format!("未知配置项：{other}")),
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
pub extern "C" fn ib_device_wallpaper(
    kind: *const c_char,
    out_data: *mut *mut u8,
    out_len: *mut usize,
    error: *mut *mut c_char,
) -> i32 {
    let kind = crate::req_str(kind).unwrap_or("home").trim().to_lowercase();
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut service = session
            .handshake
            .connect::<SpringBoardServicesClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 SpringBoard 服务失败：{e}"))?;
        let data = if kind == "lock" || kind == "lockscreen" {
            service.get_lock_screen_wallpaper_preview_pngdata().await
        } else {
            service.get_home_screen_wallpaper_preview_pngdata().await
        }
        .map_err(|e| format!("获取壁纸失败：{e}"))?;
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
pub extern "C" fn ib_device_set_name(name: *const c_char, error: *mut *mut c_char) -> i32 {
    let name = crate::req_str(name).unwrap_or("").trim().to_string();
    if name.is_empty() {
        error_out(error, "设备名称为空");
        return 1;
    }
    let result = runtime().block_on(with_session(|mut session| async move {
        let mut lockdown = session
            .handshake
            .connect::<LockdownClient>(&mut session.adapter)
            .await
            .map_err(|e| format!("连接 lockdown 失败：{e}"))?;
        lockdown
            .set_value("DeviceName", plist::Value::String(name), None)
            .await
            .map_err(|e| format!("修改设备名称失败：{e}"))?;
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
