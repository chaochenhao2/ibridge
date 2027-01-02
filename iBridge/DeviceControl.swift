import Foundation
import SwiftUI
import UIKit
import VideoToolbox
import CoreMedia
import CoreVideo
import CoreImage

private final class TwoFactorBridge {
    static let shared = TwoFactorBridge()
    private let lock = NSLock()
    private var semaphore: DispatchSemaphore?
    private var answer: String?
    private var outBuf: UnsafeMutablePointer<CChar>?
    private var outLen = 0

    func handle(request: String, outBuf: UnsafeMutablePointer<CChar>?, outLen: Int) -> Int32 {
        let sem = DispatchSemaphore(value: 0)
        lock.lock()
        semaphore = sem
        answer = nil
        self.outBuf = outBuf
        self.outLen = outLen
        lock.unlock()

        Task { @MainActor in
            DeviceControl.shared.presentTwoFactor(requestJSON: request)
        }

        if sem.wait(timeout: .now() + 300) == .timedOut {
            return 0
        }
        lock.lock()
        defer { lock.unlock() }
        guard let answer, let outBuf else { return 0 }
        let bytes = Array(answer.utf8) + [0]
        guard bytes.count <= outLen else { return 0 }
        bytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(outBuf, base, bytes.count)
            }
        }
        return 1
    }

    func submit(_ json: String?) {
        lock.lock()
        answer = json
        let sem = semaphore
        lock.unlock()
        sem?.signal()
    }
}

private func ibTwoFactorCallback(
    _ context: UnsafeMutableRawPointer?,
    _ request: UnsafePointer<CChar>?,
    _ outBuf: UnsafeMutablePointer<CChar>?,
    _ outLen: Int
) -> Int32 {
    let text = request.map { String(cString: $0) } ?? "{}"
    return TwoFactorBridge.shared.handle(request: text, outBuf: outBuf, outLen: outLen)
}

private func ibInstallProgressCallback(_ context: UnsafeMutableRawPointer?, _ percent: UInt32) {
    Task { @MainActor in
        DeviceControl.shared.updateInstallProgress(Int(percent))
    }
}

private func ibDisplayFrameCallback(_ context: UnsafeMutableRawPointer?, _ data: UnsafePointer<UInt8>?, _ len: Int) {
    guard let data, len > 0 else { return }
    let frame = Data(bytes: data, count: len)
    DisplayStreamBridge.shared.handle(frame)
}

private let ibDisplayCIContext = CIContext()

private func ibDecompressionOutputCallback(
    _ decompressionOutputRefCon: UnsafeMutableRawPointer?,
    _ sourceFrameRefCon: UnsafeMutableRawPointer?,
    _ status: OSStatus,
    _ infoFlags: VTDecodeInfoFlags,
    _ imageBuffer: CVImageBuffer?,
    _ presentationTimeStamp: CMTime,
    _ presentationDuration: CMTime
) {
    guard status == noErr, let imageBuffer else { return }
    let ciImage = CIImage(cvImageBuffer: imageBuffer)
    guard let cgImage = ibDisplayCIContext.createCGImage(ciImage, from: ciImage.extent) else { return }
    let image = UIImage(cgImage: cgImage)
    Task { @MainActor in
        DeviceControl.shared.finishDisplayFrame(image)
    }
}

/// Decodes Annex-B HEVC frames from the CoreDevice display stream with VideoToolbox.
private final class HevcFrameDecoder {
    private var formatDescription: CMFormatDescription?
    private var session: VTDecompressionSession?
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?

    func reset() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        vps = nil
        sps = nil
        pps = nil
    }

    func feed(_ data: Data) {
        let nals = Self.splitAnnexB(data)
        guard !nals.isEmpty else { return }
        var vcl: [Data] = []
        for nal in nals {
            guard let first = nal.first else { continue }
            let type = (first >> 1) & 0x3f
            switch type {
            case 32: vps = nal
            case 33: sps = nal
            case 34: pps = nal
            default:
                if type <= 31 || type == 39 || type == 40 {
                    vcl.append(nal)
                }
            }
        }
        if session == nil || formatDescription == nil {
            guard let vps, let sps, let pps else { return }
            buildSession(vps: vps, sps: sps, pps: pps)
        }
        guard !vcl.isEmpty else { return }
        decode(nals: vcl)
    }

    private func buildSession(vps: Data, sps: Data, pps: Data) {
        var formatDesc: CMFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vpsRaw in
            sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    guard let vpsPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return OSStatus(-1)
                    }
                    let pointers: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return pointers.withUnsafeBufferPointer { pointerBuf in
                        sizes.withUnsafeBufferPointer { sizeBuf in
                            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: pointers.count,
                                parameterSetPointers: pointerBuf.baseAddress!,
                                parameterSetSizes: sizeBuf.baseAddress!,
                                nalUnitHeaderLength: 4,
                                extensions: nil,
                                formatDescriptionOut: &formatDesc
                            )
                        }
                    }
                }
            }
        }
        guard status == noErr, let formatDesc else { return }
        formatDescription = formatDesc
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        var record = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: ibDecompressionOutputCallback,
            decompressionOutputRefCon: nil
        )
        var newSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDesc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &record,
            decompressionSessionOut: &newSession
        )
        if createStatus == noErr {
            session = newSession
        }
    }

    private func decode(nals: [Data]) {
        guard let formatDescription, let session else { return }
        var payload = Data()
        for nal in nals {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { payload.append(contentsOf: $0) }
            payload.append(nal)
        }
        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payload.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else { return }
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: payload.count
            )
        }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        var sampleSize = payload.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return }
        _ = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            frameRefcon: nil,
            infoFlagsOut: nil
        )
    }

    private static func splitAnnexB(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return [] }
        var starts: [Int] = []
        var i = 0
        while i + 3 < bytes.count {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append(i + 3)
                    i += 3
                    continue
                }
                if bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    starts.append(i + 4)
                    i += 4
                    continue
                }
            }
            i += 1
        }
        guard !starts.isEmpty else { return [] }
        var nals: [Data] = []
        for (index, start) in starts.enumerated() {
            var end = bytes.count
            if index + 1 < starts.count {
                var next = starts[index + 1] - 3
                if next >= 1 && bytes[next - 1] == 0 {
                    next -= 1
                }
                end = next
            }
            if end > start {
                nals.append(Data(bytes[start..<end]))
            }
        }
        return nals
    }
}

private final class DisplayStreamBridge {
    static let shared = DisplayStreamBridge()
    private let queue = DispatchQueue(label: "ibridge.display.decode")
    private let decoder = HevcFrameDecoder()

    func handle(_ frame: Data) {
        queue.async { [decoder] in
            decoder.feed(frame)
        }
    }

    func reset() {
        queue.async { [decoder] in
            decoder.reset()
        }
    }
}

/// Computer-mode control: loopback VPN + RPPairing tunnel + RSD services.
@MainActor
final class DeviceControl: ObservableObject {
    @Published private(set) var loopbackState: Int32 = 0
    @Published private(set) var loopbackSeenMS: Int64 = -1
    @Published private(set) var deviceConnected = false
    @Published private(set) var busy = false
    @Published private(set) var infoText = "未连接"
    @Published private(set) var appsText = ""
    @Published var bundleID = ""
    @Published var tapX = "585"
    @Published var tapY = "1266"
    @Published var swipeEndX = "585"
    @Published var swipeEndY = "400"
    @Published var inputText = ""
    @Published var clipboardText = ""
    @Published var processPID = ""
    @Published private(set) var processesText = ""
    @Published var latitude = "39.9042"
    @Published var longitude = "116.4074"
    @Published private(set) var sysdiagnoseURL: URL?
    @Published private(set) var backupInfo = ""
    @Published var filePath = "/"
    @Published var renameTarget = ""
    @Published private(set) var ddiStatus = ""
    @Published private(set) var ddiImageInfo = "未选择镜像"
    @Published private(set) var ddiSignatureInfo = "未选择签名"
    private var ddiImageData: Data?
    private var ddiSignatureData: Data?
    @Published private(set) var filesText = ""
    @Published private(set) var filePreview = ""
    @Published private(set) var syslogText = ""
    @Published private(set) var syslogStreaming = false
    @Published private(set) var liveScreen = false
    @Published var debugCommand = ""
    @Published private(set) var debugResponse = ""
    @Published private(set) var crashListText = ""
    @Published var crashName = ""
    @Published private(set) var crashLogText = ""
    @Published private(set) var profilesText = ""
    @Published var profileUUID = ""
    @Published private(set) var containerText = ""
    @Published private(set) var containerPreview = ""
    @Published private(set) var pcapInfo = ""
    @Published private(set) var pcapURL: URL?
    @Published private(set) var installProgress: Int?
    @Published private(set) var networkMonitorText = ""
    @Published private(set) var systemMonitorText = ""
    @Published private(set) var gpuMonitorText = ""
    @Published private(set) var notificationsText = ""
    @Published var notificationName = "com.apple.itunes-mobdev.syncWillStart"
    @Published private(set) var oslogText = ""
    @Published var oslogPID = ""
    @Published private(set) var energyMonitorText = ""
    @Published private(set) var dvtInfoText = ""
    @Published private(set) var deviceConfigText = ""
    @Published var deviceTextSize = "large"
    @Published var colorFilterName = ""
    @Published var newDeviceName = ""
    @Published private(set) var wallpaperImage: UIImage?
    @Published private(set) var displayStreaming = false
    @Published private(set) var displayFrames = 0
    @Published private(set) var displayStatus = ""
    @Published private(set) var diagnosticsText = ""
    @Published private(set) var appIcon: UIImage?
    @Published private(set) var screenshot: UIImage?
    private var syslogTimer: Timer?
    private var syslogBusy = false
    private var liveScreenTimer: Timer?
    private var liveScreenBusy = false
    @Published private(set) var lastMessage = ""
    @Published private(set) var deviceUDID = ""
    @Published var appleID = ""
    @Published var applePassword = ""
    @Published private(set) var appleSignedIn = false
    @Published private(set) var appleSummary = ""
    @Published var showTwoFactor = false
    @Published var twoFactorCode = ""
    @Published private(set) var twoFactorMessage = "请输入 Apple 发送的 6 位验证码"
    @Published private(set) var twoFactorCanRequestSMS = false
    private var twoFactorNumberID: UInt32 = 0
    @Published var configURL: URL?
    @Published private(set) var localDevVPNOpening = false
    var onLog: ((String) -> Void)?
    private var pendingAutoConnect = false
    private var autoConnectRetries = 0

    nonisolated static let deviceIP = "10.7.0.1"

    private var statusTimer: Timer?

    private func log(_ message: String) {
        onLog?("电脑模式：\(message)")
    }

    private func takeString(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { ib_device_free_string(pointer) }
        return String(cString: pointer)
    }

    var loopbackText: String {
        switch loopbackState {
        case 1: return "运行中（\(Self.deviceIP) 已回环）"
        case 2: return "端口 51820 被其他 App 占用"
        default: return "未启动"
        }
    }

    var localDevVPNInstalled: Bool {
        guard let url = URL(string: "localdevvpn://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    func startLocalDevVPN() {
        guard let url = URL(string: "localdevvpn://enable?scheme=ibridge") else { return }
        localDevVPNOpening = true
        pendingAutoConnect = true
        autoConnectRetries = 1
        lastMessage = "正在打开 LocalDevVPN…"
        log("正在打开 LocalDevVPN")
        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            Task { @MainActor in
                guard let self else { return }
                self.localDevVPNOpening = false
                if !opened {
                    self.pendingAutoConnect = false
                    self.lastMessage = "无法打开 LocalDevVPN，请确认已安装。"
                    self.log("无法打开 LocalDevVPN")
                }
            }
        }
    }

    func handleLocalDevVPNReturn() {
        log("已从 LocalDevVPN 返回")
        guard pendingAutoConnect else { return }
        lastMessage = "LocalDevVPN 已连接，正在自动连接设备…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            Task { @MainActor in
                guard let self, self.pendingAutoConnect, !self.deviceConnected else { return }
                self.connect()
            }
        }
    }

    func refreshLoopbackStatus() {
        var seen: Int64 = -1
        let state = ib_loopback_status(&seen)
        loopbackState = state
        loopbackSeenMS = seen
    }

    func startLoopback() {
        ib_loopback_start()
        refreshLoopbackStatus()
        log("已启动回环服务")
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
            Task { @MainActor in
                DeviceControl.shared.refreshLoopbackStatus()
            }
        }
    }

    func stopLoopback() {
        statusTimer?.invalidate()
        statusTimer = nil
        ib_loopback_stop()
        refreshLoopbackStatus()
        log("已停止回环服务")
    }

    func prepareConfig() {
        guard let raw = ib_loopback_config() else {
            lastMessage = "无法生成 Loopback.conf"
            return
        }
        let text = takeString(raw) ?? ""
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Loopback.conf")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            configURL = url
            log("已生成 Loopback.conf")
        } catch {
            lastMessage = "写入 Loopback.conf 失败：\(error.localizedDescription)"
        }
    }

    func connect() {
        guard !busy else { return }
        guard let pairingData = OnDevicePairing.shared.savedPairingData() else {
            lastMessage = "没有找到配对文件，请先完成设备端自配对。"
            return
        }
        busy = true
        lastMessage = "正在连接设备…"
        log("正在连接 \(Self.deviceIP)")
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = pairingData.withUnsafeBytes { buffer -> Int32 in
                let base = buffer.bindMemory(to: UInt8.self).baseAddress
                return ib_device_connect(base, pairingData.count, Self.deviceIP, "iBridge", &failure)
            }
            let errorText = status == 0 ? nil : Self.errorText(failure)
            ib_device_free_string(failure)
            Task { @MainActor in
                DeviceControl.shared.finishConnect(status: status, error: errorText)
            }
        }
    }

    nonisolated private static func errorText(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { ib_device_free_string(pointer) }
        return String(cString: pointer)
    }

    private func finishConnect(status: Int32, error: String?) {
        busy = false
        if status == 0 {
            pendingAutoConnect = false
            autoConnectRetries = 0
            deviceConnected = true
            lastMessage = "设备已连接"
            log("设备已连接")
            refreshInfo()
        } else if pendingAutoConnect && autoConnectRetries > 0 {
            autoConnectRetries -= 1
            lastMessage = "LocalDevVPN 可能还没完全就绪，正在重试…"
            log("连接失败，1.5 秒后重试")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                Task { @MainActor in
                    guard let self, self.pendingAutoConnect, !self.deviceConnected else { return }
                    self.connect()
                }
            }
        } else {
            pendingAutoConnect = false
            deviceConnected = false
            lastMessage = error ?? "连接失败"
            log("连接失败：\(error ?? "未知")")
        }
    }

    func disconnect() {
        stopSyslogStream()
        stopLiveScreen()
        ib_device_display_stop()
        displayStreaming = false
        displayStatus = ""
        ib_device_debug_disconnect()
        ib_device_disconnect()
        deviceConnected = false
        infoText = "未连接"
        appsText = ""
        screenshot = nil
        diagnosticsText = ""
        appIcon = nil
        lastMessage = "已断开设备"
        log("已断开设备")
    }

    func refreshInfo() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_info(&json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishInfo(status: status, json: jsonText, error: errorText)
            }
        }
    }

    nonisolated private static func takeText(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { ib_device_free_string(pointer) }
        return String(cString: pointer)
    }

    private func finishInfo(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            lastMessage = error ?? "读取设备信息失败"
            log(lastMessage)
            return
        }
        let name = dict["DeviceName"] as? String ?? "-"
        let model = dict["ProductType"] as? String ?? "-"
        let version = dict["ProductVersion"] as? String ?? "-"
        let build = dict["BuildVersion"] as? String ?? "-"
        let serial = dict["SerialNumber"] as? String ?? "-"
        let udid = dict["UniqueDeviceID"] as? String ?? "-"
        deviceUDID = udid == "-" ? "" : udid
        let arch = dict["CPUArchitecture"] as? String ?? "-"
        infoText = """
        名称：\(name)
        机型：\(model)
        系统：iOS \(version)（\(build)）
        序列号：\(serial)
        UDID：\(udid)
        架构：\(arch)
        """
        lastMessage = "设备信息已更新"
        log("已读取设备信息")
    }

    func listApps() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_list_apps(&json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishApps(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishApps(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            lastMessage = error ?? "读取应用列表失败"
            log(lastMessage)
            return
        }
        let lines = list.prefix(80).map { item -> String in
            let name = item["name"] as? String ?? "-"
            let bundle = item["bundle_id"] as? String ?? "-"
            let version = item["version"] as? String ?? ""
            return version.isEmpty ? "\(name)  [\(bundle)]" : "\(name) \(version)  [\(bundle)]"
        }
        appsText = "共 \(list.count) 个用户应用" + (list.count > 80 ? "（显示前 80 个）" : "") + "\n" + lines.joined(separator: "\n")
        lastMessage = "已读取应用列表"
        log("已读取 \(list.count) 个应用")
    }

    func takeScreenshot() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var bytes: UnsafeMutablePointer<UInt8>?
            var length = 0
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_screenshot(&bytes, &length, &failure)
            var imageData: Data?
            if status == 0, let bytes, length > 0 {
                imageData = Data(bytes: bytes, count: length)
            }
            ib_device_free_bytes(bytes, length)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishScreenshot(status: status, data: imageData, error: errorText)
            }
        }
    }

    private func finishScreenshot(status: Int32, data: Data?, error: String?) {
        busy = false
        guard status == 0, let data, let image = UIImage(data: data) else {
            lastMessage = error ?? "截图失败"
            log(lastMessage)
            return
        }
        screenshot = image
        lastMessage = "截图成功（\(data.count) 字节）"
        log("截图成功")
    }

    func launchApp() {
        guard deviceConnected, !busy else { return }
        let bundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty else {
            lastMessage = "请先填写应用 Bundle ID"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = bundle.withCString { ib_device_launch_app($0, &json, &failure) }
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "启动应用", detail: jsonText, error: errorText)
            }
        }
    }

    func uninstallApp() {
        guard deviceConnected, !busy else { return }
        let bundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty else {
            lastMessage = "请先填写应用 Bundle ID"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = bundle.withCString { ib_device_uninstall_app($0, &failure) }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "卸载应用", detail: nil, error: errorText)
            }
        }
    }

    func listDir() {
        guard deviceConnected, !busy else { return }
        let path = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = path.withCString { ib_device_list_dir($0, &json, &failure) }
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishListDir(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishListDir(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            lastMessage = error ?? "读取目录失败"
            log(lastMessage)
            return
        }
        let lines = list.map { item -> String in
            let name = item["name"] as? String ?? "-"
            let type = item["type"] as? String ?? ""
            let size = item["size"] as? String ?? ""
            let kind = type.contains("DIR") ? "[目录]" : "[文件]"
            return "\(kind) \(name)  \(size)"
        }
        filesText = lines.isEmpty ? "目录为空" : lines.joined(separator: "\n")
        lastMessage = "已读取目录（\(list.count) 项）"
        log(lastMessage)
    }

    func readFile() {
        guard deviceConnected, !busy else { return }
        let path = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var bytes: UnsafeMutablePointer<UInt8>?
            var length = 0
            var failure: UnsafeMutablePointer<CChar>?
            let status = path.withCString { ib_device_read_file($0, &bytes, &length, &failure) }
            var data: Data?
            if status == 0, let bytes, length > 0 {
                data = Data(bytes: bytes, count: length)
            }
            ib_device_free_bytes(bytes, length)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishReadFile(status: status, data: data, error: errorText)
            }
        }
    }

    private func finishReadFile(status: Int32, data: Data?, error: String?) {
        busy = false
        guard status == 0, let data else {
            lastMessage = error ?? "读取文件失败"
            log(lastMessage)
            return
        }
        if let text = String(data: data, encoding: .utf8) {
            filePreview = String(text.prefix(4000))
        } else {
            filePreview = "二进制文件，共 \(data.count) 字节\n" + data.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
        }
        lastMessage = "已读取文件（\(data.count) 字节）"
        log(lastMessage)
    }

    func readSyslog() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_syslog(80, 1500, &json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSyslog(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishSyslog(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            lastMessage = error ?? "读取系统日志失败"
            log(lastMessage)
            return
        }
        syslogText = list.isEmpty ? "本次没有捕获到新日志" : list.joined(separator: "\n")
        lastMessage = "已读取 \(list.count) 条系统日志"
        log(lastMessage)
    }

    func installIPA(from url: URL) {
        guard deviceConnected, !busy else { return }
        busy = true
        installProgress = 0
        lastMessage = "正在准备 IPA…"
        log("开始安装 IPA：\(url.lastPathComponent)")
        DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ibridge-install-\(UUID().uuidString).ipa")
            var failure: UnsafeMutablePointer<CChar>?
            var status: Int32 = 1
            var errorText: String?
            do {
                try FileManager.default.copyItem(at: url, to: temp)
                status = temp.path.withCString { ib_device_install_ipa_progress($0, ibInstallProgressCallback, nil, &failure) }
                try? FileManager.default.removeItem(at: temp)
                if status != 0 {
                    errorText = Self.errorText(failure)
                    ib_device_free_string(failure)
                }
            } catch {
                errorText = error.localizedDescription
            }
            let finalError = errorText
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "安装 IPA", detail: nil, error: finalError)
            }
        }
    }

    func updateInstallProgress(_ percent: Int) {
        guard busy else { return }
        installProgress = max(0, min(100, percent))
        lastMessage = "正在安装 IPA… \(installProgress ?? 0)%"
    }

    func jitLaunchApp() {
        guard deviceConnected, !busy else { return }
        let bundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty else {
            lastMessage = "请先填写应用 Bundle ID"
            return
        }
        busy = true
        lastMessage = "正在启动应用并启用 JIT…"
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = bundle.withCString { ib_device_jit_launch($0, &json, &failure) }
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishDebug(status: status, label: "启动应用并启用 JIT", detail: jsonText, error: errorText)
            }
        }
    }

    private func finishSimple(status: Int32, label: String, detail: String?, error: String?) {
        busy = false
        installProgress = nil
        if status == 0 {
            lastMessage = detail.map { "\(label)成功：\($0)" } ?? "\(label)成功"
            log(lastMessage)
        } else {
            lastMessage = error ?? "\(label)失败"
            log(lastMessage)
        }
    }

    private var signingStorageDir: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("iBridge/signing", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    nonisolated private static func takeAppleText(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { ib_apple_free_string(pointer) }
        return String(cString: pointer)
    }

    func signInAppleID() {
        guard !busy else { return }
        let id = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = applePassword
        guard !id.isEmpty, !password.isEmpty else {
            lastMessage = "请填写 Apple ID 和密码"
            return
        }
        busy = true
        lastMessage = "正在登录 Apple ID…"
        log("正在登录 Apple ID")
        let storage = signingStorageDir
        DispatchQueue.global(qos: .userInitiated).async {
            var summary: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = id.withCString { idPtr in
                password.withCString { pwPtr in
                    storage.withCString { dirPtr in
                        ib_apple_signin(idPtr, pwPtr, dirPtr, ibTwoFactorCallback, nil, &summary, &failure)
                    }
                }
            }
            let summaryText = Self.takeAppleText(summary)
            let errorText = Self.takeAppleText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishAppleSignIn(status: status, summary: summaryText, error: errorText)
            }
        }
    }

    private func finishAppleSignIn(status: Int32, summary: String?, error: String?) {
        busy = false
        if status == 0 {
            appleSignedIn = true
            appleSummary = summary ?? "已登录"
            applePassword = ""
            lastMessage = "Apple ID 登录成功：\(appleSummary)"
            log(lastMessage)
        } else {
            appleSignedIn = false
            appleSummary = ""
            lastMessage = error ?? "Apple ID 登录失败"
            log(lastMessage)
        }
    }

    func signOutAppleID() {
        ib_apple_signout()
        appleSignedIn = false
        appleSummary = ""
        lastMessage = "已退出 Apple ID"
        log(lastMessage)
    }

    func presentTwoFactor(requestJSON: String) {
        let data = requestJSON.data(using: .utf8)
        let dict = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let method = dict?["method"] as? String ?? "device"
        let numbers = dict?["numbers"] as? [[String: Any]] ?? []
        twoFactorNumberID = (numbers.first?["id"] as? NSNumber)?.uint32Value ?? 0
        twoFactorCanRequestSMS = (method == "sms" || method == "choose") && twoFactorNumberID != 0
        twoFactorMessage = method == "sms" || method == "choose"
            ? "请输入验证码，或点「发送短信验证码」"
            : "请输入 Apple 发送到设备的 6 位验证码"
        twoFactorCode = ""
        showTwoFactor = true
    }

    func submitTwoFactor() {
        let code = twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        showTwoFactor = false
        twoFactorCode = ""
        TwoFactorBridge.shared.submit("{\"action\":\"code\",\"code\":\"\(code)\"}")
        lastMessage = "已提交双重认证验证码"
    }

    func requestSMSCode() {
        guard twoFactorNumberID != 0 else { return }
        showTwoFactor = false
        TwoFactorBridge.shared.submit("{\"action\":\"sms\",\"id\":\(twoFactorNumberID)}")
        lastMessage = "已请求发送短信验证码"
    }

    func cancelTwoFactor() {
        showTwoFactor = false
        TwoFactorBridge.shared.submit(nil)
        lastMessage = "已取消双重认证"
    }

    func signAndInstallIPA(from url: URL) {
        guard deviceConnected, !busy else { return }
        guard appleSignedIn else {
            lastMessage = "请先登录 Apple ID"
            return
        }
        guard !deviceUDID.isEmpty else {
            lastMessage = "请先刷新设备信息以获取 UDID"
            return
        }
        busy = true
        lastMessage = "正在签名并安装 IPA…"
        log("开始签名并安装：\(url.lastPathComponent)")
        let udid = deviceUDID
        DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ibridge-sign-\(UUID().uuidString).ipa")
            var failure: UnsafeMutablePointer<CChar>?
            var status: Int32 = 1
            var errorText: String?
            do {
                try FileManager.default.copyItem(at: url, to: temp)
                status = temp.path.withCString { ipaPtr in
                    udid.withCString { udidPtr in
                        ib_apple_sign_and_install_ipa(ipaPtr, udidPtr, &failure)
                    }
                }
                try? FileManager.default.removeItem(at: temp)
                if status != 0 {
                    errorText = Self.takeAppleText(failure)
                }
            } catch {
                errorText = error.localizedDescription
            }
            let finalError = errorText
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "签名并安装 IPA", detail: nil, error: finalError)
            }
        }
    }

    func tapScreen() {
        guard deviceConnected, !busy else { return }
        guard let x = Int32(tapX.trimmingCharacters(in: .whitespaces)), let y = Int32(tapY.trimmingCharacters(in: .whitespaces)) else {
            lastMessage = "请输入有效坐标"
            return
        }
        busy = true
        let screen = UIScreen.main.nativeBounds.size
        let nx = Int32(max(0, min(65535, Int((Double(x) / Double(screen.width) * 65535.0).rounded()))))
        let ny = Int32(max(0, min(65535, Int((Double(y) / Double(screen.height) * 65535.0).rounded()))))
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_tap(nx, ny, &failure)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "点击 (\(x),\(y))", detail: nil, error: errorText)
            }
        }
    }

    func swipeScreen() {
        guard deviceConnected, !busy else { return }
        guard let x1 = Int32(tapX.trimmingCharacters(in: .whitespaces)),
              let y1 = Int32(tapY.trimmingCharacters(in: .whitespaces)),
              let x2 = Int32(swipeEndX.trimmingCharacters(in: .whitespaces)),
              let y2 = Int32(swipeEndY.trimmingCharacters(in: .whitespaces)) else {
            lastMessage = "请输入有效坐标"
            return
        }
        busy = true
        let screen = UIScreen.main.nativeBounds.size
        func normX(_ value: Int32) -> Int32 {
            Int32(max(0, min(65535, Int((Double(value) / Double(screen.width) * 65535.0).rounded()))))
        }
        func normY(_ value: Int32) -> Int32 {
            Int32(max(0, min(65535, Int((Double(value) / Double(screen.height) * 65535.0).rounded()))))
        }
        let nx1 = normX(x1), ny1 = normY(y1), nx2 = normX(x2), ny2 = normY(y2)
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_swipe(nx1, ny1, nx2, ny2, 20, 12, &failure)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "滑动", detail: nil, error: errorText)
            }
        }
    }

    func typeText() {
        guard deviceConnected, !busy else { return }
        let text = inputText
        guard !text.isEmpty else {
            lastMessage = "请输入要发送的文本"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = text.withCString { ib_device_type_text($0, &failure) }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "输入文本", detail: nil, error: errorText)
            }
        }
    }

    func readClipboard() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_clipboard_get(&json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishClipboard(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishClipboard(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            lastMessage = error ?? "读取剪贴板失败"
            log(lastMessage)
            return
        }
        clipboardText = dict["text"] as? String ?? ""
        lastMessage = "已读取设备剪贴板"
        log(lastMessage)
    }

    func writeClipboard() {
        guard deviceConnected, !busy else { return }
        let text = clipboardText
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = text.withCString { ib_device_clipboard_set($0, &failure) }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "写入剪贴板", detail: nil, error: errorText)
            }
        }
    }

    func rotateDevice(_ direction: String) {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = direction.withCString { ib_device_rotate($0, &json, &failure) }
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "旋转屏幕", detail: jsonText, error: errorText)
            }
        }
    }

    func listProcesses() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_processes(&json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishProcesses(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishProcesses(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            lastMessage = error ?? "读取进程列表失败"
            log(lastMessage)
            return
        }
        let lines = list.prefix(120).map { item -> String in
            let pid = (item["pid"] as? NSNumber)?.intValue ?? 0
            let path = item["path"] as? String ?? ""
            return "\(pid)  \(path)"
        }
        processesText = "共 \(list.count) 个进程" + (list.count > 120 ? "（显示前 120 个）" : "") + "\n" + lines.joined(separator: "\n")
        lastMessage = "已读取 \(list.count) 个进程"
        log(lastMessage)
    }

    func killProcess() {
        guard deviceConnected, !busy else { return }
        guard let pid = Int32(processPID.trimmingCharacters(in: .whitespaces)) else {
            lastMessage = "请输入有效 PID"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_kill_process(pid, &failure)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "结束进程 \(pid)", detail: nil, error: errorText)
            }
        }
    }

    func uploadFile(from url: URL) {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在上传文件…"
        log("上传文件：\(url.lastPathComponent)")
        let directory = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = url.lastPathComponent
        let clean = directory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let target = clean.isEmpty ? "/\(name)" : "/\(clean)/\(name)"
        DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var failure: UnsafeMutablePointer<CChar>?
            var status: Int32 = 1
            var errorText: String?
            do {
                let data = try Data(contentsOf: url)
                status = data.withUnsafeBytes { raw -> Int32 in
                    let base = raw.bindMemory(to: UInt8.self).baseAddress
                    return target.withCString { pathPtr in
                        ib_device_write_file(pathPtr, base, data.count, &failure)
                    }
                }
                if status != 0 {
                    errorText = Self.errorText(failure)
                }
            } catch {
                errorText = error.localizedDescription
            }
            let finalError = errorText
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "上传文件到 \(target)", detail: nil, error: finalError)
            }
        }
    }

    func setLocation() {
        guard deviceConnected, !busy else { return }
        guard let lat = Double(latitude.trimmingCharacters(in: .whitespaces)),
              let lon = Double(longitude.trimmingCharacters(in: .whitespaces)) else {
            lastMessage = "请输入有效经纬度"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_set_location(lat, lon, &failure)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "设置模拟定位", detail: "\(lat),\(lon)", error: errorText)
            }
        }
    }

    func clearLocation() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_clear_location(&failure)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "清除模拟定位", detail: nil, error: errorText)
            }
        }
    }

    func captureSysdiagnose() {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在采集系统诊断，可能需要几分钟…"
        log("开始采集系统诊断")
        DispatchQueue.global(qos: .userInitiated).async {
            var bytes: UnsafeMutablePointer<UInt8>?
            var length = 0
            var name: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_sysdiagnose(&bytes, &length, &name, &failure)
            var data: Data?
            if status == 0, let bytes, length > 0 {
                data = Data(bytes: bytes, count: length)
            }
            ib_device_free_bytes(bytes, length)
            let filename = Self.takeText(name)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSysdiagnose(status: status, data: data, filename: filename, error: errorText)
            }
        }
    }

    private func finishSysdiagnose(status: Int32, data: Data?, filename: String?, error: String?) {
        busy = false
        guard status == 0, let data else {
            lastMessage = error ?? "采集系统诊断失败"
            log(lastMessage)
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename ?? "sysdiagnose.tar.gz")
        do {
            try data.write(to: url, options: [.atomic])
            sysdiagnoseURL = url
            lastMessage = "系统诊断已保存（\(data.count) 字节）"
            log(lastMessage)
        } catch {
            lastMessage = "保存系统诊断失败：\(error.localizedDescription)"
            log(lastMessage)
        }
    }

    private var backupRoot: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("iBridge/backups", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    func backupDevice() {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在备份设备，可能需要较长时间…"
        log("开始备份设备")
        let root = backupRoot
        let udid = deviceUDID
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = root.withCString { rootPtr in
                udid.withCString { udidPtr in
                    ib_device_backup(rootPtr, udidPtr, &failure)
                }
            }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishBackup(status: status, label: "备份设备", error: errorText)
            }
        }
    }

    func restoreDevice() {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在从备份恢复，可能需要较长时间…"
        log("开始从备份恢复")
        let root = backupRoot
        let udid = deviceUDID
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = root.withCString { rootPtr in
                udid.withCString { udidPtr in
                    ib_device_restore(rootPtr, udidPtr, &failure)
                }
            }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishBackup(status: status, label: "恢复备份", error: errorText)
            }
        }
    }

    private func finishBackup(status: Int32, label: String, error: String?) {
        busy = false
        if status == 0 {
            backupInfo = "\(label)完成：\(backupRoot)"
            lastMessage = "\(label)完成"
            log(lastMessage)
        } else {
            lastMessage = error ?? "\(label)失败"
            log(lastMessage)
        }
    }

    func pressButton(_ name: String) {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = name.withCString { ib_device_button($0, &failure) }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "按键 \(name)", detail: nil, error: errorText)
            }
        }
    }

    func deletePath() {
        guard deviceConnected, !busy else { return }
        let path = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = path.withCString { ib_device_delete_path($0, &failure) }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "删除 \(path)", detail: nil, error: errorText)
            }
        }
    }

    func makeDirectory() {
        guard deviceConnected, !busy else { return }
        let path = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = path.withCString { ib_device_mkdir($0, &failure) }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "创建目录 \(path)", detail: nil, error: errorText)
            }
        }
    }

    func renamePath() {
        guard deviceConnected, !busy else { return }
        let source = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = renameTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            lastMessage = "请填写新路径"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = source.withCString { sourcePtr in
                target.withCString { targetPtr in
                    ib_device_rename(sourcePtr, targetPtr, &failure)
                }
            }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "重命名", detail: nil, error: errorText)
            }
        }
    }

    func queryDeveloperMode() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_developer_mode_status(&json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishDDI(status: status, label: "开发者模式", detail: jsonText, error: errorText)
            }
        }
    }

    func lookupDeveloperImage() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_lookup_developer_image(&json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishDDI(status: status, label: "查询开发者镜像", detail: jsonText, error: errorText)
            }
        }
    }

    func selectDDI(kind: String, from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            if kind == "image" {
                ddiImageData = data
                ddiImageInfo = "\(url.lastPathComponent)（\(data.count) 字节）"
            } else {
                ddiSignatureData = data
                ddiSignatureInfo = "\(url.lastPathComponent)（\(data.count) 字节）"
            }
            lastMessage = "已选择 \(url.lastPathComponent)"
        } catch {
            lastMessage = "读取文件失败：\(error.localizedDescription)"
        }
    }

    func mountDeveloperImage() {
        guard deviceConnected, !busy else { return }
        guard let image = ddiImageData, let signature = ddiSignatureData else {
            lastMessage = "请先选择 DeveloperDiskImage.dmg 和对应签名文件"
            return
        }
        busy = true
        lastMessage = "正在上传并挂载开发者镜像…"
        log("开始挂载开发者镜像")
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = image.withUnsafeBytes { imageRaw -> Int32 in
                signature.withUnsafeBytes { sigRaw -> Int32 in
                    let imageBase = imageRaw.bindMemory(to: UInt8.self).baseAddress
                    let sigBase = sigRaw.bindMemory(to: UInt8.self).baseAddress
                    return ib_device_mount_developer_image(imageBase, image.count, sigBase, signature.count, &failure)
                }
            }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishDDI(status: status, label: "挂载开发者镜像", detail: nil, error: errorText)
            }
        }
    }

    func unmountDeveloperImage() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_unmount_developer_image(&failure)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishDDI(status: status, label: "卸载开发者镜像", detail: nil, error: errorText)
            }
        }
    }

    private func finishDDI(status: Int32, label: String, detail: String?, error: String?) {
        busy = false
        if status == 0 {
            ddiStatus = detail.map { "\(label)成功：\($0)" } ?? "\(label)成功"
            lastMessage = ddiStatus
        } else {
            ddiStatus = error ?? "\(label)失败"
            lastMessage = ddiStatus
        }
        log(lastMessage)
    }

    func loadDiagnostics(_ kind: String) {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = kind.withCString { ib_device_diagnostics($0, &json, &failure) }
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishDiagnostics(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishDiagnostics(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json else {
            lastMessage = error ?? "读取诊断信息失败"
            log(lastMessage)
            return
        }
        if let data = json.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data),
           let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: pretty, encoding: .utf8) {
            diagnosticsText = text
        } else {
            diagnosticsText = json
        }
        lastMessage = "诊断信息已更新"
        log(lastMessage)
    }

    func loadAppIcon() {
        guard deviceConnected, !busy else { return }
        let bundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty else {
            lastMessage = "请先填写应用 Bundle ID"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var bytes: UnsafeMutablePointer<UInt8>?
            var length = 0
            var failure: UnsafeMutablePointer<CChar>?
            let status = bundle.withCString { ib_device_app_icon($0, &bytes, &length, &failure) }
            var data: Data?
            if status == 0, let bytes, length > 0 {
                data = Data(bytes: bytes, count: length)
            }
            ib_device_free_bytes(bytes, length)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishAppIcon(status: status, data: data, error: errorText)
            }
        }
    }

    private func finishAppIcon(status: Int32, data: Data?, error: String?) {
        busy = false
        guard status == 0, let data, let image = UIImage(data: data) else {
            lastMessage = error ?? "获取应用图标失败"
            log(lastMessage)
            return
        }
        appIcon = image
        lastMessage = "已获取应用图标（\(data.count) 字节）"
        log(lastMessage)
    }

    func toggleSyslogStream() {
        if syslogStreaming {
            stopSyslogStream()
            return
        }
        guard deviceConnected else { return }
        syslogStreaming = true
        syslogText = ""
        syslogTimer?.invalidate()
        syslogTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            Task { @MainActor in
                DeviceControl.shared.pollSyslog()
            }
        }
        pollSyslog()
        log("已开启实时日志")
    }

    func stopSyslogStream() {
        syslogTimer?.invalidate()
        syslogTimer = nil
        if syslogStreaming {
            syslogStreaming = false
            log("已停止实时日志")
        }
    }

    private func pollSyslog() {
        guard deviceConnected, syslogStreaming, !syslogBusy else { return }
        syslogBusy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_syslog(60, 1200, &json, &failure)
            let jsonText = Self.takeText(json)
            ib_device_free_string(failure)
            Task { @MainActor in
                DeviceControl.shared.appendSyslogChunk(status: status, json: jsonText)
            }
        }
    }

    private func appendSyslogChunk(status: Int32, json: String?) {
        syslogBusy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [String], !list.isEmpty else {
            return
        }
        let existing = syslogText.isEmpty ? [] : syslogText.components(separatedBy: "\n")
        let combined = existing + list
        syslogText = combined.suffix(300).joined(separator: "\n")
    }

    func toggleLiveScreen() {
        if liveScreen {
            stopLiveScreen()
            return
        }
        guard deviceConnected, !displayStreaming else { return }
        liveScreen = true
        liveScreenTimer?.invalidate()
        liveScreenTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            Task { @MainActor in
                DeviceControl.shared.pollScreenshot()
            }
        }
        pollScreenshot()
        log("已开启实时画面")
    }

    func stopLiveScreen() {
        liveScreenTimer?.invalidate()
        liveScreenTimer = nil
        if liveScreen {
            liveScreen = false
            log("已停止实时画面")
        }
    }

    private func pollScreenshot() {
        guard deviceConnected, liveScreen, !liveScreenBusy else { return }
        liveScreenBusy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var bytes: UnsafeMutablePointer<UInt8>?
            var length = 0
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_screenshot(&bytes, &length, &failure)
            var data: Data?
            if status == 0, let bytes, length > 0 {
                data = Data(bytes: bytes, count: length)
            }
            ib_device_free_bytes(bytes, length)
            ib_device_free_string(failure)
            Task { @MainActor in
                DeviceControl.shared.finishLiveScreenshot(data: data)
            }
        }
    }

    private func finishLiveScreenshot(data: Data?) {
        liveScreenBusy = false
        if let data, let image = UIImage(data: data) {
            screenshot = image
        }
    }

    func toggleDisplayStream() {
        if displayStreaming {
            stopDisplayStream()
            return
        }
        guard deviceConnected, !busy else { return }
        if liveScreen {
            stopLiveScreen()
        }
        busy = true
        displayStreaming = true
        displayFrames = 0
        displayStatus = "正在协商屏幕流…"
        log("开始屏幕镜像")
        DisplayStreamBridge.shared.reset()
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_display_start(ibDisplayFrameCallback, nil, 1, &json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishDisplayStream(status: status, json: jsonText, error: errorText)
            }
        }
    }

    func stopDisplayStream() {
        guard displayStreaming else { return }
        ib_device_display_stop()
        displayStatus = "正在停止屏幕镜像…"
    }

    func finishDisplayFrame(_ image: UIImage) {
        screenshot = image
        displayFrames += 1
        displayStatus = "屏幕镜像中，已接收 \(displayFrames) 帧"
    }

    private func finishDisplayStream(status: Int32, json: String?, error: String?) {
        busy = false
        displayStreaming = false
        if status == 0 {
            displayStatus = "屏幕镜像已结束" + (json.map { "：\($0)" } ?? "")
            lastMessage = "屏幕镜像已结束"
        } else {
            displayStatus = error ?? "屏幕镜像失败"
            lastMessage = displayStatus
        }
        log(lastMessage)
        DisplayStreamBridge.shared.reset()
    }

    func debugConnect() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_debug_connect(&failure)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishDebug(status: status, label: "连接调试器", detail: nil, error: errorText)
            }
        }
    }

    func debugSend() {
        guard deviceConnected, !busy else { return }
        let command = debugCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else {
            lastMessage = "请输入调试命令"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var response: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = command.withCString { ib_device_debug_send($0, &response, &failure) }
            let responseText = Self.takeText(response)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishDebug(status: status, label: "发送调试命令", detail: responseText, error: errorText)
            }
        }
    }

    func debugDisconnect() {
        ib_device_debug_disconnect()
        debugResponse = ""
        lastMessage = "已断开调试器"
        log(lastMessage)
    }

    func jitAttach() {
        guard deviceConnected, !busy else { return }
        guard let pid = Int32(processPID.trimmingCharacters(in: .whitespaces)) else {
            lastMessage = "请先填写要附加的 PID"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var response: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_jit_attach(pid, &response, &failure)
            let responseText = Self.takeText(response)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishDebug(status: status, label: "附加调试器 PID \(pid)", detail: responseText, error: errorText)
            }
        }
    }

    private func finishDebug(status: Int32, label: String, detail: String?, error: String?) {
        busy = false
        if status == 0 {
            debugResponse = detail ?? ""
            lastMessage = detail?.isEmpty == false ? "\(label)成功：\(detail!)" : "\(label)成功"
        } else {
            debugResponse = error ?? ""
            lastMessage = error ?? "\(label)失败"
        }
        log(lastMessage)
    }

    func loadCrashLogs() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_crash_list(&json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishCrashList(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishCrashList(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            lastMessage = error ?? "读取崩溃日志列表失败"
            log(lastMessage)
            return
        }
        let lines = list.map { item -> String in
            let name = item["name"] as? String ?? "-"
            let type = item["type"] as? String ?? ""
            let size = item["size"] as? String ?? ""
            let kind = type.contains("DIR") ? "[目录]" : "[文件]"
            return "\(kind) \(name)  \(size)"
        }
        crashListText = lines.isEmpty ? "没有崩溃日志" : lines.joined(separator: "\n")
        if crashName.trimmingCharacters(in: .whitespaces).isEmpty,
           let first = list.first(where: { (($0["type"] as? String) ?? "").contains("DIR") == false })?["name"] as? String {
            crashName = first
        }
        lastMessage = "已读取崩溃日志列表（\(list.count) 项）"
        log(lastMessage)
    }

    func readCrashLog() {
        guard deviceConnected, !busy else { return }
        let name = crashName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            lastMessage = "请先填写崩溃日志文件名"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var bytes: UnsafeMutablePointer<UInt8>?
            var length = 0
            var failure: UnsafeMutablePointer<CChar>?
            let status = name.withCString { ib_device_crash_read($0, &bytes, &length, &failure) }
            var data: Data?
            if status == 0, let bytes, length > 0 {
                data = Data(bytes: bytes, count: length)
            }
            ib_device_free_bytes(bytes, length)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishCrashRead(status: status, data: data, error: errorText)
            }
        }
    }

    private func finishCrashRead(status: Int32, data: Data?, error: String?) {
        busy = false
        guard status == 0, let data else {
            lastMessage = error ?? "读取崩溃日志失败"
            log(lastMessage)
            return
        }
        if let text = String(data: data, encoding: .utf8) {
            crashLogText = String(text.prefix(8000))
        } else {
            crashLogText = "二进制内容，共 \(data.count) 字节\n" + data.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
        }
        lastMessage = "已读取崩溃日志（\(data.count) 字节）"
        log(lastMessage)
    }

    func deleteCrashLog() {
        guard deviceConnected, !busy else { return }
        let name = crashName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            lastMessage = "请先填写崩溃日志文件名"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = name.withCString { ib_device_crash_delete($0, &failure) }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "删除崩溃日志", detail: name, error: errorText)
            }
        }
    }

    func loadProfiles() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_profiles_list(&json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishProfiles(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishProfiles(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            lastMessage = error ?? "读取描述文件列表失败"
            log(lastMessage)
            return
        }
        let lines = list.map { item -> String in
            let uuid = item["uuid"] as? String ?? ""
            let name = item["name"] as? String ?? ""
            let size = item["size"] as? Int ?? 0
            let team = item["team"] as? String ?? ""
            return "UUID: \(uuid)\n名称: \(name)\n团队: \(team)  大小: \(size) 字节"
        }
        profilesText = lines.isEmpty ? "没有描述文件" : lines.joined(separator: "\n\n")
        if profileUUID.trimmingCharacters(in: .whitespaces).isEmpty,
           let first = list.first?["uuid"] as? String, !first.isEmpty {
            profileUUID = first
        }
        lastMessage = "已读取描述文件列表（\(list.count) 个）"
        log(lastMessage)
    }

    func installProfile(from url: URL) {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在安装描述文件…"
        DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var failure: UnsafeMutablePointer<CChar>?
            var status: Int32 = 1
            var errorText: String?
            do {
                let data = try Data(contentsOf: url)
                guard !data.isEmpty else {
                    throw NSError(domain: "iBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: "描述文件为空"])
                }
                status = data.withUnsafeBytes { raw -> Int32 in
                    let base = raw.bindMemory(to: UInt8.self).baseAddress
                    return ib_device_profile_install(base, data.count, &failure)
                }
                if status != 0 {
                    errorText = Self.errorText(failure)
                }
            } catch {
                errorText = error.localizedDescription
            }
            let finalError = errorText
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "安装描述文件", detail: url.lastPathComponent, error: finalError)
            }
        }
    }

    func removeProfile() {
        guard deviceConnected, !busy else { return }
        let uuid = profileUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uuid.isEmpty else {
            lastMessage = "请先填写描述文件 UUID"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = uuid.withCString { ib_device_profile_remove($0, &failure) }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "移除描述文件", detail: uuid, error: errorText)
            }
        }
    }

    func listContainer() {
        guard deviceConnected, !busy else { return }
        let bundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty else {
            lastMessage = "请先填写应用 Bundle ID"
            return
        }
        let path = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = bundle.withCString { bundlePtr in
                path.withCString { pathPtr in
                    ib_device_container_list(bundlePtr, pathPtr, &json, &failure)
                }
            }
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishContainerList(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishContainerList(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            lastMessage = error ?? "读取容器目录失败"
            log(lastMessage)
            return
        }
        let lines = list.map { item -> String in
            let name = item["name"] as? String ?? "-"
            let type = item["type"] as? String ?? ""
            let size = item["size"] as? String ?? ""
            let kind = type.contains("DIR") ? "[目录]" : "[文件]"
            return "\(kind) \(name)  \(size)"
        }
        containerText = lines.isEmpty ? "目录为空" : lines.joined(separator: "\n")
        lastMessage = "已读取容器目录（\(list.count) 项）"
        log(lastMessage)
    }

    func readContainerFile() {
        guard deviceConnected, !busy else { return }
        let bundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty else {
            lastMessage = "请先填写应用 Bundle ID"
            return
        }
        let path = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, path != "/" else {
            lastMessage = "请先填写容器内文件路径"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var bytes: UnsafeMutablePointer<UInt8>?
            var length = 0
            var failure: UnsafeMutablePointer<CChar>?
            let status = bundle.withCString { bundlePtr in
                path.withCString { pathPtr in
                    ib_device_container_read(bundlePtr, pathPtr, &bytes, &length, &failure)
                }
            }
            var data: Data?
            if status == 0, let bytes, length > 0 {
                data = Data(bytes: bytes, count: length)
            }
            ib_device_free_bytes(bytes, length)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishContainerRead(status: status, data: data, error: errorText)
            }
        }
    }

    private func finishContainerRead(status: Int32, data: Data?, error: String?) {
        busy = false
        guard status == 0, let data else {
            lastMessage = error ?? "读取容器文件失败"
            log(lastMessage)
            return
        }
        if let text = String(data: data, encoding: .utf8) {
            containerPreview = String(text.prefix(4000))
        } else {
            containerPreview = "二进制文件，共 \(data.count) 字节\n" + data.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
        }
        lastMessage = "已读取容器文件（\(data.count) 字节）"
        log(lastMessage)
    }

    func uploadContainerFile(from url: URL) {
        guard deviceConnected, !busy else { return }
        let bundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty else {
            lastMessage = "请先填写应用 Bundle ID"
            return
        }
        busy = true
        let directory = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = url.lastPathComponent
        let clean = directory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let target = clean.isEmpty ? "/\(name)" : "/\(clean)/\(name)"
        DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var failure: UnsafeMutablePointer<CChar>?
            var status: Int32 = 1
            var errorText: String?
            do {
                let data = try Data(contentsOf: url)
                status = data.withUnsafeBytes { raw -> Int32 in
                    let base = raw.bindMemory(to: UInt8.self).baseAddress
                    return bundle.withCString { bundlePtr in
                        target.withCString { pathPtr in
                            ib_device_container_write(bundlePtr, pathPtr, base, data.count, &failure)
                        }
                    }
                }
                if status != 0 {
                    errorText = Self.errorText(failure)
                }
            } catch {
                errorText = error.localizedDescription
            }
            let finalError = errorText
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "写入容器文件 \(target)", detail: nil, error: finalError)
            }
        }
    }

    func deleteContainerPath() {
        guard deviceConnected, !busy else { return }
        let bundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundle.isEmpty else {
            lastMessage = "请先填写应用 Bundle ID"
            return
        }
        let path = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, path != "/" else {
            lastMessage = "请先填写容器内路径"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = bundle.withCString { bundlePtr in
                path.withCString { pathPtr in
                    ib_device_container_delete(bundlePtr, pathPtr, &failure)
                }
            }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "删除容器路径", detail: path, error: errorText)
            }
        }
    }

    func capturePcap() {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在抓包 5 秒…"
        log("开始抓包 5 秒")
        DispatchQueue.global(qos: .userInitiated).async {
            var bytes: UnsafeMutablePointer<UInt8>?
            var length = 0
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_pcap_capture(5000, 2000, &bytes, &length, &failure)
            var data: Data?
            if status == 0, let bytes, length > 0 {
                data = Data(bytes: bytes, count: length)
            }
            ib_device_free_bytes(bytes, length)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishPcap(status: status, data: data, error: errorText)
            }
        }
    }

    private func finishPcap(status: Int32, data: Data?, error: String?) {
        busy = false
        guard status == 0, let data else {
            lastMessage = error ?? "抓包失败"
            log(lastMessage)
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ibridge-capture-\(Int(Date().timeIntervalSince1970)).pcap")
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            lastMessage = "保存 pcap 失败：\(error.localizedDescription)"
            log(lastMessage)
            return
        }
        var packets = 0
        var offset = 24
        while offset + 16 <= data.count {
            let b = [UInt8](data[(offset + 8)..<(offset + 12)])
            let inclLen = (Int(b[0]) << 24) | (Int(b[1]) << 16) | (Int(b[2]) << 8) | Int(b[3])
            guard inclLen >= 0, offset + 16 + inclLen <= data.count else { break }
            packets += 1
            offset += 16 + inclLen
        }
        pcapURL = url
        pcapInfo = "已捕获 \(packets) 个数据包，共 \(data.count) 字节"
        lastMessage = pcapInfo
        log(lastMessage)
    }

    func enterRecovery() {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在请求进入恢复模式…"
        log("正在请求进入恢复模式")
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_enter_recovery(&failure)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishRecovery(status: status, error: errorText)
            }
        }
    }

    private func finishRecovery(status: Int32, error: String?) {
        busy = false
        if status == 0 {
            lastMessage = "已请求进入恢复模式"
            log(lastMessage)
            deviceConnected = false
            infoText = "未连接（恢复模式）"
        } else {
            lastMessage = error ?? "进入恢复模式失败"
            log(lastMessage)
        }
    }

    func monitorNetwork() {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在监控网络 5 秒…"
        log("开始网络监控 5 秒")
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_network_monitor(5000, 300, &json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishNetworkMonitor(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishNetworkMonitor(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            lastMessage = error ?? "网络监控失败"
            log(lastMessage)
            return
        }
        let lines = list.map { item -> String in
            let kind = item["kind"] as? String ?? "unknown"
            switch kind {
            case "interface":
                let name = item["name"] as? String ?? "-"
                let index = item["index"] as? Int ?? 0
                return "[接口] \(name) #\(index)"
            case "connection":
                let pid = item["pid"] as? Int ?? 0
                let local = item["local"] as? String ?? "-"
                let remote = item["remote"] as? String ?? "-"
                let serial = item["serial"] as? Int ?? 0
                return "[连接] pid=\(pid) \(local) -> \(remote) #\(serial)"
            case "update":
                let connection = item["connection"] as? Int ?? 0
                let rxBytes = item["rx_bytes"] as? Int ?? 0
                let rxPackets = item["rx_packets"] as? Int ?? 0
                let txBytes = item["tx_bytes"] as? Int ?? 0
                let txPackets = item["tx_packets"] as? Int ?? 0
                return "[流量] #\(connection) 收 \(rxBytes)B/\(rxPackets)包 发 \(txBytes)B/\(txPackets)包"
            default:
                let type = item["type"] as? Int ?? 0
                return "[其他] 类型 \(type)"
            }
        }
        networkMonitorText = lines.isEmpty ? "未捕获到网络事件" : lines.joined(separator: "\n")
        lastMessage = "已捕获 \(list.count) 条网络事件"
        log(lastMessage)
    }

    func monitorSystem() {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在采样系统进程 5 秒…"
        log("开始系统监控 5 秒")
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_system_monitor(5000, 10, &json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSystemMonitor(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishSystemMonitor(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let last = list.last else {
            lastMessage = error ?? "系统监控失败"
            log(lastMessage)
            return
        }
        var lines: [String] = []
        if let system = last["system_cpu"] as? [String: Any], !system.isEmpty {
            let parts = system.keys.sorted().map { "\($0)=\(system[$0] ?? "")" }
            lines.append("系统 CPU：" + parts.joined(separator: " "))
        }
        if let processes = last["processes"] as? [[String: Any]] {
            for item in processes.prefix(20) {
                let pid = item["pid"] as? Int ?? 0
                let name = item["name"] as? String ?? "-"
                let cpu = (item["cpu"] as? NSNumber)?.doubleValue ?? 0
                let mem = (item["mem"] as? NSNumber)?.doubleValue ?? 0
                lines.append(String(format: "PID %d  %@  CPU %.2f  内存 %.1f MB", pid, name, cpu, mem / 1_048_576.0))
            }
        }
        systemMonitorText = lines.isEmpty ? "未采集到进程数据" : lines.joined(separator: "\n")
        lastMessage = "系统监控完成（\(list.count) 个采样）"
        log(lastMessage)
    }

    func monitorGPU() {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在采样 GPU 5 秒…"
        log("开始 GPU 监控 5 秒")
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_gpu_monitor(5000, 10, &json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishGPUMonitor(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishGPUMonitor(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let last = list.last else {
            lastMessage = error ?? "GPU 监控失败"
            log(lastMessage)
            return
        }
        let fps = (last["fps"] as? NSNumber)?.doubleValue ?? 0
        let alloc = (last["alloc_memory"] as? NSNumber)?.doubleValue ?? 0
        let inUse = (last["in_use_memory"] as? NSNumber)?.doubleValue ?? 0
        let driver = (last["in_use_driver_memory"] as? NSNumber)?.doubleValue ?? 0
        let gpu = last["gpu"] as? String ?? "-"
        let recoveries = last["recovery_count"] as? Int ?? 0
        gpuMonitorText = String(
            format: "GPU：%@\n帧率：%.1f FPS\n已分配显存：%.1f MB\n使用中显存：%.1f MB\n驱动显存：%.1f MB\n恢复次数：%d",
            gpu, fps, alloc / 1_048_576.0, inUse / 1_048_576.0, driver / 1_048_576.0, recoveries
        )
        lastMessage = "GPU 监控完成（\(list.count) 个采样）"
        log(lastMessage)
    }

    func monitorNotifications() {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在监听设备通知 5 秒…"
        log("开始监听设备通知 5 秒")
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_notifications(5000, 100, &json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishNotifications(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishNotifications(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            lastMessage = error ?? "监听设备通知失败"
            log(lastMessage)
            return
        }
        notificationsText = list.isEmpty ? "5 秒内没有收到通知" : list.joined(separator: "\n")
        lastMessage = "收到 \(list.count) 条设备通知"
        log(lastMessage)
    }

    func postNotification() {
        guard deviceConnected, !busy else { return }
        let name = notificationName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            lastMessage = "请填写通知名称"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = name.withCString { ib_device_post_notification($0, &failure) }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "发送设备通知", detail: name, error: errorText)
            }
        }
    }

    func captureOslog() {
        guard deviceConnected, !busy else { return }
        let pid = Int32(oslogPID.trimmingCharacters(in: .whitespaces)) ?? 0
        busy = true
        lastMessage = "正在采集 os_log 5 秒…"
        log("开始采集 os_log 5 秒")
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_oslog(pid, 5000, 200, &json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishOslog(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishOslog(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            lastMessage = error ?? "采集 os_log 失败"
            log(lastMessage)
            return
        }
        oslogText = list.isEmpty ? "未捕获到 os_log" : list.joined(separator: "\n")
        lastMessage = "已采集 \(list.count) 条 os_log"
        log(lastMessage)
    }

    func monitorEnergy() {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在采样能耗…"
        log("开始能耗监控")
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_energy_monitor(&json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishEnergyMonitor(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishEnergyMonitor(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            lastMessage = error ?? "能耗监控失败"
            log(lastMessage)
            return
        }
        let lines = list.prefix(20).map { item -> String in
            let pid = item["pid"] as? Int ?? 0
            let total = (item["total"] as? NSNumber)?.doubleValue ?? 0
            let cpu = (item["cpu"] as? NSNumber)?.doubleValue ?? 0
            let gpu = (item["gpu"] as? NSNumber)?.doubleValue ?? 0
            let net = (item["networking"] as? NSNumber)?.doubleValue ?? 0
            let display = (item["display"] as? NSNumber)?.doubleValue ?? 0
            return String(format: "PID %d  总 %.3f  CPU %.3f  GPU %.3f  网络 %.3f  屏幕 %.3f", pid, total, cpu, gpu, net, display)
        }
        energyMonitorText = lines.isEmpty ? "没有能耗数据" : lines.joined(separator: "\n")
        lastMessage = "能耗采样完成（\(list.count) 个进程）"
        log(lastMessage)
    }

    func loadDVTInfo() {
        guard deviceConnected, !busy else { return }
        busy = true
        lastMessage = "正在读取 DVT 硬件/网络信息…"
        log("读取 DVT 硬件/网络信息")
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_dvt_info(&json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishDVTInfo(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishDVTInfo(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            lastMessage = error ?? "读取 DVT 信息失败"
            log(lastMessage)
            return
        }
        func render(_ title: String, _ value: Any?) -> String {
            guard let sub = value as? [String: Any], !sub.isEmpty else { return "\(title)：无数据" }
            let body = sub.keys.sorted().map { key -> String in
                let v = sub[key] ?? ""
                return "  \(key): \(v)"
            }.joined(separator: "\n")
            return "\(title)：\n\(body)"
        }
        dvtInfoText = render("硬件信息", dict["hardware"]) + "\n\n" + render("网络信息", dict["network"])
        lastMessage = "已读取 DVT 硬件/网络信息"
        log(lastMessage)
    }

    func loadDeviceConfig() {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var json: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_device_config_get(&json, &failure)
            let jsonText = Self.takeText(json)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishDeviceConfig(status: status, json: jsonText, error: errorText)
            }
        }
    }

    private func finishDeviceConfig(status: Int32, json: String?, error: String?) {
        busy = false
        guard status == 0, let json, let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            lastMessage = error ?? "读取设备配置失败"
            log(lastMessage)
            return
        }
        let style = dict["ui_style"] as? String ?? "-"
        let textSize = dict["text_size"] as? String ?? "-"
        let reduceMotion = (dict["reduce_motion"] as? Bool) ?? false
        let showBorders = (dict["show_borders"] as? Bool) ?? false
        let reduceTransparency = (dict["reduce_transparency"] as? Bool) ?? false
        var filterText = "关闭"
        if let filter = dict["color_filter"] as? [String: Any] {
            let enabled = (filter["enabled"] as? Bool) ?? false
            if enabled {
                let name = filter["type"] as? String ?? "-"
                let intensity = (filter["intensity"] as? NSNumber)?.doubleValue
                filterText = "开启 \(name)" + (intensity.map { String(format: " 强度 %.2f", $0) } ?? "")
            }
        }
        deviceConfigText = """
        外观：\(style)
        文字大小：\(textSize)
        减少动态效果：\(reduceMotion ? "开" : "关")
        增强对比度：（需重新读取或手动设置）
        降低透明度：\(reduceTransparency ? "开" : "关")
        布局边框：\(showBorders ? "开" : "关")
        颜色滤镜：\(filterText)
        """
        if textSize != "-" {
            deviceTextSize = textSize
        }
        lastMessage = "已读取设备配置"
        log(lastMessage)
    }

    func setDeviceConfig(_ key: String, _ value: String) {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = key.withCString { keyPtr in
                value.withCString { valuePtr in
                    ib_device_config_set(keyPtr, valuePtr, &failure)
                }
            }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "设置 \(key)", detail: value, error: errorText)
            }
        }
    }

    func loadWallpaper(_ kind: String) {
        guard deviceConnected, !busy else { return }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var bytes: UnsafeMutablePointer<UInt8>?
            var length = 0
            var failure: UnsafeMutablePointer<CChar>?
            let status = kind.withCString { ib_device_wallpaper($0, &bytes, &length, &failure) }
            var data: Data?
            if status == 0, let bytes, length > 0 {
                data = Data(bytes: bytes, count: length)
            }
            ib_device_free_bytes(bytes, length)
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishWallpaper(status: status, data: data, error: errorText)
            }
        }
    }

    private func finishWallpaper(status: Int32, data: Data?, error: String?) {
        busy = false
        guard status == 0, let data, let image = UIImage(data: data) else {
            lastMessage = error ?? "获取壁纸失败"
            log(lastMessage)
            return
        }
        wallpaperImage = image
        lastMessage = "已获取壁纸（\(data.count) 字节）"
        log(lastMessage)
    }

    func setDeviceName() {
        guard deviceConnected, !busy else { return }
        let name = newDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            lastMessage = "请输入新设备名称"
            return
        }
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = name.withCString { ib_device_set_name($0, &failure) }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishSimple(status: status, label: "修改设备名称", detail: name, error: errorText)
            }
        }
    }

    func power(_ action: String) {
        guard deviceConnected, !busy else { return }
        busy = true
        let label = action == "restart" ? "重启" : action == "shutdown" ? "关机" : "休眠"
        log("正在请求\(label)")
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: UnsafeMutablePointer<CChar>?
            let status = action.withCString { ib_device_power($0, &failure) }
            let errorText = Self.errorText(failure)
            Task { @MainActor in
                DeviceControl.shared.finishPower(status: status, label: label, error: errorText)
            }
        }
    }

    private func finishPower(status: Int32, label: String, error: String?) {
        busy = false
        if status == 0 {
            lastMessage = "已发送\(label)请求"
            log("已发送\(label)请求")
            if label == "关机" || label == "重启" {
                deviceConnected = false
                infoText = "未连接"
            }
        } else {
            lastMessage = error ?? "\(label)失败"
            log(lastMessage)
        }
    }
}

extension DeviceControl {
    static let shared = DeviceControl()
}
