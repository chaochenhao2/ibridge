import Foundation

enum CapabilityStatus {
    case available
    case limited
    case unavailable

    var title: String {
        switch self {
        case .available: return "可用"
        case .limited: return "受限"
        case .unavailable: return "不可用"
        }
    }
}

struct Capability: Identifiable {
    let id = UUID()
    let name: String
    let detail: String
    let status: CapabilityStatus

    static let inventory: [Capability] = [
        .init(name: "设备信息读取", detail: "通过公开的 UIKit 接口读取设备与系统信息。", status: .available),
        .init(name: "App 内 TCP 回环", detail: "可以在本 App 沙箱内完成监听与连接测试。", status: .available),
        .init(name: "应用内自配对", detail: "通过回环令牌握手和命令通道控制本 App 自身状态。", status: .available),
        .init(name: "设备端自配对（iOS 27+）", detail: "广播 RPPairing 服务，在 设置 → 开发者模式 中与本机 iBridge 配对。", status: .available),
        .init(name: "配对后的远程控制", detail: "支持 LocalDevVPN 一键回环（WireGuard 备用），通过 RPPairing 隧道读取设备信息、应用列表、系统日志、AFC 文件，启动/卸载应用，截屏，并可重启/关机。", status: .available),
        .init(name: "安装 IPA", detail: "支持 Apple ID 登录（含双重认证）在设备端签名并安装任意 IPA，也可直接安装已签名 IPA。", status: .available),
        .init(name: "自身生命周期管理", detail: "只能在 iOS 生命周期规则内管理本 App 的界面和任务。", status: .limited),
        .init(name: "控制 iOS 系统界面", detail: "通过配对后的 HID 通道可点击、滑动、输入文本、旋转屏幕、按硬件键和读写剪贴板。", status: .available),
        .init(name: "Apple 配对 / Lockdown", detail: "通过 RPPairing 隧道可访问 lockdownd 与 RSD 开发者服务。", status: .available),
        .init(name: "静默安装任意 IPA", detail: "配对后可经 installation_proxy 安装 IPA，支持 Apple ID 签名后安装。", status: .available),
        .init(name: "全局触摸注入", detail: "通过配对后的 UniversalHid 通道向设备注入触摸与拖动。", status: .available),
        .init(name: "读取全系统日志", detail: "通过 syslog_relay 读取并轮询设备系统日志。", status: .available),
        .init(name: "开发者服务", detail: "配对后可访问 HID、设备外观与辅助功能配置、壁纸预览、修改设备名称、DVT 定位/网络/系统/GPU/能耗监控与硬件网络信息、诊断、备份恢复、调试代理（debug_proxy）与 JIT 附加/启动、崩溃日志、描述文件、应用容器、网络抓包、设备通知、os_log、进入恢复模式、屏幕镜像（HEVC）与实时画面等开发者服务。", status: .available)
    ]
}
