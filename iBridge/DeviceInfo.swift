import Foundation
import UIKit

struct DeviceInfo: Identifiable {
    let id = UUID()
    let name: String
    let model: String
    let systemName: String
    let systemVersion: String
    let identifierForVendor: String

    static var current: DeviceInfo {
        let device = UIDevice.current
        return DeviceInfo(
            name: device.name,
            model: device.model,
            systemName: device.systemName,
            systemVersion: device.systemVersion,
            identifierForVendor: device.identifierForVendor?.uuidString ?? "Unavailable"
        )
    }
}
