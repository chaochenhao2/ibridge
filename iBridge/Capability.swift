import Foundation

enum CapabilityStatus {
    case available
    case limited
    case unavailable

    var title: String {
        switch self {
        case .available: return "Available"
        case .limited: return "Limited"
        case .unavailable: return "Unavailable"
        }
    }
}

struct Capability: Identifiable {
    let id = UUID()
    let name: String
    let detail: String
    let status: CapabilityStatus

    static let inventory: [Capability] = [
        .init(name: "Device identity", detail: "Public UIKit device and OS properties.", status: .available),
        .init(name: "App-local TCP", detail: "This prototype can test a listener/client pair inside its sandbox.", status: .available),
        .init(name: "App-local self-pairing", detail: "Loopback token handshake and command channel limited to this app's own sandbox.", status: .available),
        .init(name: "On-device pairing (iOS 27+)", detail: "Advertises an RPPairing host so Settings > Developer Mode can pair this iPhone with iBridge.", status: .available),
        .init(name: "Remote control via pairing", detail: "Pairing record is obtained on-device; control through a loopback VPN and developer services is the next step.", status: .limited),
        .init(name: "Own-app lifecycle", detail: "The app can manage its own UI and tasks within iOS lifecycle rules.", status: .limited),
        .init(name: "Self-control of iOS UI", detail: "A sandboxed app cannot inject touches or control SpringBoard or other apps.", status: .unavailable),
        .init(name: "Apple pairing / Lockdown", detail: "Not implemented. A normal iOS app cannot assume host-side pairing privileges.", status: .unavailable),
        .init(name: "Install arbitrary IPA", detail: "No public API for silent arbitrary app installation from a normal app.", status: .unavailable),
        .init(name: "Global touch injection", detail: "No public API for injecting touches into SpringBoard or other apps.", status: .unavailable),
        .init(name: "System-wide logs", detail: "An app cannot freely read the complete device console.", status: .unavailable),
        .init(name: "Developer services", detail: "Reachability from an app must be independently established; not assumed.", status: .unavailable)
    ]
}
