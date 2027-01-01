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
    @Published private(set) var pairingFileInfo = "Not paired"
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

    var statusText: String {
        switch phase {
        case .idle:
            return "Not paired"
        case .waiting:
            return "Waiting for Settings…"
        case .pin(let code):
            return "PIN \(code)"
        case .paired(let device):
            return "Paired (\(device))"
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

    private init() {}

    private func log(_ message: String) {
        onLog?("Pairing: \(message)")
    }

    func start() {
        guard Self.isSupported else {
            phase = .failed("On-device pairing requires iOS 27 or later.")
            return
        }
        guard !isActive, session == nil else { return }

        var error: UnsafeMutablePointer<CChar>?
        guard let session = ib_rp_new(Self.hostName, &error) else {
            phase = .failed(Self.takeString(error) ?? "Could not open the pairing port.")
            return
        }
        self.session = session
        phase = .waiting
        backgroundLimited = false
        pairingFileInfo = "Waiting for pairing…"
        log("started")
        requestNotifications()

        guard publish(session) else {
            ib_rp_free(session)
            self.session = nil
            return
        }

        beginBackground()
        deadline = Timer.scheduledTimer(withTimeInterval: Self.timeout, repeats: false) { _ in
            Task { @MainActor in
                OnDevicePairing.shared.cancel(reason: "Pairing timed out. Try again when you are ready to pair from Settings.")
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
        pairingFileInfo = reason ?? "Not paired"
        log(reason == nil ? "cancelled" : "stopped")
        endBackground(success: false)
    }

    func reset() {
        guard !isActive else { return }
        phase = .idle
    }

    private func showPin(_ pin: String) {
        guard isActive else { return }
        phase = .pin(pin)
        pairingFileInfo = "Enter code \(pin) in Settings"
        log("code shown")
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.updateTitle("Pairing code \(pin)", subtitle: "Settings > Privacy & Security > Developer Mode")
            task.progress.completedUnitCount = 1
        }
        if UIApplication.shared.applicationState != .active {
            notify("iBridge pairing code: \(pin)", body: "Enter this code in Settings > Privacy & Security > Developer Mode to pair with iBridge.")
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
                let url = try savePairingFile(data)
                phase = .paired(device: device ?? "this iPhone")
                pairingFileInfo = "Saved \(data.count) bytes at \(url.lastPathComponent)"
                log("paired with \(device ?? "this iPhone")")
                endBackground(success: true)
            } catch {
                fail("Pairing finished, but the pairing file could not be saved.")
            }
        case 2:
            phase = .idle
            pairingFileInfo = "Not paired"
            endBackground(success: false)
        default:
            fail(message.map { "Pairing failed: \($0)" } ?? "Pairing failed. Try again.")
        }
    }

    private func fail(_ message: String) {
        if let session {
            ib_rp_cancel(session)
        }
        stopAdvertising()
        phase = .failed(message)
        pairingFileInfo = message
        log("failed: \(message)")
        endBackground(success: false)
    }

    private func savePairingFile(_ data: Data) throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let folder = base.appendingPathComponent("iBridge", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("rppairing.plist")
        try data.write(to: url, options: [.atomic])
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
        log("advertising failed: \(error)")
        fail(error == DNSServiceErrorType(kDNSServiceErr_PolicyDenied)
             ? "Local Network access is required. Allow it in Settings > Apps > iBridge, then try again."
             : "Could not announce iBridge on the local network. Check that Wi-Fi is on, then try again.")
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
        grace = UIApplication.shared.beginBackgroundTask(withName: "iBridge pairing") { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.continued == nil && self.isActive {
                    self.cancel(reason: "iOS stopped iBridge in the background before pairing finished. Try again and pair from Settings immediately.")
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
                log("continued-processing register refused")
                backgroundLimited = true
                return
            }
            registeredIdentifier = identifier
        }

        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: "Pairing with iBridge",
            subtitle: "Settings > Privacy & Security > Developer Mode"
        )
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            log("continued-processing refused")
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
            task.updateTitle("Pairing code \(pin)", subtitle: "Settings > Privacy & Security > Developer Mode")
            task.progress.completedUnitCount = 1
        }
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                self?.continued = nil
                self?.cancel(reason: "iOS stopped the pairing in the background. Try again.")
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
