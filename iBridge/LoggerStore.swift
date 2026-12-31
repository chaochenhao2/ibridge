import Foundation
import SwiftUI

@MainActor
final class LoggerStore: ObservableObject {
    @Published private(set) var entries: [String] = []

    func add(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        entries.insert("[\(formatter.string(from: Date()))] \(message)", at: 0)
        if entries.count > 250 {
            entries = Array(entries.prefix(250))
        }
    }

    func clear() {
        entries.removeAll()
    }
}
