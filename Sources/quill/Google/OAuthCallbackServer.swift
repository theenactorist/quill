import Foundation
import Network

struct OAuthCallback: Sendable {
    let code: String?
    let state: String?
    let error: String?
}

/// One-shot HTTP listener bound by Network.framework to an ephemeral loopback
/// port. It receives Google's installed-app OAuth redirect and then shuts
/// itself down; it is never exposed beyond this Mac.
final class OAuthCallbackServer: @unchecked Sendable {
    enum ServerError: Error, CustomStringConvertible {
        case failed(String)
        case invalidRequest
        case timedOut

        var description: String {
            switch self {
            case .failed(let message): return "OAuth callback listener failed: \(message)"
            case .invalidRequest: return "invalid OAuth callback request"
            case .timedOut: return "timed out waiting for Google authorization"
            }
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "quill.google-oauth-callback")
    private let lock = NSLock()
    private var startContinuation: CheckedContinuation<UInt16, Error>?
    private var callbackContinuation: CheckedContinuation<OAuthCallback, Error>?
    private var pendingCallback: Result<OAuthCallback, Error>?
    private var didStart = false
    private var didFinish = false

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: .any
        )
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            guard !didStart else {
                lock.unlock()
                continuation.resume(
                    throwing: ServerError.failed("listener was already started")
                )
                return
            }
            didStart = true
            startContinuation = continuation
            lock.unlock()

            listener.stateUpdateHandler = { [weak self] state in
                self?.handle(state)
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
        }
    }

    func waitForCallback(timeout: TimeInterval = 300) async throws -> OAuthCallback {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let pendingCallback {
                self.pendingCallback = nil
                lock.unlock()
                continuation.resume(with: pendingCallback)
                return
            }
            callbackContinuation = continuation
            lock.unlock()

            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finish(.failure(ServerError.timedOut))
            }
        }
    }

    func cancel() {
        finish(.failure(ServerError.failed("authorization cancelled")))
    }

    private func handle(_ state: NWListener.State) {
        switch state {
        case .ready:
            let port = listener.port?.rawValue
            resolveStart(
                port.map(Result.success)
                    ?? .failure(ServerError.failed("no loopback port assigned"))
            )
        case .failed(let error):
            let failure = ServerError.failed(error.localizedDescription)
            resolveStart(.failure(failure))
            finish(.failure(failure))
        case .cancelled:
            break
        default:
            break
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: 64 * 1024
        ) { [weak self] data, _, _, error in
            guard let self else { return }
            if let error {
                connection.cancel()
                finish(.failure(ServerError.failed(error.localizedDescription)))
                return
            }
            guard let data, let callback = Self.parse(data) else {
                sendResponse(
                    connection,
                    status: "400 Bad Request",
                    body: "Quill could not read this authorization response."
                )
                finish(.failure(ServerError.invalidRequest))
                return
            }
            let message = callback.error == nil
                ? "Authorization complete. You can close this window and return to Quill."
                : "Google did not authorize Quill. You can close this window."
            sendResponse(connection, status: "200 OK", body: message)
            finish(.success(callback))
        }
    }

    private func sendResponse(
        _ connection: NWConnection,
        status: String,
        body: String
    ) {
        let html = """
        <!doctype html><meta charset="utf-8"><title>Quill</title>
        <body style="font:16px system-ui;max-width:42rem;margin:5rem auto;padding:1rem">
        <h1>Quill</h1><p>\(body)</p></body>
        """
        let response = """
        HTTP/1.1 \(status)\r
        Content-Type: text/html; charset=utf-8\r
        Content-Length: \(html.utf8.count)\r
        Connection: close\r
        \r
        \(html)
        """
        connection.send(
            content: Data(response.utf8),
            completion: .contentProcessed { _ in connection.cancel() }
        )
    }

    private func resolveStart(_ result: Result<UInt16, Error>) {
        lock.lock()
        let continuation = startContinuation
        startContinuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    private func finish(_ result: Result<OAuthCallback, Error>) {
        lock.lock()
        guard !didFinish else {
            lock.unlock()
            return
        }
        didFinish = true
        let continuation = callbackContinuation
        callbackContinuation = nil
        if continuation == nil {
            pendingCallback = result
        }
        lock.unlock()

        listener.cancel()
        continuation?.resume(with: result)
    }

    private static func parse(_ data: Data) -> OAuthCallback? {
        guard
            let request = String(data: data, encoding: .utf8),
            let firstLine = request.split(separator: "\n", maxSplits: 1).first,
            firstLine.hasPrefix("GET "),
            let target = firstLine.split(separator: " ").dropFirst().first,
            let components = URLComponents(string: "http://127.0.0.1\(target)")
        else { return nil }

        var query: [String: String] = [:]
        for item in components.queryItems ?? [] where query[item.name] == nil {
            query[item.name] = item.value ?? ""
        }
        return OAuthCallback(
            code: query["code"],
            state: query["state"],
            error: query["error"]
        )
    }
}
