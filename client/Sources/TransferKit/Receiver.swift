import Foundation
import CryptoKit

public actor Receiver {
    public init() {}

    public func receive(
        transferID: String,
        api: APIClient,
        privateKey: Curve25519.KeyAgreement.PrivateKey,
        saveInto directory: URL
    ) async throws -> (savedTo: URL, sas: String) {
        let accept = try await api.acceptTransfer(transferID: transferID)

        let downloaded = try await api.download(from: accept.download.url)
        defer { try? FileManager.default.removeItem(at: downloaded) }

        let digest = try Self.sha256(ofFile: downloaded)
        guard let expected = Data(base64Encoded: accept.ciphertextSHA256), digest == expected else {
            throw TransferKitError.tampered
        }

        guard let sealedHeader = Data(base64Encoded: accept.sealedHeader) else {
            throw TransferKitError.badHeader
        }
        let header = try SealedStream.openHeader(sealedHeader, privateKey: privateKey)

        // Decrypt into a temp file inside the destination directory so the final
        // move is an atomic same-volume rename.
        let temp = directory.appendingPathComponent(".transferkit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try SealedStream.openBody(input: downloaded, fileKey: header.fileKey, output: temp)

        let destination = Self.uniqueDestination(directory: directory, name: Self.safeName(header.name))
        try FileManager.default.moveItem(at: temp, to: destination)

        try await api.ack(transferID: transferID)
        return (destination, accept.sas)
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
