import Foundation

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

    public func upload(file: URL, to urlString: String, headers: [String: String]) async throws {
        guard let url = URL(string: urlString) else { throw TransferKitError.badResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let (data, response) = try await URLSession.shared.upload(for: request, fromFile: file)
        try Self.check(response, data: data)
    }

    public func download(from urlString: String) async throws -> URL {
        guard let url = URL(string: urlString) else { throw TransferKitError.badResponse }
        let (tempURL, response) = try await URLSession.shared.download(from: url)
        try Self.check(response, data: Data())
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        return destination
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
