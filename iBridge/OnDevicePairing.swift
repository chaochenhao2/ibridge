import BackgroundTasks
import dnssd
import Foundation
import UIKit
import UserNotifications

/// On-device Remote Pairing host for iOS 27+.
///
/// The app advertises a `_remotepairing-pairable-host._tcp` Bonjour service and
/// listens on a local TCP port. The iPhone then lists "Pair with iBridge" under
/// Settings > Privacy & Security > Developer Mode and asks for the 6-digit PIN
/// shown here. On success the RPPairing plist is saved in Application Support.
@MainActor
final class OnDevicePairing: ObservableObject {
    static let shared = OnDevicePairing()
    static let hostName = "iBridge"
    static let timeout: TimeInterval = 300

    enum Phase: Equatable {
        case idle
        case waiting
        case pin(String)
        case paired(device: String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var backgroundLimited = false
    @Published private(set) var pairingFileInfo = "未配对"
    var onLog: ((String) -> Void)?

    static var isSupported: Bool {
        ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0))
    }

    var isActive: Bool {
        switch phase {
        case .waiting, .pin:
            return true
        default:
            return false
        }
    }

    var isPaired: Bool {
        if case .paired = phase { return true }
        return false
    }

    var statusText: String {
        switch phase {
        case .idle:
            return "未配对"
        case .waiting:
            return "等待在设置中配对…"
        case .pin(let code):
            return "配对码 \(code)"
        case .paired(let device):
            return "已配对（\(device)）"
        case .failed(let message):
            return message
        }
    }

    private var session: OpaquePointer?
    private var registration: DNSServiceRef?
    private var continued: AnyObject?
    private var registeredIdentifier: String?
    private var grace: UIBackgroundTaskIdentifier = .invalid
    private var deadline: Timer?

    private static let deviceNameKey = "ibridge.pairedDeviceName"

    private init() {
        loadSavedPairing()
    }

    private var pairingFolderURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("iBridge", isDirectory: true)
    }

    private var pairingFileURL: URL {
        pairingFolderURL.appendingPathComponent("rppairing.plist")
    }

    private func loadSavedPairing() {
        let url = pairingFileURL
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            phase = .idle
            pairingFileInfo = "未配对"
            return
        }
        let savedDevice = UserDefaults.standard.string(forKey: Self.deviceNameKey) ?? "本机 iPhone"
        phase = .paired(device: savedDevice)
        pairingFileInfo = "已保存 \(size.intValue) 字节：\(url.lastPathComponent)"
    }

    func savedPairingData() -> Data? {
        try? Data(contentsOf: pairingFileURL)
    }

    func clearSavedPairing() {
        guard !isActive else { return }
        try? FileManager.default.removeItem(at: pairingFileURL)
        UserDefaults.standard.removeObject(forKey: Self.deviceNameKey)
        phase = .idle
        pairingFileInfo = "未配对"
        log("已清除保存的配对文件")
    }

    private func log(_ message: String) {
        onLog?("配对：\(message)")
    }

    func start() {
        guard Self.isSupported else {
            phase = .failed("设备端配对需要 iOS 27 或更高版本。")
            return
        }
        guard !isActive, session == nil else { return }

        var error: UnsafeMutablePointer<CChar>?
        guard let session = ib_rp_new(Self.hostName, &error) else {
            phase = .failed(Self.takeString(error) ?? "无法打开配对端口。")
            return
        }
        self.session = session
        phase = .waiting
        backgroundLimited = false
        pairingFileInfo = "等待配对…"
        log("已启动")
        requestNotifications()

        guard publish(session) else {
            ib_rp_free(session)
            self.session = nil
            return
        }

        beginBackground()
        deadline = Timer.scheduledTimer(withTimeInterval: Self.timeout, repeats: false) { _ in
            Task { @MainActor in
                OnDevicePairing.shared.cancel(reason: "配对超时。请准备好后再从设置里重新配对。")
            }
        }

        DispatchQueue.global(qos: .userInitiated).async {
            var bytes: UnsafeMutablePointer<UInt8>?
            var length = 0
            var device: UnsafeMutablePointer<CChar>?
            var failure: UnsafeMutablePointer<CChar>?
            let status = ib_rp_accept(session, { pin, _ in
                guard let pin else { return }
                let code = String(cString: pin)
                Task { @MainActor in
                    OnDevicePairing.shared.showPin(code)
                }
            }, nil, &bytes, &length, &device, &failure)
            let data = bytes.map { Data(bytes: $0, count: length) }
            ib_rp_bytes_free(bytes, length)
            let deviceName = Self.takeString(device)
            let message = Self.takeString(failure)
            Task { @MainActor in
                OnDevicePairing.shared.finished(status: status, data: data, device: deviceName, message: message)
            }
        }
    }

    func cancel(reason: String? = nil) {
        guard let session else { return }
        ib_rp_cancel(session)
        stopAdvertising()
        deadline?.invalidate()
        deadline = nil
        phase = reason.map(Phase.failed) ?? .idle
        pairingFileInfo = reason ?? "未配对"
        log(reason == nil ? "已取消" : "已停止")
        endBackground(success: false)
    }

    func reset() {
        guard !isActive else { return }
        phase = .idle
    }

    private func showPin(_ pin: String) {
        guard isActive else { return }
        phase = .pin(pin)
        pairingFileInfo = "请在设置中输入配对码 \(pin)"
        log("已显示配对码")
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.updateTitle("配对码 \(pin)", subtitle: "设置 > 隐私与安全性 > 开发者模式")
            task.progress.completedUnitCount = 1
        }
        if UIApplication.shared.applicationState != .active {
            notify("iBridge 配对码：\(pin)", body: "请在 设置 > 隐私与安全性 > 开发者模式 中输入此配对码完成配对。")
        }
    }

    private func finished(status: Int32, data: Data?, device: String?, message: String?) {
        if let session {
            ib_rp_free(session)
        }
        session = nil
        stopAdvertising()
        deadline?.invalidate()
        deadline = nil

        switch status {
        case 0:
            do {
                guard let data else {
                    throw NSError(domain: "iBridgePairing", code: 1)
                }
                let deviceName = device ?? "本机 iPhone"
                let url = try savePairingFile(data, deviceName: deviceName)
                phase = .paired(device: deviceName)
                pairingFileInfo = "已保存 \(data.count) 字节：\(url.lastPathComponent)"
                log("已与本机配对：\(deviceName)")
                endBackground(success: true)
            } catch {
                fail("配对完成，但配对文件保存失败。")
            }
        case 2:
            phase = .idle
            pairingFileInfo = "未配对"
            endBackground(success: false)
        default:
            fail(message.map { "配对失败：\($0)" } ?? "配对失败，请重试。")
        }
    }

    private func fail(_ message: String) {
        if let session {
            ib_rp_cancel(session)
        }
        stopAdvertising()
        phase = .failed(message)
        pairingFileInfo = message
        log("失败：\(message)")
        endBackground(success: false)
    }

    private func savePairingFile(_ data: Data, deviceName: String) throws -> URL {
        let folder = pairingFolderURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = pairingFileURL
        try data.write(to: url, options: [.atomic])
        UserDefaults.standard.set(deviceName, forKey: Self.deviceNameKey)
        return url
    }

    nonisolated private static func takeString(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { ib_rp_string_free(pointer) }
        return String(cString: pointer)
    }

    // MARK: - Bonjour advertisement

    private func publish(_ session: OpaquePointer) -> Bool {
        var txt = TXTRecordRef()
        TXTRecordCreate(&txt, 0, nil)
        defer { TXTRecordDeallocate(&txt) }

        for index in 0..<ib_rp_txt_count(session) {
            guard let key = ib_rp_txt_key(session, index),
                  let value = ib_rp_txt_value(session, index) else { continue }
            TXTRecordSetValue(&txt, key, UInt8(clamping: strlen(value)), value)
        }

        var ref: DNSServiceRef?
        let error = DNSServiceRegister(
            &ref,
            0,
            0,
            ib_rp_service_name(session),
            "_remotepairing-pairable-host._tcp",
            nil,
            nil,
            ib_rp_port(session).bigEndian,
            TXTRecordGetLength(&txt),
            TXTRecordGetBytesPtr(&txt),
            { _, _, error, _, _, _, _ in
                guard error != DNSServiceErrorType(kDNSServiceErr_NoError) else { return }
                Task { @MainActor in
                    OnDevicePairing.shared.advertisingFailed(error)
                }
            },
            nil
        )

        guard error == DNSServiceErrorType(kDNSServiceErr_NoError), let ref else {
            advertisingFailed(error)
            return false
        }
        DNSServiceSetDispatchQueue(ref, .main)
        registration = ref
        return true
    }

    private func advertisingFailed(_ error: DNSServiceErrorType) {
        guard isActive else { return }
        log("广播失败：\(error)")
        fail(error == DNSServiceErrorType(kDNSServiceErr_PolicyDenied)
             ? "需要本地网络权限。请在 设置 > App > iBridge 中允许本地网络后重试。"
             : "无法在本地网络广播 iBridge。请确认 Wi-Fi 已打开后重试。")
    }

    private func stopAdvertising() {
        if let registration {
            DNSServiceRefDeallocate(registration)
        }
        registration = nil
    }

    // MARK: - Background execution

    private var taskIdentifier: String? {
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        guard let wildcard = permitted.first(where: { $0.hasSuffix(".pairing.*") }) else { return nil }
        return String(wildcard.dropLast()) + "session"
    }

    private func beginBackground() {
        grace = UIApplication.shared.beginBackgroundTask(withName: "iBridge 配对") { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.continued == nil && self.isActive {
                    self.cancel(reason: "系统在配对完成前停止了后台运行。请重试，并立即从设置里完成配对。")
                }
                self.endGrace()
            }
        }
        if #available(iOS 26.0, *) {
            submitContinued()
        } else {
            backgroundLimited = true
        }
    }

    @available(iOS 26.0, *)
    private func submitContinued() {
        guard let identifier = taskIdentifier else {
            backgroundLimited = true
            return
        }
        if registeredIdentifier != identifier {
            let ok = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
                guard let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                Task { @MainActor in
                    OnDevicePairing.shared.attach(task)
                }
            }
            guard ok else {
                log("后台持续任务注册被拒绝")
                backgroundLimited = true
                return
            }
            registeredIdentifier = identifier
        }

        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: "正在与 iBridge 配对",
            subtitle: "设置 > 隐私与安全性 > 开发者模式"
        )
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            log("后台持续任务提交被拒绝")
            backgroundLimited = true
        }
    }

    @available(iOS 26.0, *)
    private func attach(_ task: BGContinuedProcessingTask) {
        guard isActive else {
            task.setTaskCompleted(success: false)
            return
        }
        continued = task
        task.progress.totalUnitCount = 2
        if case .pin(let pin) = phase {
            task.updateTitle("配对码 \(pin)", subtitle: "设置 > 隐私与安全性 > 开发者模式")
            task.progress.completedUnitCount = 1
        }
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                self?.continued = nil
                self?.cancel(reason: "系统在后台停止了配对。请重试。")
            }
        }
    }

    private func endBackground(success: Bool) {
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = task.progress.totalUnitCount
            task.setTaskCompleted(success: success)
        }
        continued = nil
        endGrace()
    }

    private func endGrace() {
        guard grace != .invalid else { return }
        UIApplication.shared.endBackgroundTask(grace)
        grace = .invalid
    }

    // MARK: - Notifications

    private func requestNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notify(_ title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "ibridge.pairing.\(UUID().uuidString)", content: content, trigger: nil)
        )
    }
}
