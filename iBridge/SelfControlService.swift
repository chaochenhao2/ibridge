import Foundation
import Network

@MainActor
final class SelfControlService: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var isPaired = false
    @Published private(set) var isBusy = false
    @Published private(set) var statusText = "Not paired"
    @Published private(set) var pairingCode = ""
    @Published private(set) var lastResponse = "No commands yet"
    @Published var commandText = ""

    var onLog: ((String) -> Void)?
    var onAction: ((String) -> String)?

    private var listener: NWListener?
    private var serverConnection: NWConnection?
    private var clientConnection: NWConnection?
    private var expectedCode = ""
    private var serverSession: String?
    private let queue = DispatchQueue(label: "org.example.ibridge.selfcontrol")

    func start() {
        guard !isActive else { return }

        let code = String(format: "%06d", Int.random(in: 100000...999999))
        expectedCode = code
        pairingCode = code
        serverSession = nil
        isActive = true
        isPaired = false
        isBusy = false
        statusText = "Starting listener…"
        lastResponse = "Waiting for pairing…"

        do {
            let listener = try NWListener(using: .tcp, on: .any)
            self.listener = listener

            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    self?.accept(connection)
                }
            }

            listener.stateUpdateHandler = { [weak self] newState in
                Task { @MainActor in
                    guard let self else { return }
                    switch newState {
                    case .ready:
                        guard let port = self.listener?.port?.rawValue else {
                            self.fail("Listener ready, but no port was reported.")
                            return
                        }
                        self.statusText = "Listening on port \(port), pairing…"
                        self.onLog?("Self-pairing listener ready on port \(port)")
                        self.connectClient(port: port)
                    case .failed(let error):
                        self.fail("Listener failed: \(error.localizedDescription)")
                    default:
                        break
                    }
                }
            }

            listener.start(queue: queue)
            onLog?("Starting app-local self-pairing listener")
        } catch {
            fail("Could not create listener: \(error.localizedDescription)")
        }
    }

    func stop() {
        stop(keepStatus: nil)
    }

    func sendCommand(_ raw: String? = nil) {
        let text = (raw ?? commandText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPaired, let connection = clientConnection else {
            onLog?("Self-control: not paired")
            return
        }
        guard !text.isEmpty, !isBusy else { return }

        isBusy = true
        lastResponse = "Waiting for response…"
        onLog?("Self-control command: \(text)")

        sendLine(text, on: connection) { [weak self] error in
            guard let self else { return }
            if let error {
                self.isBusy = false
                self.lastResponse = "Send failed: \(error.localizedDescription)"
                self.onLog?("Self-control send failed: \(error.localizedDescription)")
                return
            }
            self.receiveLine(from: connection) { [weak self] result in
                guard let self else { return }
                self.isBusy = false
                switch result {
                case .success(let line):
                    self.lastResponse = line
                    self.onLog?("Self-control response: \(line)")
                case .failure(let error):
                    self.lastResponse = "Receive failed: \(error.localizedDescription)"
                    self.onLog?("Self-control receive failed: \(error.localizedDescription)")
                }
            }
        }

        if raw == nil {
            commandText = ""
        }
    }

    private func connectClient(port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            fail("Invalid listener port.")
            return
        }

        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        clientConnection = connection

        connection.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor in
                guard let self else { return }
                switch newState {
                case .ready:
                    self.performHandshake(on: connection)
                case .failed(let error):
                    self.fail("Client failed: \(error.localizedDescription)")
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
    }

    private func performHandshake(on connection: NWConnection) {
        sendLine("PAIR \(expectedCode)", on: connection) { [weak self] error in
            guard let self else { return }
            if let error {
                self.fail("Pairing send failed: \(error.localizedDescription)")
                return
            }
            self.receiveLine(from: connection) { [weak self] result in
                guard let self else { return }
                guard self.isActive else { return }
                switch result {
                case .failure(let error):
                    self.fail("Pairing receive failed: \(error.localizedDescription)")
                case .success(let line):
                    if line.hasPrefix("PAIRED ") {
                        let session = String(line.dropFirst("PAIRED ".count))
                        self.isPaired = true
                        self.statusText = "Paired (session \(session))"
                        self.lastResponse = "Paired: session \(session)"
                        self.pairingCode = ""
                        self.onLog?("Self-pairing complete (session \(session))")
                    } else {
                        self.fail("Pairing rejected: \(line)")
                    }
                }
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        serverConnection = connection

        connection.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor in
                guard let self else { return }
                switch newState {
                case .ready:
                    self.receiveServerLine(from: connection)
                case .failed(let error):
                    self.onLog?("Self-control server failed: \(error.localizedDescription)")
                    if self.serverConnection === connection {
                        self.serverConnection = nil
                    }
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
    }

    private func receiveServerLine(from connection: NWConnection) {
        receiveLine(from: connection) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                if self.serverConnection === connection {
                    self.serverConnection = nil
                }
            case .success(let line):
                self.handleServerLine(line, from: connection)
                if self.serverConnection === connection {
                    self.receiveServerLine(from: connection)
                }
            }
        }
    }

    private func handleServerLine(_ line: String, from connection: NWConnection) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        let command = parts[0].uppercased()
        let argument = parts.count > 1 ? String(parts[1]) : ""

        if command == "PAIR" {
            guard argument == expectedCode else {
                sendLine("ERR invalid pairing code", on: connection) { _ in }
                onLog?("Self-pairing rejected: invalid code")
                return
            }
            let session = String(UUID().uuidString.prefix(8))
            serverSession = session
            sendLine("PAIRED \(session)", on: connection) { _ in }
            onLog?("Self-pairing accepted (session \(session))")
            return
        }

        guard serverSession != nil else {
            sendLine("ERR not paired", on: connection) { _ in }
            return
        }

        switch command {
        case "PING":
            sendLine("PONG", on: connection) { _ in }
        case "STATUS":
            let device = DeviceInfo.current
            let response = "STATUS paired=true session=\(serverSession ?? "-") device=\(device.model) os=\(device.systemName) \(device.systemVersion)"
            sendLine(response, on: connection) { _ in }
        case "ECHO":
            sendLine("ECHO \(argument)", on: connection) { _ in }
        case "ACTION":
            let result = onAction?(argument) ?? "no action handler"
            sendLine("OK \(result)", on: connection) { _ in }
        default:
            sendLine("ERR unknown command \(command)", on: connection) { _ in }
        }
    }

    private func fail(_ message: String) {
        guard isActive else { return }
        onLog?("Self-pairing failed: \(message)")
        stop(keepStatus: "Failed: \(message)")
    }

    private func stop(keepStatus: String?) {
        clientConnection?.cancel()
        clientConnection = nil
        serverConnection?.cancel()
        serverConnection = nil
        listener?.cancel()
        listener = nil
        expectedCode = ""
        serverSession = nil
        isActive = false
        isPaired = false
        isBusy = false
        pairingCode = ""
        statusText = keepStatus ?? "Not paired"
    }

    private func sendLine(_ line: String, on connection: NWConnection, completion: @escaping (Error?) -> Void) {
        let data = Data((line + "\n").utf8)
        connection.send(content: data, completion: .contentProcessed { error in
            Task { @MainActor in
                completion(error)
            }
        })
    }

    private func receiveLine(from connection: NWConnection, completion: @escaping (Result<String, Error>) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
            Task { @MainActor in
                if let error {
                    completion(.failure(error))
                    return
                }
                let text = String(data: data ?? Data(), encoding: .utf8)?
                    .trimmingCharacters(in: .newlines) ?? ""
                completion(.success(text))
            }
        }
    }
}
