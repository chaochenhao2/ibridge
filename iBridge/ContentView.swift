import SwiftUI
import UniformTypeIdentifiers

private enum IPAImportMode {
    case signed
    case appleSign
    case afcUpload
    case ddiImage
    case ddiSignature
    case profile
    case containerUpload
}

struct ContentView: View {
    @StateObject private var logs = LoggerStore()
    @StateObject private var probe = LoopbackProbe()
    @StateObject private var control = SelfControlService()
    @ObservedObject private var pairing = OnDevicePairing.shared
    @ObservedObject private var deviceControl = DeviceControl.shared
    @State private var powerAction: String?
    @State private var showIPAImporter = false
    @State private var importerMode: IPAImportMode = .signed
    @State private var showRestoreConfirm = false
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

                Section("电脑模式（配对后控制本机）") {
                    if deviceControl.localDevVPNInstalled {
                        Button {
                            deviceControl.startLocalDevVPN()
                        } label: {
                            Label("一键启动 LocalDevVPN 并连接", systemImage: "bolt.horizontal.circle")
                        }
                        .disabled(deviceControl.localDevVPNOpening || deviceControl.busy)
                        Text("点击后会打开 LocalDevVPN 自动连接回环并返回 iBridge，返回后自动连接设备。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("未检测到 LocalDevVPN。可以安装后一键启动，或使用下方 WireGuard 回环。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    DisclosureGroup("备用：WireGuard 回环") {
                        infoRow("回环服务", deviceControl.loopbackText)
                        if deviceControl.loopbackState == 0 {
                            Button("启动回环服务") {
                                deviceControl.startLoopback()
                            }
                        } else {
                            Button("停止回环服务", role: .destructive) {
                                deviceControl.stopLoopback()
                            }
                        }
                        if let url = deviceControl.configURL {
                            ShareLink(item: url) {
                                Label("分享 Loopback.conf 给 WireGuard", systemImage: "square.and.arrow.up")
                            }
                        } else {
                            Button("生成 Loopback 配置") {
                                deviceControl.prepareConfig()
                            }
                        }
                        Text("步骤：1) 启动回环服务；2) 生成并分享 Loopback.conf，在 WireGuard 中导入并打开 VPN；3) 连接设备。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    infoRow("设备连接", deviceControl.deviceConnected ? "已连接" : "未连接")
                    if !deviceControl.deviceConnected {
                        Button("连接设备") {
                            deviceControl.connect()
                        }
                        .disabled(deviceControl.busy)
                    } else {
                        Button("断开设备", role: .destructive) {
                            deviceControl.disconnect()
                        }
                    }
                    if deviceControl.busy && !deviceControl.displayStreaming {
                        ProgressView()
                    }
                    if let progress = deviceControl.installProgress {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: Double(progress), total: 100)
                            Text("安装进度 \(progress)%")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if deviceControl.deviceConnected {
                        Button("刷新设备信息") { deviceControl.refreshInfo() }
                        Button("读取应用列表") { deviceControl.listApps() }
                        Button("截取屏幕") { deviceControl.takeScreenshot() }
                        Button(deviceControl.liveScreen ? "停止实时画面" : "开始实时画面") {
                            deviceControl.toggleLiveScreen()
                        }
                        Button(deviceControl.displayStreaming ? "停止屏幕镜像" : "开始屏幕镜像（HEVC）") {
                            deviceControl.toggleDisplayStream()
                        }
                        if !deviceControl.displayStatus.isEmpty {
                            Text(deviceControl.displayStatus)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("读取系统日志") { deviceControl.readSyslog() }
                            Button(deviceControl.syslogStreaming ? "停止实时日志" : "开始实时日志") {
                                deviceControl.toggleSyslogStream()
                            }
                        }
                        .buttonStyle(.bordered)
                        .font(.caption)
                        Button("采集系统诊断") { deviceControl.captureSysdiagnose() }
                        if let url = deviceControl.sysdiagnoseURL {
                            ShareLink(item: url) {
                                Label("分享系统诊断文件", systemImage: "square.and.arrow.up")
                            }
                        }
                        Button("安装已签名 IPA") {
                            importerMode = .signed
                            showIPAImporter = true
                        }
                        Button("重启设备", role: .destructive) { powerAction = "restart" }
                        Button("关机", role: .destructive) { powerAction = "shutdown" }
                        Button("进入恢复模式", role: .destructive) { powerAction = "recovery" }
                        if !deviceControl.infoText.isEmpty {
                            Text(deviceControl.infoText)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                        if let image = deviceControl.screenshot {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        if !deviceControl.syslogText.isEmpty {
                            DisclosureGroup("系统日志") {
                                ScrollView {
                                    Text(deviceControl.syslogText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 220)
                            }
                        }
                        if !deviceControl.appsText.isEmpty {
                            DisclosureGroup("应用列表") {
                                ScrollView {
                                    Text(deviceControl.appsText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 260)
                            }
                        }
                        TextField("应用 Bundle ID（启动/卸载用）", text: $deviceControl.bundleID)
                            .font(.system(.caption, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        HStack {
                            Button("启动应用") { deviceControl.launchApp() }
                            Button("卸载应用", role: .destructive) { deviceControl.uninstallApp() }
                            Button("获取图标") { deviceControl.loadAppIcon() }
                        }
                        .buttonStyle(.bordered)
                        .font(.caption)
                        if let icon = deviceControl.appIcon {
                            Image(uiImage: icon)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 64, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        DisclosureGroup("设备诊断") {
                            HStack {
                                Button("电池") { deviceControl.loadDiagnostics("battery") }
                                Button("Wi-Fi") { deviceControl.loadDiagnostics("wifi") }
                                Button("存储") { deviceControl.loadDiagnostics("nand") }
                                Button("全部") { deviceControl.loadDiagnostics("all") }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            if !deviceControl.diagnosticsText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.diagnosticsText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 220)
                            }
                        }
                        DisclosureGroup("文件管理（AFC）") {
                            TextField("设备路径，例如 /PublicStaging", text: $deviceControl.filePath)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            HStack {
                                Button("列出目录") { deviceControl.listDir() }
                                Button("读取文件") { deviceControl.readFile() }
                                Button("上传文件到当前目录") {
                                    importerMode = .afcUpload
                                    showIPAImporter = true
                                }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            if !deviceControl.filesText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.filesText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 180)
                            }
                            if !deviceControl.filePreview.isEmpty {
                                ScrollView {
                                    Text(deviceControl.filePreview)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 180)
                            }
                            TextField("重命名/移动目标路径", text: $deviceControl.renameTarget)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            HStack {
                                Button("创建目录") { deviceControl.makeDirectory() }
                                Button("删除路径", role: .destructive) { deviceControl.deletePath() }
                                Button("重命名/移动") { deviceControl.renamePath() }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                        }
                        DisclosureGroup("开发者镜像（DDI）") {
                            HStack {
                                Button("选择镜像") {
                                    importerMode = .ddiImage
                                    showIPAImporter = true
                                }
                                Button("选择签名") {
                                    importerMode = .ddiSignature
                                    showIPAImporter = true
                                }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            Text("镜像：\(deviceControl.ddiImageInfo)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text("签名：\(deviceControl.ddiSignatureInfo)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            HStack {
                                Button("查询开发者模式") { deviceControl.queryDeveloperMode() }
                                Button("查询已挂载") { deviceControl.lookupDeveloperImage() }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            HStack {
                                Button("挂载镜像") { deviceControl.mountDeveloperImage() }
                                Button("卸载镜像", role: .destructive) { deviceControl.unmountDeveloperImage() }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            if !deviceControl.ddiStatus.isEmpty {
                                Text(deviceControl.ddiStatus)
                                    .font(.caption2)
                                    .textSelection(.enabled)
                            }
                        }
                        DisclosureGroup("触控与输入（HID）") {
                            HStack {
                                TextField("X", text: $deviceControl.tapX)
                                    .keyboardType(.numberPad)
                                    .textFieldStyle(.roundedBorder)
                                TextField("Y", text: $deviceControl.tapY)
                                    .keyboardType(.numberPad)
                                    .textFieldStyle(.roundedBorder)
                            }
                            .font(.system(.caption, design: .monospaced))
                            HStack {
                                Button("点击") { deviceControl.tapScreen() }
                                Button("滑动到 X2/Y2") { deviceControl.swipeScreen() }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            HStack {
                                TextField("X2", text: $deviceControl.swipeEndX)
                                    .keyboardType(.numberPad)
                                    .textFieldStyle(.roundedBorder)
                                TextField("Y2", text: $deviceControl.swipeEndY)
                                    .keyboardType(.numberPad)
                                    .textFieldStyle(.roundedBorder)
                            }
                            .font(.system(.caption, design: .monospaced))
                            TextField("要输入的文本（英文/数字/常用符号）", text: $deviceControl.inputText)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            HStack {
                                Button("发送文本") { deviceControl.typeText() }
                                Button("左旋") { deviceControl.rotateDevice("left") }
                                Button("右旋") { deviceControl.rotateDevice("right") }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 6)], alignment: .leading, spacing: 6) {
                                Button("Home") { deviceControl.pressButton("home") }
                                Button("电源") { deviceControl.pressButton("power") }
                                Button("音量+") { deviceControl.pressButton("volume-up") }
                                Button("音量-") { deviceControl.pressButton("volume-down") }
                                Button("静音") { deviceControl.pressButton("mute") }
                                Button("Siri") { deviceControl.pressButton("siri") }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                        }
                        DisclosureGroup("剪贴板") {
                            TextField("剪贴板文本", text: $deviceControl.clipboardText)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            HStack {
                                Button("读取设备剪贴板") { deviceControl.readClipboard() }
                                Button("写入设备剪贴板") { deviceControl.writeClipboard() }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                        }
                        DisclosureGroup("调试器 / JIT") {
                            TextField("调试命令，例如 qSupported / vAttach;1a2b", text: $deviceControl.debugCommand)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            HStack {
                                Button("连接调试器") { deviceControl.debugConnect() }
                                Button("发送命令") { deviceControl.debugSend() }
                                Button("断开", role: .destructive) { deviceControl.debugDisconnect() }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            TextField("要附加的 PID", text: $deviceControl.processPID)
                                .keyboardType(.numberPad)
                                .font(.system(.caption, design: .monospaced))
                            Button("附加到 PID（JIT 调试）") { deviceControl.jitAttach() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            Button("启动应用并启用 JIT（使用上方 Bundle ID）") { deviceControl.jitLaunchApp() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            if !deviceControl.debugResponse.isEmpty {
                                ScrollView {
                                    Text(deviceControl.debugResponse)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 180)
                            }
                        }
                        DisclosureGroup("崩溃日志") {
                            HStack {
                                Button("刷新崩溃日志列表") { deviceControl.loadCrashLogs() }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            if !deviceControl.crashListText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.crashListText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 160)
                            }
                            TextField("崩溃日志文件名", text: $deviceControl.crashName)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            HStack {
                                Button("读取") { deviceControl.readCrashLog() }
                                Button("删除", role: .destructive) { deviceControl.deleteCrashLog() }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            if !deviceControl.crashLogText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.crashLogText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 220)
                            }
                        }
                        DisclosureGroup("描述文件（misagent）") {
                            Button("读取已安装描述文件") { deviceControl.loadProfiles() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            if !deviceControl.profilesText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.profilesText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 180)
                            }
                            Button("安装描述文件（.mobileprovision）") {
                                importerMode = .profile
                                showIPAImporter = true
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            TextField("描述文件 UUID", text: $deviceControl.profileUUID)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("移除描述文件", role: .destructive) { deviceControl.removeProfile() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                        }
                        DisclosureGroup("应用容器（HouseArrest）") {
                            Text("使用上方「应用 Bundle ID」和「文件管理（AFC）」中的路径访问该应用容器。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            HStack {
                                Button("列出容器目录") { deviceControl.listContainer() }
                                Button("读取容器文件") { deviceControl.readContainerFile() }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            HStack {
                                Button("上传文件到容器目录") {
                                    importerMode = .containerUpload
                                    showIPAImporter = true
                                }
                                Button("删除容器路径", role: .destructive) { deviceControl.deleteContainerPath() }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            if !deviceControl.containerText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.containerText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 160)
                            }
                            if !deviceControl.containerPreview.isEmpty {
                                ScrollView {
                                    Text(deviceControl.containerPreview)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 160)
                            }
                        }
                        DisclosureGroup("网络抓包（pcap）") {
                            Button("抓包 5 秒") { deviceControl.capturePcap() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            if !deviceControl.pcapInfo.isEmpty {
                                Text(deviceControl.pcapInfo)
                                    .font(.caption2)
                                    .textSelection(.enabled)
                            }
                            if let url = deviceControl.pcapURL {
                                ShareLink(item: url) {
                                    Label("分享 pcap 文件", systemImage: "square.and.arrow.up")
                                }
                            }
                        }
                        DisclosureGroup("网络监控（DVT）") {
                            Button("监控网络连接 5 秒") { deviceControl.monitorNetwork() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            if !deviceControl.networkMonitorText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.networkMonitorText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 200)
                            }
                        }
                        DisclosureGroup("系统监控（CPU / 内存）") {
                            Button("采样进程 5 秒") { deviceControl.monitorSystem() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            if !deviceControl.systemMonitorText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.systemMonitorText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 240)
                            }
                        }
                        DisclosureGroup("GPU 监控") {
                            Button("采样 GPU 5 秒") { deviceControl.monitorGPU() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            if !deviceControl.gpuMonitorText.isEmpty {
                                Text(deviceControl.gpuMonitorText)
                                    .font(.system(.caption2, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                        }
                        DisclosureGroup("设备通知（notification_proxy）") {
                            Button("监听通知 5 秒") { deviceControl.monitorNotifications() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            if !deviceControl.notificationsText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.notificationsText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 180)
                            }
                            TextField("通知名称", text: $deviceControl.notificationName)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("发送通知") { deviceControl.postNotification() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                        }
                        DisclosureGroup("os_log 日志（os_trace_relay）") {
                            TextField("PID（留空为全部进程）", text: $deviceControl.oslogPID)
                                .keyboardType(.numberPad)
                                .font(.system(.caption, design: .monospaced))
                            Button("采集 os_log 5 秒") { deviceControl.captureOslog() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            if !deviceControl.oslogText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.oslogText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 220)
                            }
                        }
                        DisclosureGroup("能耗监控（DVT）") {
                            Button("采样各进程能耗") { deviceControl.monitorEnergy() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            if !deviceControl.energyMonitorText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.energyMonitorText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 220)
                            }
                        }
                        DisclosureGroup("DVT 硬件与网络信息") {
                            Button("读取硬件/网络信息") { deviceControl.loadDVTInfo() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            if !deviceControl.dvtInfoText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.dvtInfoText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 260)
                            }
                        }
                        DisclosureGroup("设备配置与外观") {
                            Button("读取当前配置") { deviceControl.loadDeviceConfig() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            if !deviceControl.deviceConfigText.isEmpty {
                                Text(deviceControl.deviceConfigText)
                                    .font(.system(.caption2, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            HStack {
                                Button("浅色模式") { deviceControl.setDeviceConfig("appearance", "light") }
                                Button("深色模式") { deviceControl.setDeviceConfig("appearance", "dark") }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            TextField("文字大小（如 medium / large / xxxLarge）", text: $deviceControl.deviceTextSize)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("设置文字大小") {
                                deviceControl.setDeviceConfig("text_size", deviceControl.deviceTextSize)
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("减少动态效果").font(.caption2)
                                    Button("开") { deviceControl.setDeviceConfig("reduce_motion", "on") }
                                    Button("关") { deviceControl.setDeviceConfig("reduce_motion", "off") }
                                }
                                HStack {
                                    Text("增强对比度").font(.caption2)
                                    Button("开") { deviceControl.setDeviceConfig("increase_contrast", "on") }
                                    Button("关") { deviceControl.setDeviceConfig("increase_contrast", "off") }
                                }
                                HStack {
                                    Text("降低透明度").font(.caption2)
                                    Button("开") { deviceControl.setDeviceConfig("reduce_transparency", "on") }
                                    Button("关") { deviceControl.setDeviceConfig("reduce_transparency", "off") }
                                }
                                HStack {
                                    Text("布局边框").font(.caption2)
                                    Button("开") { deviceControl.setDeviceConfig("show_borders", "on") }
                                    Button("关") { deviceControl.setDeviceConfig("show_borders", "off") }
                                }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption2)
                            TextField("颜色滤镜（如 Protanopia，留空关闭）", text: $deviceControl.colorFilterName)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("应用颜色滤镜") {
                                deviceControl.setDeviceConfig("color_filter", deviceControl.colorFilterName)
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            HStack {
                                Button("主屏幕壁纸预览") { deviceControl.loadWallpaper("home") }
                                Button("锁屏壁纸预览") { deviceControl.loadWallpaper("lock") }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            if let wallpaper = deviceControl.wallpaperImage {
                                Image(uiImage: wallpaper)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxHeight: 240)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            TextField("新设备名称", text: $deviceControl.newDeviceName)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("修改设备名称") { deviceControl.setDeviceName() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                        }
                        DisclosureGroup("模拟定位") {
                            HStack {
                                TextField("纬度", text: $deviceControl.latitude)
                                    .keyboardType(.numbersAndPunctuation)
                                    .textFieldStyle(.roundedBorder)
                                TextField("经度", text: $deviceControl.longitude)
                                    .keyboardType(.numbersAndPunctuation)
                                    .textFieldStyle(.roundedBorder)
                            }
                            .font(.system(.caption, design: .monospaced))
                            HStack {
                                Button("设置定位") { deviceControl.setLocation() }
                                Button("清除定位") { deviceControl.clearLocation() }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                        }
                        DisclosureGroup("备份与恢复") {
                            HStack {
                                Button("备份设备到本 App") { deviceControl.backupDevice() }
                                Button("从备份恢复", role: .destructive) {
                                    showRestoreConfirm = true
                                }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            if !deviceControl.backupInfo.isEmpty {
                                Text(deviceControl.backupInfo)
                                    .font(.caption2)
                                    .textSelection(.enabled)
                            }
                            Text("备份保存在 App 的 Application Support/iBridge/backups，恢复会覆盖设备数据。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        DisclosureGroup("进程管理") {
                            TextField("PID", text: $deviceControl.processPID)
                                .keyboardType(.numberPad)
                                .font(.system(.caption, design: .monospaced))
                            HStack {
                                Button("列出进程") { deviceControl.listProcesses() }
                                Button("结束进程", role: .destructive) { deviceControl.killProcess() }
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            if !deviceControl.processesText.isEmpty {
                                ScrollView {
                                    Text(deviceControl.processesText)
                                        .font(.system(.caption2, design: .monospaced))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                                .frame(maxHeight: 200)
                            }
                        }
                    }
                    DisclosureGroup("Apple ID 签名（安装任意 IPA）") {
                        if deviceControl.appleSignedIn {
                            Text("已登录：\(deviceControl.appleSummary)")
                                .font(.caption)
                            Button("选择 IPA 并签名安装") {
                                importerMode = .appleSign
                                showIPAImporter = true
                            }
                            .disabled(!deviceControl.deviceConnected || deviceControl.busy)
                            if !deviceControl.deviceConnected {
                                Text("需要先连接设备并刷新设备信息以获取 UDID。")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Button("退出 Apple ID", role: .destructive) {
                                deviceControl.signOutAppleID()
                            }
                        } else {
                            TextField("Apple ID", text: $deviceControl.appleID)
                                .keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            SecureField("Apple ID 密码", text: $deviceControl.applePassword)
                            Button("登录 Apple ID") {
                                deviceControl.signInAppleID()
                            }
                            .disabled(deviceControl.busy)
                            Text("登录后可用 Apple ID 签名并安装未签名 IPA；需要连接设备以注册 UDID。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !deviceControl.lastMessage.isEmpty {
                        Text(deviceControl.lastMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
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
                    Text("0.21").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            logs.add("iBridge 已启动")
            logs.add("设备：\(device.model)，\(device.systemVersion)")
            pairing.onLog = { logs.add($0) }
            control.onLog = { logs.add($0) }
            deviceControl.onLog = { logs.add($0) }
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
        .fileImporter(
            isPresented: $showIPAImporter,
            allowedContentTypes: importerMode == .afcUpload || importerMode == .containerUpload ? [.item] : (importerMode == .ddiImage || importerMode == .ddiSignature || importerMode == .profile) ? [.data] : [UTType(filenameExtension: "ipa") ?? .data]
        ) { result in
            if case .success(let url) = result {
                switch importerMode {
                case .signed:
                    deviceControl.installIPA(from: url)
                case .appleSign:
                    deviceControl.signAndInstallIPA(from: url)
                case .afcUpload:
                    deviceControl.uploadFile(from: url)
                case .ddiImage:
                    deviceControl.selectDDI(kind: "image", from: url)
                case .ddiSignature:
                    deviceControl.selectDDI(kind: "signature", from: url)
                case .profile:
                    deviceControl.installProfile(from: url)
                case .containerUpload:
                    deviceControl.uploadContainerFile(from: url)
                }
            } else if case .failure(let error) = result {
                logs.add("选择 IPA 失败：\(error.localizedDescription)")
            }
        }
        .confirmationDialog(
            "确认从备份恢复？",
            isPresented: $showRestoreConfirm,
            titleVisibility: .visible
        ) {
            Button("确认恢复备份", role: .destructive) {
                deviceControl.restoreDevice()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("恢复会覆盖设备上的数据，期间请勿断开连接。")
        }
        .alert("Apple ID 双重认证", isPresented: $deviceControl.showTwoFactor) {
            TextField("6 位验证码", text: $deviceControl.twoFactorCode)
                .keyboardType(.numberPad)
            Button("提交") { deviceControl.submitTwoFactor() }
            if deviceControl.twoFactorCanRequestSMS {
                Button("发送短信验证码") { deviceControl.requestSMSCode() }
            }
            Button("取消", role: .cancel) { deviceControl.cancelTwoFactor() }
        } message: {
            Text(deviceControl.twoFactorMessage)
        }
        .onOpenURL { url in
            if url.scheme?.lowercased() == "ibridge" {
                logs.add("已通过 ibridge:// 返回")
                deviceControl.handleLocalDevVPNReturn()
            }
        }
        .confirmationDialog(
            "确认电源操作",
            isPresented: Binding(
                get: { powerAction != nil },
                set: { if !$0 { powerAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let action = powerAction {
                Button(action == "restart" ? "确认重启设备" : (action == "shutdown" ? "确认关机" : "确认进入恢复模式"), role: .destructive) {
                    if action == "recovery" {
                        deviceControl.enterRecovery()
                    } else {
                        deviceControl.power(action)
                    }
                    powerAction = nil
                }
            }
            Button("取消", role: .cancel) { powerAction = nil }
        } message: {
            Text(powerAction == "recovery" ? "设备将重启进入恢复模式，需要连接电脑才能退出。" : "该操作会立即中断 iPhone 当前运行。")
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
