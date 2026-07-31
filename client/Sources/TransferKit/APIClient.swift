import Foundation
import Synchronization

// Sendable holds because the class is final, inherits NSObject, and every stored
// property is an immutable Sendable value.
final class ProgressDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private let destination: URL?
    private let lastPercent = Mutex(-1)
    private let continuation = Mutex<CheckedContinuation<URLResponse, any Error>?>(nil)

    init(destination: URL? = nil, onProgress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    func attach(_ continuation: CheckedContinuation<URLResponse, any Error>) {
        self.continuation.withLock { $0 = continuation }
    }

    private func complete(_ result: Result<URLResponse, any Error>) {
        let pending = continuation.withLock { stored in
            defer { stored = nil }
            return stored
        }
        pending?.resume(with: result)
    }

    private func report(done: Int64, total: Int64) {
        guard total > 0 else { return }
        let percent = min(100, max(0, Int((Double(done) / Double(total) * 100).rounded())))
        let changed = lastPercent.withLock { last in
            guard last != percent else { return false }
            last = percent
            return true
        }
        if changed { onProgress(Double(percent) / 100) }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        report(done: totalBytesSent, total: totalBytesExpectedToSend)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        report(done: totalBytesWritten, total: totalBytesExpectedToWrite)
    }

    // The downloaded file is deleted as soon as this returns, so it has to be
    // moved here rather than handed back to the caller.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let destination, let response = downloadTask.response else { return }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            complete(.success(response))
        } catch {
            complete(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error { complete(.failure(error)) }
    }
}

// A resumed download appends into a partial file, which URLSessionDownloadTask
// cannot do — it always writes a fresh one. Same session-level delegate rule as
// ProgressDelegate: a per-task delegate never sees these callbacks.
final class RangeDelegate: NSObject, URLSessionDataDelegate, Sendable {
    private struct State {
        var handle: FileHandle?
        var written: Int64 = 0
        var base: Int64 = 0
        var failure: (any Error)?
        var continuation: CheckedContinuation<Void, any Error>?
    }

    private let destination: URL
    private let offset: Int64
    private let onProgress: @Sendable (Int64) -> Void
    private let state = Mutex(State())

    init(destination: URL, offset: Int64, onProgress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.offset = offset
        self.onProgress = onProgress
    }

    func attach(_ continuation: CheckedContinuation<Void, any Error>) {
        state.withLock { $0.continuation = continuation }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            guard let http = response as? HTTPURLResponse else { throw TransferKitError.badResponse }
            guard (200...299).contains(http.statusCode) else {
                throw TransferKitError.server(code: "download", status: http.statusCode)
            }
            // A server that ignores Range answers 200 with the whole object, so
            // appending would duplicate the bytes already on disk.
            let base = http.statusCode == 206 ? offset : 0
            if !FileManager.default.fileExists(atPath: destination.path) {
                FileManager.default.createFile(atPath: destination.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: destination)
            try handle.truncate(atOffset: UInt64(base))
            try handle.seek(toOffset: UInt64(base))
            state.withLock { $0.handle = handle; $0.base = base; $0.written = 0 }
            completionHandler(.allow)
        } catch {
            state.withLock { $0.failure = error }
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let total = state.withLock { state -> Int64? in
            guard let handle = state.handle else { return nil }
            do {
                try handle.write(contentsOf: data)
            } catch {
                state.failure = error
                state.handle = nil
                return nil
            }
            state.written += Int64(data.count)
            return state.base + state.written
        }
        if let total { onProgress(total) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (pending, failure) = state.withLock { state -> (CheckedContinuation<Void, any Error>?, (any Error)?) in
            try? state.handle?.close()
            state.handle = nil
            defer { state.continuation = nil }
            return (state.continuation, state.failure ?? error)
        }
        pending?.resume(with: failure.map { .failure($0) } ?? .success(()))
    }
}

public actor APIClient {
    private let baseURL: URL
    private let token: Data?

    public init(baseURL: URL, token: Data?) {
        self.baseURL = baseURL
        self.token = token
    }

    public func registerDevice(sealPublicKey: Data, appVersion: String) async throws -> DeviceRegistration {
        let body = try JSONEncoder().encode(RegisterDeviceRequest(
            sealPubkey: sealPublicKey.base64EncodedString(),
            platform: "macos",
            appVersion: appVersion
        ))
        let response: RegisterDeviceResponse = try await run(makeRequest(path: "v1/devices", method: "POST", jsonBody: body))
        guard let tokenData = Data(base64URLEncoded: response.authToken) else {
            throw TransferKitError.badResponse
        }
        return DeviceRegistration(deviceID: response.deviceID, authToken: tokenData)
    }

    public func createCode(kind: String) async throws -> CreateCodeResponse {
        let body = try JSONEncoder().encode(CreateCodeRequest(kind: kind))
        return try await run(makeRequest(path: "v1/codes", method: "POST", jsonBody: body))
    }

    public func createTransfer(recipientCode: String, ciphertextSize: Int64, ciphertextSHA256: String) async throws -> CreateTransferResponse {
        let body = try JSONEncoder().encode(CreateTransferRequest(
            recipientCode: recipientCode,
            ciphertextSize: ciphertextSize,
            ciphertextSHA256: ciphertextSHA256
        ))
        return try await run(makeRequest(path: "v1/transfers", method: "POST", jsonBody: body))
    }

    public func completeTransfer(transferID: String, sealedHeader: String) async throws {
        let body = try JSONEncoder().encode(CompleteTransferRequest(sealedHeader: sealedHeader))
        try await runVoid(makeRequest(path: "v1/transfers/\(transferID)/complete", method: "POST", jsonBody: body))
    }

    public func cancelTransfer(transferID: String) async throws {
        try await runVoid(makeRequest(path: "v1/transfers/\(transferID)/cancel", method: "POST", jsonBody: nil))
    }

    public func inbox() async throws -> InboxResponse {
        try await run(makeRequest(path: "v1/transfers/inbox", method: "GET", jsonBody: nil))
    }

    public func acceptTransfer(transferID: String) async throws -> AcceptTransferResponse {
        try await run(makeRequest(path: "v1/transfers/\(transferID)/accept", method: "POST", jsonBody: nil))
    }

    public func ack(transferID: String) async throws {
        try await runVoid(makeRequest(path: "v1/transfers/\(transferID)/ack", method: "POST", jsonBody: nil))
    }

    public func decline(transferID: String) async throws {
        try await runVoid(makeRequest(path: "v1/transfers/\(transferID)/decline", method: "POST", jsonBody: nil))
    }

    public func upload(
        file: URL,
        to urlString: String,
        headers: [String: String],
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard let url = URL(string: urlString) else { throw TransferKitError.badResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let (data, response) = try await URLSession.shared.upload(
            for: request,
            fromFile: file,
            delegate: ProgressDelegate(onProgress: onProgress)
        )
        try Self.check(response, data: data)
    }

    // Continues into whatever is already in `destination`, so a download survives
    // relaunches, sleep and dropped connections. Progress is reported in absolute
    // bytes because the caller knows the total and the resume offset.
    public func download(
        from urlString: String,
        into destination: URL,
        expectedSize: Int64,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        guard let url = URL(string: urlString) else { throw TransferKitError.badResponse }
        let have = Self.fileSize(destination)
        if have >= expectedSize { return }

        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        if have > 0 { request.setValue("bytes=\(have)-", forHTTPHeaderField: "Range") }

        let delegate = RangeDelegate(destination: destination, offset: have, onProgress: onProgress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        // A continuation does not observe Task cancellation on its own, so
        // without this the transfer keeps streaming to disk after the caller
        // has been cancelled — long enough to save a file and ack it against an
        // identity the user has already reset away.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                delegate.attach(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        guard Self.fileSize(destination) == expectedSize else { throw TransferKitError.truncated }
    }

    public static func fileSize(_ url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func makeRequest(path: String, method: String, jsonBody: Data?) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        if let token {
            request.setValue("Bearer \(token.base64URLEncodedString())", forHTTPHeaderField: "Authorization")
        }
        if let jsonBody {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = jsonBody
        }
        return request
    }

    private func run<Response: Decodable>(_ request: URLRequest) async throws -> Response {
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.check(response, data: data)
        do {
            return try Self.makeDecoder().decode(Response.self, from: data)
        } catch {
            throw TransferKitError.badResponse
        }
    }

    private func runVoid(_ request: URLRequest) async throws {
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.check(response, data: data)
    }

    private static func check(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw TransferKitError.badResponse }
        guard (200...299).contains(http.statusCode) else {
            if let serverError = try? JSONDecoder().decode(ServerError.self, from: data) {
                throw TransferKitError.server(code: serverError.error, status: http.statusCode)
            }
            throw TransferKitError.server(code: "unknown", status: http.statusCode)
        }
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) {
                let fractional = ISO8601DateFormatter()
                fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = fractional.date(from: string) { return date }
                let plain = ISO8601DateFormatter()
                plain.formatOptions = [.withInternetDateTime]
                if let date = plain.date(from: string) { return date }
                throw DecodingError.dataCorrupted(DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unrecognized date format: \(string)"
                ))
            }
            let seconds = try container.decode(Double.self)
            return Date(timeIntervalSince1970: seconds)
        }
        return decoder
    }
}

extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded string: String) {
        var value = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = value.count % 4
        if remainder > 0 { value += String(repeating: "=", count: 4 - remainder) }
        self.init(base64Encoded: value)
    }
}
