import Foundation

public actor RealtimeClient {

    public enum Event: Sendable {
        case message(type: String, transferID: String)
        case reconnected
    }

    private struct WSMessage: Decodable {
        let type: String
        let transferID: String
        enum CodingKeys: String, CodingKey {
            case type
            case transferID = "transfer_id"
        }
    }

    private let url: URL
    private let token: Data?

    public init(baseURL: URL, token: Data?) {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        components?.scheme = (baseURL.scheme == "https") ? "wss" : "ws"
        components?.path = "/v1/ws"
        self.url = components?.url ?? baseURL
        self.token = token
    }

    public func events() -> AsyncStream<Event> {
        AsyncStream { continuation in
            let task = Task { [weak self] in
                await self?.run(continuation)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(_ continuation: AsyncStream<Event>.Continuation) async {
        var backoff: Double = 1
        var firstConnect = true
        while !Task.isCancelled {
            let socket = makeSocket()
            socket.resume()
            do {
                try await ping(socket)
                backoff = 1
                if !firstConnect { continuation.yield(.reconnected) }
                firstConnect = false
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    if let event = Self.parse(message) { continuation.yield(event) }
                }
            } catch {
                // Connection failed or dropped; fall through to backoff + re-dial.
            }
            socket.cancel(with: .goingAway, reason: nil)
            if Task.isCancelled { break }
            let delay = backoff + Double.random(in: 0...(backoff / 2))
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            backoff = min(backoff * 2, 30)
        }
        continuation.finish()
    }

    private func makeSocket() -> URLSessionWebSocketTask {
        var request = URLRequest(url: url)
        if let token {
            request.setValue("Bearer \(token.base64URLEncodedString())", forHTTPHeaderField: "Authorization")
        }
        return URLSession.shared.webSocketTask(with: request)
    }

    private func ping(_ socket: URLSessionWebSocketTask) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            socket.sendPing { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    private static func parse(_ message: URLSessionWebSocketTask.Message) -> Event? {
        let data: Data
        switch message {
        case .data(let value): data = value
        case .string(let value): data = Data(value.utf8)
        @unknown default: return nil
        }
        guard let decoded = try? JSONDecoder().decode(WSMessage.self, from: data) else { return nil }
        return .message(type: decoded.type, transferID: decoded.transferID)
    }
}
