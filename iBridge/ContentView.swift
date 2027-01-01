import SwiftUI

struct ContentView: View {
    @StateObject private var logs = LoggerStore()
    @StateObject private var probe = LoopbackProbe()
    @StateObject private var control = SelfControlService()
    @ObservedObject private var pairing = OnDevicePairing.shared
    private let device = DeviceInfo.current

    var body: some View {
        NavigationStack {
            List {
                Section("设备信息") {
                    infoRow("设备名称", device.name)
                    infoRow("机型", device.model)
                    infoRow("系统", "\(device.systemName) \(device.systemVersion)")
                    infoRow("设备标识", device.identifierForVendor)
                    infoRow("屏幕", "\(Int(UIScreen.main.bounds.width))x\(Int(UIScreen.main.bounds.height)) @\(String(format: "%.2f", UIScreen.main.scale))x")
                    infoRow("原生分辨率", "\(Int(UIScreen.main.nativeBounds.width))x\(Int(UIScreen.main.nativeBounds.height))")
                }

                Section("自连接测试") {
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("本地 TCP 回环")
                                .font(.headline)
                            Text(probe.result)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if probe.isRunning {
                            ProgressView()
                        }
                    }
                    Button("运行自连接测试") {
                        logs.add("已请求回环测试")
                        probe.run { logs.add($0) }
                    }
                    .disabled(probe.isRunning)
                    Button("停止测试", role: .destructive) {
                        probe.stop()
                        logs.add("已停止回环测试")
                    }
                    .disabled(!probe.isRunning)
                }

                Section("应用内自配对与控制") {
                    infoRow("状态", control.statusText)
                    if control.isActive && !control.isPaired {
                        infoRow("配对码", control.pairingCode)
                    }
                    if !control.isActive {
                        Button("开始应用内自配对") {
                            logs.add("已请求应用内自配对")
                            control.start()
                        }
                    } else {
                        Button("停止应用内自配对", role: .destructive) {
                            control.stop()
                            logs.add("已停止应用内自配对")
                        }
                    }
                    if control.isPaired {
                        HStack {
                            TextField("输入命令：PING / STATUS / ECHO 你好 / ACTION loopback", text: $control.commandText)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("发送") {
                                control.sendCommand()
                            }
                            .disabled(control.commandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || control.isBusy)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8)], alignment: .leading, spacing: 8) {
                            Button("测试连通") { control.sendCommand("PING") }
                            Button("查询状态") { control.sendCommand("STATUS") }
                            Button("回环测试") { control.sendCommand("ACTION loopback") }
                            Button("清空日志") { control.sendCommand("ACTION clearlog") }
                        }
                        .buttonStyle(.bordered)
                        .font(.caption)
                        .disabled(control.isBusy)
                        Text("返回：\(control.lastResponse)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Text("应用内自配对只作用于本 App 沙箱；真正的设备端配对见下方。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("设备端自配对（iOS 27+）") {
                    infoRow("状态", pairing.statusText)
                    if case .pin(let code) = pairing.phase {
                        HStack {
                            Text("配对码").font(.headline)
                            Spacer()
                            Text(code)
                                .font(.system(.title2, design: .monospaced).weight(.bold))
                                .textSelection(.enabled)
                        }
                        Text("打开 设置 → 隐私与安全性 → 开发者模式 → 与 iBridge 配对，然后输入锁屏密码和上面的配对码。配对期间请让 iBridge 保持后台运行。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if pairing.isActive {
                        Text("打开 设置 → 隐私与安全性 → 开发者模式，点击「与 iBridge 配对」。6 位配对码会显示在这里。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button(pairing.isPaired ? "重新开始设备端配对" : "开始设备端配对") {
                            logs.add("已请求设备端配对")
                            pairing.start()
                        }
                        .disabled(!OnDevicePairing.isSupported)
                        if !OnDevicePairing.isSupported {
                            Text("需要 iOS 27 或更高版本。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if pairing.isActive {
                        Button("停止配对", role: .destructive) {
                            pairing.cancel()
                            logs.add("已停止设备端配对")
                        }
                    }
                    infoRow("配对文件", pairing.pairingFileInfo)
                    if pairing.isPaired {
                        Button("清除已保存的配对文件", role: .destructive) {
                            pairing.clearSavedPairing()
                        }
                    }
                    if pairing.backgroundLimited {
                        Text("系统限制了后台运行时间。如果配对中断，请重新打开 iBridge 并立即从设置里完成配对。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }

                Section("能力清单") {
                    ForEach(Capability.inventory) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.name).font(.subheadline.weight(.semibold))
                                Spacer()
                                statusBadge(item.status)
                            }
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                    }
                }

                Section {
                    if logs.entries.isEmpty {
                        Text("暂无事件").foregroundStyle(.secondary)
                    } else {
                        ForEach(logs.entries.indices, id: \.self) { index in
                            Text(logs.entries[index])
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    Button("清空日志", role: .destructive) {
                        logs.clear()
                    }
                } header: {
                    HStack {
                        Text("事件日志")
                        Spacer()
                        Text("\(logs.entries.count) 条")
                            .font(.caption2)
                    }
                }
            }
            .navigationTitle("iBridge")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Text("0.4").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            logs.add("iBridge 已启动")
            logs.add("设备：\(device.model)，\(device.systemVersion)")
            pairing.onLog = { logs.add($0) }
            control.onLog = { logs.add($0) }
            control.onAction = { action in
                switch action.lowercased() {
                case "loopback":
                    probe.run { logs.add($0) }
                    return "回环测试已开始"
                case "clearlog":
                    logs.clear()
                    return "事件日志已清空"
                case "device":
                    let current = DeviceInfo.current
                    return "\(current.model) \(current.systemName) \(current.systemVersion) 屏幕 \(Int(UIScreen.main.bounds.width))x\(Int(UIScreen.main.bounds.height))"
                default:
                    return "未知操作 \(action)"
                }
            }
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func statusBadge(_ status: CapabilityStatus) -> some View {
        switch status {
        case .available:
            Text(status.title).foregroundStyle(.green)
        case .limited:
            Text(status.title).foregroundStyle(.orange)
        case .unavailable:
            Text(status.title).foregroundStyle(.secondary)
        }
    }
}
