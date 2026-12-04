import Foundation
import Network

/// One listener per provider: a newer sign-in takes over the pending one instead of racing it for the port.
actor Loopback {
    private var listener: NWListener?
    private var path = ""
    private var pending: (state: String, continuation: CheckedContinuation<[String: String], Error>)?

    func waitForCode(port: UInt16, path: String, state: String) async throws -> [String: String] {
        try await withCheckedThrowingContinuation { continuation in
            pending?.continuation.resume(throwing: CancellationError())
            pending = (state, continuation)
            self.path = path
            guard listener == nil else { return }
            do {
                let parameters = NWParameters.tcp
                parameters.allowLocalEndpointReuse = true
                let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
                self.listener = listener
                listener.stateUpdateHandler = { [weak listener] update in
                    guard case let .failed(error) = update, let listener else { return }
                    Task { await self.fail(error, from: listener) }
                }
                listener.newConnectionHandler = { connection in Task { await self.handle(connection) } }
                listener.start(queue: .main)
            } catch {
                fail(error, from: nil)
            }
        }
    }

    func stop() {
        fail(CancellationError(), from: nil)
    }

    private func fail(_ error: Error, from failed: NWListener?) {
        guard failed == nil || failed === listener else { return }
        listener?.cancel()
        listener = nil
        pending?.continuation.resume(throwing: error)
        pending = nil
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
            guard let data, let request = String(data: data, encoding: .utf8),
                  let line = request.split(separator: "\r\n").first,
                  let target = line.split(separator: " ").dropFirst().first,
                  let components = URLComponents(string: "http://127.0.0.1\(target)")
            else { return connection.cancel() }
            Task {
                let message = await self.respond(to: components)
                let body = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n<html><body style=\"font:16px -apple-system;padding:3rem\">\(message)</body></html>"
                connection.send(content: Data(body.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    private func respond(to components: URLComponents) -> String {
        let done = "You can close this tab and go back to UsageBar."
        guard components.path == path else { return done }
        var params: [String: String] = [:]
        components.queryItems?.forEach { params[$0.name] = $0.value }
        guard let pending, params["state"] == pending.state else {
            return "This sign-in link is outdated. Finish the newest sign-in started from UsageBar."
        }
        self.pending = nil
        stop()
        pending.continuation.resume(returning: params)
        return done
    }
}
