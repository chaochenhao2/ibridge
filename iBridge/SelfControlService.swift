import Foundation
import Network

@MainActor
final class SelfControlService: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var isPaired = false
    @Published private(set) var isBusy = false
    @Published private(set) var statusText = "未配对"
    @Published private(set) var pairingCode = ""
    @Published private(set) var lastResponse = "尚未执行命令"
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
        statusText = "正在启动监听…"
        lastResponse = "等待配对…"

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
                            self.fail("监听已就绪，但未获取到端口。")
                            return
                        }
                        self.statusText = "正在监听端口 \(port)，等待配对…"
                        self.onLog?("应用内自配对监听已就绪，端口 \(port)")
                        self.connectClient(port: port)
                    case .failed(let error):
                        self.fail("监听失败：\(error.localizedDescription)")
                    default:
                        break
                    }
                }
            }

            listener.start(queue: queue)
            onLog?("正在启动应用内自配对监听")
        } catch {
            fail("无法创建监听：\(error.localizedDescription)")
        }
    }

    func stop() {
        stop(keepStatus: nil)
    }

    func sendCommand(_ raw: String? = nil) {
        let text = (raw ?? commandText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPaired, let connection = clientConnection else {
            onLog?("应用内控制：尚未配对")
            return
        }
        guard !text.isEmpty, !isBusy else { return }

        isBusy = true
        lastResponse = "等待响应…"
        onLog?("应用内控制命令：\(text)")

        sendLine(text, on: connection) { [weak self] error in
            guard let self else { return }
            if let error {
                self.isBusy = false
                self.lastResponse = "发送失败：\(error.localizedDescription)"
                self.onLog?("应用内控制发送失败：\(error.localizedDescription)")
                return
            }
            self.receiveLine(from: connection) { [weak self] result in
                guard let self else { return }
                self.isBusy = false
                switch result {
                case .success(let line):
                    self.lastResponse = line
                    self.onLog?("应用内控制返回：\(line)")
                case .failure(let error):
                    self.lastResponse = "接收失败：\(error.localizedDescription)"
                    self.onLog?("应用内控制接收失败：\(error.localizedDescription)")
                }
            }
        }

        if raw == nil {
            commandText = ""
        }
    }

    private func connectClient(port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            fail("无效的监听端口。")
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
                    self.fail("客户端失败：\(error.localizedDescription)")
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
                self.fail("配对发送失败：\(error.localizedDescription)")
                return
            }
            self.receiveLine(from: connection) { [weak self] result in
                guard let self else { return }
                guard self.isActive else { return }
                switch result {
                case .failure(let error):
                    self.fail("配对接收失败：\(error.localizedDescription)")
                case .success(let line):
                    if line.hasPrefix("PAIRED ") {
                        let session = String(line.dropFirst("PAIRED ".count))
                        self.isPaired = true
                        self.statusText = "已配对（会话 \(session)）"
                        self.lastResponse = "已配对：会话 \(session)"
                        self.pairingCode = ""
                        self.onLog?("应用内自配对完成（会话 \(session)）")
                    } else {
                        self.fail("配对被拒绝：\(line)")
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
                    self.onLog?("应用内控制服务失败：\(error.localizedDescription)")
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
                sendLine("错误：配对码无效", on: connection) { _ in }
                onLog?("应用内自配对被拒绝：配对码无效")
                return
            }
            let session = String(UUID().uuidString.prefix(8))
            serverSession = session
            sendLine("PAIRED \(session)", on: connection) { _ in }
            onLog?("应用内自配对已接受（会话 \(session)）")
            return
        }

        guard serverSession != nil else {
            sendLine("错误：尚未配对", on: connection) { _ in }
            return
        }

        switch command {
        case "PING":
            sendLine("PONG（连通正常）", on: connection) { _ in }
        case "STATUS":
            let device = DeviceInfo.current
            let response = "状态：已配对；会话=\(serverSession ?? "-")；设备=\(device.model)；系统=\(device.systemName) \(device.systemVersion)"
            sendLine(response, on: connection) { _ in }
        case "ECHO":
            sendLine("回显：\(argument)", on: connection) { _ in }
        case "ACTION":
            let result = onAction?(argument) ?? "没有动作处理器"
            sendLine("完成：\(result)", on: connection) { _ in }
        default:
            sendLine("错误：未知命令 \(command)", on: connection) { _ in }
        }
    }

    private func fail(_ message: String) {
        guard isActive else { return }
        onLog?("应用内自配对失败：\(message)")
        stop(keepStatus: "失败：\(message)")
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
        statusText = keepStatus ?? "未配对"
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
