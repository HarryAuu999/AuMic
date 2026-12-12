import Foundation
import Network
import AuMicCore

/// Owns sockets only. A failed request cannot terminate an unrelated recording.
final class HTTPServer: @unchecked Sendable {
    private let queue: DispatchQueue
    private weak var receiver: ReceiverCoordinator?
    private var listener: NWListener?
    private struct Connection {
        let network: NWConnection
        let timeout: DispatchSourceTimer
    }
    private var connections: [UUID: Connection] = [:]

    init(queue: DispatchQueue, receiver: ReceiverCoordinator) {
        self.queue = queue
        self.receiver = receiver
    }

    func start(host: String, port: UInt16) {
        dispatchPrecondition(condition: .onQueue(queue))
        do {
            let parameters = NWParameters.tcp
            let listener: NWListener
            if host.hasSuffix(".local") {
                parameters.requiredInterfaceType = .wifi
                listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
            } else {
                // Preserve explicit IP bindings, including loopback-only tests.
                parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
                listener = try NWListener(using: parameters)
            }
            self.listener = listener
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready: self.receiver?.httpState(online: true, message: "正在监听 \(host):\(port) · HTTP测试版")
                case .failed(let error): self.receiver?.httpState(online: false, message: "监听失败：\(error.localizedDescription)")
                default: self.receiver?.httpState(online: false, message: nil)
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.listener === listener else { connection.cancel(); return }
                self.accept(connection)
            }
            listener.start(queue: queue)
        } catch { receiver?.httpState(online: false, message: "服务失败：\(error.localizedDescription)") }
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(queue))
        listener?.cancel()
        listener = nil
        for id in Array(connections.keys) { close(id) }
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < 16 else { connection.cancel(); return }
        let id = UUID()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.close(id) }
        timer.resume()
        connections[id] = Connection(network: connection, timeout: timer)
        connection.start(queue: queue)
        nextRequest(id)
    }
    private func close(_ id: UUID) {
        guard let connection = connections.removeValue(forKey: id) else { return }
        connection.timeout.cancel()
        connection.network.cancel()
    }
    private func nextRequest(_ id: UUID) {
        guard let connection = connections[id] else { return }
        connection.timeout.schedule(deadline: .now() + .seconds(CaptureLimits.httpReceiveSeconds))
        receive(connection.network, id: id, parser: HTTPRequestParser())
    }
    private func receive(_ connection: NWConnection, id: UUID, parser: HTTPRequestParser) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            guard let self, self.connections[id] != nil else { return }
            var parser = parser
            do {
                if let data, let request = try parser.append(data) {
                    guard let receiver = self.receiver else { self.close(id); return }
                    let response = try receiver.route(request)
                    let closeRequested = request.headers["connection"]?.split(separator: ",").contains {
                        $0.trimmingCharacters(in: .whitespaces).lowercased() == "close"
                    } ?? false
                    // Health probes and errors stay one-shot. Authenticated POSTs can reuse the connection.
                    let keepAlive = request.method == "POST" && !closeRequested && !complete && error == nil
                    self.respond(connection, id: id, status: 200, body: response, keepAlive: keepAlive)
                    return
                }
                if complete || error != nil { self.close(id); return }
                self.receive(connection, id: id, parser: parser)
            } catch let failure as ProtocolFailure {
                self.respond(connection, id: id, status: failure.status, body: self.jsonError(failure.message))
            } catch {
                self.respond(connection, id: id, status: 500, body: self.jsonError("接收或磁盘操作失败"))
                self.receiver?.httpState(online: nil, message: "接收失败：\(error.localizedDescription)")
            }
        }
    }

    private func jsonError(_ message: String) -> Data { (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data() }
    private func respond(_ connection: NWConnection, id: UUID, status: Int, body: Data, keepAlive: Bool = false) {
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\nCache-Control: no-store\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { [weak self] error in
            if keepAlive, error == nil { self?.nextRequest(id) }
            else { self?.close(id) }
        })
    }
}
