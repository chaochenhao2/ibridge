//! Apple ID login and IPA signing via isideload (MIT).
//!
//! Sign-in runs on a background thread; 2FA prompts are bridged to Swift
//! synchronously through a C callback. After signing, the resulting `.app`
//! bundle is installed over the existing RSD tunnel.

use std::ffi::{c_char, c_void, CStr, CString};
use std::future::Ready;
use std::path::PathBuf;
use std::ptr;
use std::sync::Mutex;

use isideload::auth::apple_account::{
    AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse,
};
use isideload::dev::certificates::DevelopmentCertificate;
use isideload::dev::developer_session::DeveloperSession;
use isideload::dev::teams::TeamsApi;
use isideload::sideload::builder::{
    ExtensionsBehavior, ExtensionsBehaviorSelection, MaxCertsBehavior,
};
use isideload::sideload::bundle::Bundle;
use isideload::sideload::sideloader::Sideloader;
use isideload::sideload::{SideloaderBuilder, TeamSelection};
use isideload::util::fs_storage::FsStorage;
use rootcause::Report;
use serde::{Deserialize, Serialize};

pub type IbTwoFactorCallback = Option<
    extern "C" fn(
        context: *mut c_void,
        request_json: *const c_char,
        out_buf: *mut c_char,
        out_len: usize,
    ) -> i32,
>;

type NoCerts = fn(Vec<DevelopmentCertificate>) -> Ready<Result<Option<Vec<String>>, Report>>;
type NoExtensions = fn(&[Bundle]) -> Ready<Result<ExtensionsBehavior, Report>>;

struct SignSession {
    runtime: tokio::runtime::Runtime,
    sideloader: Sideloader<NoCerts, NoExtensions>,
    storage_dir: PathBuf,
}

unsafe impl Send for SignSession {}

static SIGN_SESSION: Mutex<Option<SignSession>> = Mutex::new(None);

#[derive(Serialize)]
struct TwoFactorNumber {
    id: u32,
    number: String,
    push_mode: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct TwoFactorRequest {
    method: &'static str,
    selected_number_id: Option<u32>,
    last_error: Option<String>,
    numbers: Vec<TwoFactorNumber>,
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "lowercase")]
enum TwoFactorAnswer {
    Code { code: String },
    Sms { id: u32 },
    Devices,
    Resend,
}

#[derive(Clone, Copy)]
struct TwoFactorBridge {
    callback: IbTwoFactorCallback,
    context: *mut c_void,
}

unsafe impl Send for TwoFactorBridge {}
unsafe impl Sync for TwoFactorBridge {}

impl TwoFactorBridge {
    fn ask(&self, params: &TwoFactorCallbackParams) -> TwoFactorCallbackResponse {
        let Some(callback) = self.callback else {
            return TwoFactorCallbackResponse::Abort;
        };
        let request = TwoFactorRequest {
            method: if params.unknown {
                "choose"
            } else if params.sms {
                "sms"
            } else {
                "device"
            },
            selected_number_id: params.selected_number_id,
            last_error: params.last_error.clone(),
            numbers: params
                .numbers
                .iter()
                .map(|number| TwoFactorNumber {
                    id: number.id,
                    number: number.number_with_dial_code.clone(),
                    push_mode: number.push_mode.clone(),
                })
                .collect(),
        };
        let Ok(json) = serde_json::to_string(&request) else {
            return TwoFactorCallbackResponse::Abort;
        };
        let Ok(request_c) = CString::new(json) else {
            return TwoFactorCallbackResponse::Abort;
        };
        let mut buffer = vec![0u8; 1024];
        let rc = callback(
            self.context,
            request_c.as_ptr(),
            buffer.as_mut_ptr() as *mut c_char,
            buffer.len(),
        );
        if rc == 0 {
            return TwoFactorCallbackResponse::Abort;
        }
        let end = buffer.iter().position(|&b| b == 0).unwrap_or(buffer.len());
        match serde_json::from_slice::<TwoFactorAnswer>(&buffer[..end]) {
            Ok(TwoFactorAnswer::Code { code }) => {
                TwoFactorCallbackResponse::SubmitCode(code.trim().to_string())
            }
            Ok(TwoFactorAnswer::Sms { id }) => TwoFactorCallbackResponse::SendSms(id),
            Ok(TwoFactorAnswer::Devices) => TwoFactorCallbackResponse::SendToDevices,
            Ok(TwoFactorAnswer::Resend) => TwoFactorCallbackResponse::ResendCode,
            Err(_) => TwoFactorCallbackResponse::Abort,
        }
    }
}

fn error_out(out: *mut *mut c_char, message: impl Into<String>) {
    if !out.is_null() {
        let value = CString::new(message.into()).unwrap_or_default();
        unsafe {
            *out = value.into_raw();
        }
    }
}

fn string_out(out: *mut *mut c_char, message: String) {
    if !out.is_null() {
        let value = CString::new(message).unwrap_or_default();
        unsafe {
            *out = value.into_raw();
        }
    }
}

fn report_text(report: &Report) -> String {
    format!("{report}")
}

#[no_mangle]
pub unsafe extern "C" fn ib_apple_signin(
    apple_id: *const c_char,
    password: *const c_char,
    storage_dir: *const c_char,
    two_factor: IbTwoFactorCallback,
    context: *mut c_void,
    out_summary: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let apple_id = crate::req_str(apple_id).unwrap_or("").trim().to_lowercase();
    let password = crate::req_str(password).unwrap_or("");
    let storage = crate::req_str(storage_dir)
        .unwrap_or("")
        .trim()
        .to_string();
    if apple_id.is_empty() || password.is_empty() {
        error_out(error, "Apple ID 或密码为空");
        return 1;
    }
    if storage.is_empty() {
        error_out(error, "存储目录为空");
        return 1;
    }

    let bridge = TwoFactorBridge {
        callback: two_factor,
        context,
    };

    let result: Result<(SignSession, String), String> = (|| {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .map_err(|e| format!("无法启动运行时：{e}"))?;

        let storage_path = PathBuf::from(&storage);
        let _ = std::fs::create_dir_all(&storage_path);

        let signed_in = runtime.block_on(async {
            let mut account = AppleAccount::builder(&apple_id)
                .build()
                .await
                .map_err(|e| format!("Apple ID 登录初始化失败：{}", report_text(&e)))?;

            let callback = move |params: TwoFactorCallbackParams| {
                let answer = bridge.ask(&params);
                std::future::ready(Ok(answer))
            };
            account
                .login(password, callback)
                .await
                .map_err(|e| format!("Apple ID 登录失败：{}", report_text(&e)))?;

            let token = account
                .get_app_token("xcode.auth")
                .await
                .map_err(|e| format!("获取开发者令牌失败：{}", report_text(&e)))?;
            let adsid = account
                .spd
                .as_ref()
                .and_then(|spd| spd.get("adsid"))
                .and_then(|value| value.as_string())
                .ok_or_else(|| "登录响应里没有 adsid".to_string())?
                .to_string();

            let mut developer = DeveloperSession::new(
                token,
                adsid,
                account.grandslam_client.clone(),
                account.anisette_generator.clone(),
            );
            let teams = developer
                .list_teams()
                .await
                .map_err(|e| format!("获取开发者团队失败：{}", report_text(&e)))?;
            let team = teams
                .into_iter()
                .next()
                .ok_or_else(|| "这个 Apple ID 没有开发者团队".to_string())?;
            let summary = format!(
                "{} ({})",
                team.name.clone().unwrap_or_else(|| "未命名团队".to_string()),
                team.team_id
            );

            let sideloader = SideloaderBuilder::<NoCerts, NoExtensions>::new(
                developer,
                apple_id.clone(),
            )
            .team_selection(TeamSelection::First)
            .max_certs_behavior(MaxCertsBehavior::Error)
            .extensions_behavior(ExtensionsBehaviorSelection::Fixed(
                ExtensionsBehavior::RegisterAll,
            ))
            .storage(Box::new(FsStorage::new(storage_path.clone())))
            .machine_name("iBridge".to_string())
            .build();

            Ok::<_, String>((sideloader, summary))
        })?;

        let (sideloader, summary) = signed_in;
        Ok((
            SignSession {
                runtime,
                sideloader,
                storage_dir: storage_path,
            },
            summary,
        ))
    })();

    match result {
        Ok((session, summary)) => {
            if let Ok(mut slot) = SIGN_SESSION.lock() {
                *slot = Some(session);
            }
            string_out(out_summary, summary);
            0
        }
        Err(message) => {
            error_out(error, message);
            1
        }
    }
}

#[no_mangle]
pub extern "C" fn ib_apple_signout() {
    if let Ok(mut slot) = SIGN_SESSION.lock() {
        *slot = None;
    }
}

#[no_mangle]
pub extern "C" fn ib_apple_signed_in() -> i32 {
    SIGN_SESSION
        .lock()
        .map(|slot| if slot.is_some() { 1 } else { 0 })
        .unwrap_or(0)
}

fn sign_ipa_blocking(
    ipa_path: &str,
    udid: &str,
) -> Result<PathBuf, String> {
    let mut guard = SIGN_SESSION
        .lock()
        .map_err(|_| "签名会话锁失败".to_string())?;
    let session = guard
        .as_mut()
        .ok_or_else(|| "尚未登录 Apple ID".to_string())?;
    let _ = &session.storage_dir;
    let signed = session.runtime.block_on(async {
        session
            .sideloader
            .sign_app(
                PathBuf::from(ipa_path),
                None,
                None::<fn(f32) -> Ready<()>>,
                None,
                if udid.is_empty() { None } else { Some(udid) },
            )
            .await
            .map_err(|e| format!("签名失败：{}", report_text(&e)))
    })?;
    Ok(signed.0)
}

#[no_mangle]
pub unsafe extern "C" fn ib_apple_sign_ipa(
    ipa_path: *const c_char,
    udid: *const c_char,
    out_app_path: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    let ipa = crate::req_str(ipa_path).unwrap_or("").trim().to_string();
    let udid = crate::req_str(udid).unwrap_or("").trim().to_string();
    if ipa.is_empty() {
        error_out(error, "IPA 路径为空");
        return 1;
    }
    match sign_ipa_blocking(&ipa, &udid) {
        Ok(path) => {
            string_out(out_app_path, path.to_string_lossy().to_string());
            0
        }
        Err(message) => {
            error_out(error, message);
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn ib_apple_sign_and_install_ipa(
    ipa_path: *const c_char,
    udid: *const c_char,
    error: *mut *mut c_char,
) -> i32 {
    let ipa = crate::req_str(ipa_path).unwrap_or("").trim().to_string();
    let udid = crate::req_str(udid).unwrap_or("").trim().to_string();
    if ipa.is_empty() {
        error_out(error, "IPA 路径为空");
        return 1;
    }
    let app_path = match sign_ipa_blocking(&ipa, &udid) {
        Ok(path) => path,
        Err(message) => {
            error_out(error, message);
            return 1;
        }
    };
    let result = crate::device::runtime().block_on(crate::device::install_local_app(&app_path));
    match result {
        Ok(()) => 0,
        Err(message) => {
            error_out(error, format!("签名成功但安装失败：{message}"));
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn ib_apple_free_string(pointer: *mut c_char) {
    if !pointer.is_null() {
        drop(unsafe { CString::from_raw(pointer) });
    }
}
