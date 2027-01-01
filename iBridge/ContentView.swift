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
                Section("HOST DEVICE") {
                    infoRow("Device", device.name)
                    infoRow("Model", device.model)
                    infoRow("OS", "\(device.systemName) \(device.systemVersion)")
                    infoRow("Vendor ID", device.identifierForVendor)
                    infoRow("Screen", "\(Int(UIScreen.main.bounds.width))x\(Int(UIScreen.main.bounds.height)) @\(String(format: "%.2f", UIScreen.main.scale))x")
                    infoRow("Native", "\(Int(UIScreen.main.nativeBounds.width))x\(Int(UIScreen.main.nativeBounds.height))")
                }

                Section("SELF-CONNECTION") {
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Local TCP loopback")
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
                    Button("Run self-connection test") {
                        logs.add("Loopback test requested")
                        probe.run { logs.add($0) }
                    }
                    .disabled(probe.isRunning)
                    Button("Stop test", role: .destructive) {
                        probe.stop()
                        logs.add("Loopback test stopped")
                    }
                    .disabled(!probe.isRunning)
                }

                Section("SELF-PAIRING & CONTROL") {
                    infoRow("Status", control.statusText)
                    if control.isActive && !control.isPaired {
                        infoRow("Pairing code", control.pairingCode)
                    }
                    if !control.isActive {
                        Button("Start self-pairing") {
                            logs.add("Self-pairing requested")
                            control.start()
                        }
                    } else {
                        Button("Stop self-pairing", role: .destructive) {
                            control.stop()
                            logs.add("Self-pairing stopped")
                        }
                    }
                    if control.isPaired {
                        HStack {
                            TextField("Command: PING / STATUS / ECHO hi / ACTION loopback", text: $control.commandText)
                                .font(.system(.caption, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("Send") {
                                control.sendCommand()
                            }
                            .disabled(control.commandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || control.isBusy)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8)], alignment: .leading, spacing: 8) {
                            Button("Ping") { control.sendCommand("PING") }
                            Button("Status") { control.sendCommand("STATUS") }
                            Button("Loopback") { control.sendCommand("ACTION loopback") }
                            Button("Clear log") { control.sendCommand("ACTION clearlog") }
                        }
                        .buttonStyle(.bordered)
                        .font(.caption)
                        .disabled(control.isBusy)
                        Text("Response: \(control.lastResponse)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Text("App-local pairing and command channel only. A sandboxed app cannot pair with iOS Lockdown or control SpringBoard/other apps.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("ON-DEVICE PAIRING (iOS 27+)") {
                    infoRow("Status", pairing.statusText)
                    if case .pin(let code) = pairing.phase {
                        HStack {
                            Text("Pairing code").font(.headline)
                            Spacer()
                            Text(code)
                                .font(.system(.title2, design: .monospaced).weight(.bold))
                                .textSelection(.enabled)
                        }
                        Text("Open Settings > Privacy & Security > Developer Mode > Pair with iBridge, then enter your passcode and this code. Keep iBridge running in the background.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if pairing.isActive {
                        Text("Open Settings > Privacy & Security > Developer Mode and tap Pair with iBridge. The 6-digit code will appear here.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Start on-device pairing") {
                            logs.add("On-device pairing requested")
                            pairing.start()
                        }
                        .disabled(!OnDevicePairing.isSupported)
                        if !OnDevicePairing.isSupported {
                            Text("Requires iOS 27 or later.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if pairing.isActive {
                        Button("Stop pairing", role: .destructive) {
                            pairing.cancel()
                            logs.add("On-device pairing stopped")
                        }
                    }
                    infoRow("Pairing file", pairing.pairingFileInfo)
                    if pairing.backgroundLimited {
                        Text("iOS limited background time. If pairing stops, reopen iBridge and pair from Settings right away.")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }

                Section("CAPABILITY AUDIT") {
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
                        Text("No events yet").foregroundStyle(.secondary)
                    } else {
                        ForEach(logs.entries.indices, id: \.self) { index in
                            Text(logs.entries[index])
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    Button("Clear log", role: .destructive) {
                        logs.clear()
                    }
                } header: {
                    HStack {
                        Text("EVENT LOG")
                        Spacer()
                        Text("\(logs.entries.count) events")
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
            logs.add("iBridge launched")
            logs.add("Host: \(device.model), \(device.systemVersion)")
            pairing.onLog = { logs.add($0) }
            control.onLog = { logs.add($0) }
            control.onAction = { action in
                switch action.lowercased() {
                case "loopback":
                    probe.run { logs.add($0) }
                    return "loopback test started"
                case "clearlog":
                    logs.clear()
                    return "event log cleared"
                case "device":
                    let current = DeviceInfo.current
                    return "\(current.model) \(current.systemName) \(current.systemVersion) screen \(Int(UIScreen.main.bounds.width))x\(Int(UIScreen.main.bounds.height))"
                default:
                    return "unknown action \(action)"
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
