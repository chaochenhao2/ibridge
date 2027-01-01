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
        .init(name: "安装 IPA", detail: "可安装已签名 IPA（上传 /PublicStaging 后由 installation_proxy 安装）；Apple ID 登录与自动签名尚未接入。", status: .limited),
        .init(name: "自身生命周期管理", detail: "只能在 iOS 生命周期规则内管理本 App 的界面和任务。", status: .limited),
        .init(name: "控制 iOS 系统界面", detail: "沙箱 App 无法注入全局触摸，也无法控制主屏幕或其他 App。", status: .unavailable),
        .init(name: "Apple 配对 / Lockdown", detail: "普通 App 无法直接访问 Lockdown 服务。", status: .unavailable),
        .init(name: "静默安装任意 IPA", detail: "普通 App 没有公开接口可静默安装任意应用。", status: .unavailable),
        .init(name: "全局触摸注入", detail: "没有公开接口可向主屏幕或其他 App 注入触摸。", status: .unavailable),
        .init(name: "读取全系统日志", detail: "App 无法随意读取完整设备控制台日志。", status: .unavailable),
        .init(name: "开发者服务", detail: "需要独立建立通道，不能默认认为可达。", status: .unavailable)
    ]
}
