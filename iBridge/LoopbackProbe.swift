import Foundation
import Network

@MainActor
final class LoopbackProbe: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var result = "尚未测试"
    private var listener: NWListener?
    private var client: NWConnection?
    private let queue = DispatchQueue(label: "ib.ridge.loopback")

    func run(log: @escaping (String) -> Void) {
        guard !isRunning else {
            result = "已有测试正在运行。"
            return
        }

        do {
            let listener = try NWListener(using: .tcp, on: .any)
            self.listener = listener
            let queue = self.queue

            listener.newConnectionHandler = { connection in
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
                connection.start(queue: queue)
            }

            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    guard let port = listener.port else {
                        Task { @MainActor in
                            self.result = "监听已就绪，但未获取到端口。"
                            self.stop()
                        }
                        return
                    }
                    Task { @MainActor in
                        self.result = "监听已就绪，端口 \(port.rawValue)，正在连接 127.0.0.1…"
                        log("TCP 监听已就绪，端口 \(port.rawValue)")
                        self.connectAndVerify(port: port, log: log)
                    }
                case .failed(let error):
                    Task { @MainActor in
                        self.result = "监听失败：\(error.localizedDescription)"
                        log("监听失败：\(error.localizedDescription)")
                        self.stop()
                    }
                default:
                    break
                }
            }
            isRunning = true
            listener.start(queue: queue)
            log("正在启动 App 内 TCP 监听")
        } catch {
            isRunning = false
            result = "无法创建监听：\(error.localizedDescription)"
            log("无法创建监听：\(error.localizedDescription)")
        }
    }

    private func connectAndVerify(port: NWEndpoint.Port, log: @escaping (String) -> Void) {
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        client = connection
        let payload = Data("iBridge-loopback-check".utf8)

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else {
                connection.cancel()
                return
            }
            switch state {
            case .ready:
                connection.send(content: payload, completion: .contentProcessed { error in
                    if let error {
                        Task { @MainActor in
                            self.result = "发送失败：\(error.localizedDescription)"
                            log("回环发送失败：\(error.localizedDescription)")
                            self.stop()
                        }
                        return
                    }
                    connection.receive(minimumIncompleteLength: payload.count, maximumLength: 256) { data, _, _, error in
                        Task { @MainActor in
                            if let error {
                                self.result = "接收失败：\(error.localizedDescription)"
                                log("回环接收失败：\(error.localizedDescription)")
                            } else if data == payload {
                                self.result = "通过：App 已成功连接自己的本地 TCP 服务。"
                                log("通过：回环数据回显正确")
                            } else {
                                self.result = "已连接，但返回数据不匹配。"
                                log("回环返回数据不匹配")
                            }
                            self.stop()
                        }
                    }
                })
            case .failed(let error):
                Task { @MainActor in
                    self.result = "连接失败：\(error.localizedDescription)"
                    log("回环连接失败：\(error.localizedDescription)")
                    self.stop()
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func stop() {
        client?.cancel()
        client = nil
        listener?.cancel()
        listener = nil
        isRunning = false
    }
}
