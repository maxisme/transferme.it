import Foundation
import CryptoKit

public enum ReceivePhase: Sendable, Equatable {
    case downloading(Double)
    case retrying(delay: TimeInterval)
    case offline(delay: TimeInterval)
    case verifying
}

public actor Receiver {
    // Bounded so a permanently broken transfer stops eventually; the counter
    // resets whenever bytes land, so a slow flaky link is never cut off.
    private static let maxAttempts = 60

    public init() {}

    public func receive(
        transferID: String,
        api: APIClient,
        privateKey: Curve25519.KeyAgreement.PrivateKey,
        saveInto directory: URL,
        partial: URL,
        deadline: Date,
        onPhase: @escaping @Sendable (ReceivePhase) -> Void
    ) async throws -> (savedTo: URL, sas: String) {
        try FileManager.default.createDirectory(
            at: partial.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var attempt = 0
        var progressed = APIClient.fileSize(partial)
        var restarted = false

        while true {
            try Task.checkCancellation()
            guard Date() < deadline else {
                try? FileManager.default.removeItem(at: partial)
                throw TransferKitError.expired
            }
            do {
                // Accept is idempotent and mints a fresh 15-minute URL, so every
                // attempt starts from a URL that cannot already have expired.
                let accept = try await Self.accept(transferID: transferID, api: api)
                onPhase(.downloading(Self.fraction(APIClient.fileSize(partial), accept.ciphertextSize)))
                try await api.download(
                    from: accept.download.url,
                    into: partial,
                    expectedSize: accept.ciphertextSize,
                    onProgress: { bytes in onPhase(.downloading(Self.fraction(bytes, accept.ciphertextSize))) }
                )

                onPhase(.verifying)
                let digest = try Self.sha256(ofFile: partial)
                guard let expected = Data(base64Encoded: accept.ciphertextSHA256), digest == expected else {
                    try? FileManager.default.removeItem(at: partial)
                    // A resumed file can only mismatch if the ranges did not line
                    // up, so one clean restart is worth trying before giving up.
                    guard !restarted else { throw TransferKitError.tampered }
                    restarted = true
                    attempt = 0
                    progressed = 0
                    continue
                }
                return try await Self.finish(
                    transferID: transferID,
                    api: api,
                    accept: accept,
                    privateKey: privateKey,
                    partial: partial,
                    directory: directory
                )
            } catch let error where !Retry.isFatal(error) {
                // The partial is longer than the object, so no range of it is
                // valid and the only way forward is to start over.
                if case .server(_, 416)? = error as? TransferKitError {
                    try? FileManager.default.removeItem(at: partial)
                }
                let bytes = APIClient.fileSize(partial)
                if bytes > progressed { attempt = 0 }
                progressed = bytes
                attempt += 1
                guard attempt <= Self.maxAttempts else { throw error }
                let delay = Retry.delay(attempt: attempt)
                onPhase(Retry.isOffline(error) ? .offline(delay: delay) : .retrying(delay: delay))
                try await Task.sleep(for: .seconds(delay))
            } catch {
                try? FileManager.default.removeItem(at: partial)
                throw error
            }
        }
    }

    private static func accept(transferID: String, api: APIClient) async throws -> AcceptTransferResponse {
        do {
            return try await api.acceptTransfer(transferID: transferID)
        } catch TransferKitError.server(_, let status) where [400, 401, 403, 404, 409, 410].contains(status) {
            throw TransferKitError.gone
        }
    }

    private static func finish(
        transferID: String,
        api: APIClient,
        accept: AcceptTransferResponse,
        privateKey: Curve25519.KeyAgreement.PrivateKey,
        partial: URL,
        directory: URL
    ) async throws -> (savedTo: URL, sas: String) {
        guard let sealedHeader = Data(base64Encoded: accept.sealedHeader) else {
            throw TransferKitError.badHeader
        }
        let header = try SealedStream.openHeader(sealedHeader, privateKey: privateKey)

        // Decrypt into a temp file inside the destination directory so the final
        // move is an atomic same-volume rename.
        let temp = directory.appendingPathComponent(".transferkit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try SealedStream.openBody(input: partial, fileKey: header.fileKey, output: temp)

        let destination = Self.uniqueDestination(directory: directory, name: Self.safeName(header.name))
        try FileManager.default.moveItem(at: temp, to: destination)
        try? FileManager.default.removeItem(at: partial)

        // The file is already saved, so a failed ack is server-side housekeeping,
        // not a failed receive — the object expires on its own at 24h anyway.
        try? await api.ack(transferID: transferID)
        return (destination, accept.sas)
    }

    private static func fraction(_ bytes: Int64, _ total: Int64) -> Double {
        guard total > 0 else { return 0 }
        return min(1, Double(bytes) / Double(total))
    }

    private static func sha256(ofFile url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize())
    }

    // The sender chooses header.name, so it must not be able to escape the
    // destination directory, land as a hidden file, or collide with our temp prefix.
    private static func safeName(_ name: String) -> String {
        let stripped = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\0", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty, stripped != ".", stripped != ".." else { return "received-file" }
        return stripped.hasPrefix(".") ? "_" + stripped : stripped
    }

    private static func uniqueDestination(directory: URL, name: String) -> URL {
        let fileManager = FileManager.default
        var candidate = directory.appendingPathComponent(name)
        if !fileManager.fileExists(atPath: candidate.path) { return candidate }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var counter = 2
        while true {
            let newName = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = directory.appendingPathComponent(newName)
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
            counter += 1
        }
    }
}
