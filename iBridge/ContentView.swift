import SwiftUI

struct ContentView: View {
    @StateObject private var logs = LoggerStore()
    @StateObject private var probe = LoopbackProbe()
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
                    Text("0.2").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            logs.add("iBridge launched")
            logs.add("Host: \(device.model), \(device.systemVersion)")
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
