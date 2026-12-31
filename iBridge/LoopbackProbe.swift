import Foundation
import Network

@MainActor
final class LoopbackProbe: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var result = "Not tested"
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "ib.ridge.loopback")

    func run(log: @escaping (String) -> Void) {
        guard !isRunning else {
            result = "A probe is already running."
            return
        }

        do {
            let listener = try NWListener(using: .tcp, on: .any)
            self.listener = listener

            listener.newConnectionHandler = { [weak self] connection in
                connection.stateUpdateHandler = { state in
                    if case .ready = state {
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { data, _, _, _ in
                            if let data, !data.isEmpty {
                                connection.send(content: data, completion: .contentProcessed { _ in
                                    connection.cancel()
                                })
                            }
                        }
                    }
                }
                connection.start(queue: self?.queue ?? .main)
            }

            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard let port = listener.port else {
                        Task { @MainActor in
                            self?.result = "Listener ready, but no port was reported."
                            self?.isRunning = false
                        }
                        return
                    }
                    Task { @MainActor in
                        self?.isRunning = true
                        self?.result = "Listener ready on port \(port.rawValue). Connecting to 127.0.0.1…"
                        log("TCP listener ready on port \(port.rawValue)")
                        self?.connectAndVerify(port: port, log: log)
                    }
                case .failed(let error):
                    Task { @MainActor in
                        self?.result = "Listener failed: \(error.localizedDescription)"
                        self?.isRunning = false
                        log("Listener failed: \(error.localizedDescription)")
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
            log("Starting app-local TCP listener")
        } catch {
            result = "Could not create listener: \(error.localizedDescription)"
            log("Could not create listener: \(error.localizedDescription)")
        }
    }

    private func connectAndVerify(port: NWEndpoint.Port, log: @escaping (String) -> Void) {
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let payload = Data("iBridge-loopback-check".utf8)

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                connection.send(content: payload, completion: .contentProcessed { error in
                    if let error {
                        Task { @MainActor in
                            self?.result = "Send failed: \(error.localizedDescription)"
                            self?.stop()
                            log("Loopback send failed: \(error.localizedDescription)")
                        }
                        return
                    }
                    connection.receive(minimumIncompleteLength: payload.count, maximumLength: 256) { data, _, _, error in
                        Task { @MainActor in
                            if let error {
                                self?.result = "Receive failed: \(error.localizedDescription)"
                                log("Loopback receive failed: \(error.localizedDescription)")
                            } else if data == payload {
                                self?.result = "PASS — this app connected to its own local TCP service."
                                log("PASS — loopback payload echoed correctly")
                            } else {
                                self?.result = "Connected, but response did not match."
                                log("Loopback response mismatch")
                            }
                            self?.stop()
                        }
                    }
                })
            case .failed(let error):
                Task { @MainActor in
                    self?.result = "Client failed: \(error.localizedDescription)"
                    log("Loopback client failed: \(error.localizedDescription)")
                    self?.stop()
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
    }
}
