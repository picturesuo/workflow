import Foundation
import Network

/// A one-shot HTTP listener on 127.0.0.1 for a browser sign-in's redirect.
/// It answers only `GET <path>`, hands that request's query to the waiting
/// sign-in once, and answers anything else, such as a favicon request,
/// with 404. It never logs what it receives.
final class LoopbackCallbackListener: @unchecked Sendable {
    let port: UInt16
    private let path: String
    private let listener: NWListener
    private let queue = DispatchQueue(label: "WorkFlow.LoopbackCallbackListener")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[String: String], Error>?
    private var delivered: [String: String]?
    private var failure: Error?

    /// The page the browser shows once WorkFlow has the callback.
    static let returnPage = """
    <!doctype html><html><head><meta charset="utf-8"><title>WorkFlow</title>
    <style>body{font:15px -apple-system,system-ui,sans-serif;margin:15vh auto;max-width:28em;padding:0 1em;color:#222}\
    @media (prefers-color-scheme: dark){body{background:#1e1e1e;color:#eee}}</style></head>
    <body><h1>Back to WorkFlow</h1><p>WorkFlow has your sign-in reply. You can close this tab.</p></body></html>
    """

    private init(port: UInt16, path: String, listener: NWListener) {
        self.port = port
        self.path = path
        self.listener = listener
    }

    /// Listens on `preferredPort`, or on any free port when it is taken.
    static func start(preferredPort: UInt16, path: String) async throws -> LoopbackCallbackListener {
        if let listener = try? await start(port: preferredPort, path: path) { return listener }
        return try await start(port: 0, path: path)
    }

    private static func start(port: UInt16, path: String) async throws -> LoopbackCallbackListener {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = false
        parameters.requiredLocalEndpoint = .hostPort(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: port) ?? .any
        )
        let nwListener: NWListener
        do {
            nwListener = try NWListener(using: parameters)
        } catch {
            throw ChatGPTPlanSignInError.listenerFailed
        }
        let ready = ReadyGate()
        let queue = DispatchQueue(label: "WorkFlow.LoopbackCallbackListener.start")
        nwListener.newConnectionHandler = { $0.cancel() }
        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            ready.continuation = continuation
            nwListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    ready.resume(.success(nwListener.port?.rawValue ?? 0))
                case .failed, .cancelled:
                    ready.resume(.failure(ChatGPTPlanSignInError.listenerFailed))
                    nwListener.cancel()
                case .waiting:
                    // A taken port waits instead of failing.
                    ready.resume(.failure(ChatGPTPlanSignInError.listenerFailed))
                    nwListener.cancel()
                default:
                    break
                }
            }
            nwListener.start(queue: queue)
        }
        guard boundPort != 0 else {
            nwListener.cancel()
            throw ChatGPTPlanSignInError.listenerFailed
        }
        let listener = LoopbackCallbackListener(port: boundPort, path: path, listener: nwListener)
        nwListener.stateUpdateHandler = { [weak listener] state in
            if case .failed = state { listener?.finish(.failure(ChatGPTPlanSignInError.listenerFailed)) }
        }
        nwListener.newConnectionHandler = { [weak listener] connection in
            guard let listener else { connection.cancel(); return }
            listener.accept(connection)
        }
        return listener
    }

    /// Waits for the callback, up to `timeout` seconds; cancelling the
    /// waiting task stops the listener.
    func waitForCallback(timeout: TimeInterval) async throws -> [String: String] {
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            self?.finish(.failure(ChatGPTPlanSignInError.timedOut))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let delivered {
                    lock.unlock()
                    continuation.resume(returning: delivered)
                } else if let failure {
                    lock.unlock()
                    continuation.resume(throwing: failure)
                } else {
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            finish(.failure(CancellationError()))
        }
    }

    func stop() {
        listener.cancel()
    }

    private func finish(_ result: Result<[String: String], Error>) {
        lock.lock()
        guard delivered == nil, failure == nil else { lock.unlock(); return }
        switch result {
        case .success(let query): delivered = query
        case .failure(let error): failure = error
        }
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: result)
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(to: buffer.subdata(in: buffer.startIndex..<headerEnd.lowerBound), on: connection)
            } else if error != nil || isComplete || buffer.count > 32_768 {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func respond(to head: Data, on connection: NWConnection) {
        let requestLine = String(decoding: head, as: UTF8.self).split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = requestLine.split(separator: " ")
        var query: [String: String]?
        if parts.count >= 2, parts[0] == "GET",
           let components = URLComponents(string: "http://127.0.0.1\(parts[1])"),
           components.path == path {
            var values: [String: String] = [:]
            for item in components.queryItems ?? [] where values[item.name] == nil {
                values[item.name] = item.value ?? ""
            }
            query = values
        }
        let status = query == nil ? "404 Not Found" : "200 OK"
        let body = query == nil ? "Not found" : Self.returnPage
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        if let query { finish(.success(query)) }
    }

    private final class ReadyGate: @unchecked Sendable {
        var continuation: CheckedContinuation<UInt16, Error>?
        private let lock = NSLock()

        func resume(_ result: Result<UInt16, Error>) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(with: result)
        }
    }
}
