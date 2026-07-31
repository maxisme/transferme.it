import Foundation

public actor Sender {
    public init() {}

    public func send(
        file: URL,
        toCode code: String,
        api: APIClient,
        onSAS: @Sendable (String) async -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }

        let body = try SealedStream.sealBody(input: file, output: temp)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let mtime = (attributes[.modificationDate] as? Date) ?? Date()
        let name = file.lastPathComponent

        let transfer = try await api.createTransfer(
            recipientCode: code,
            ciphertextSize: body.ciphertextSize,
            ciphertextSHA256: body.ciphertextSHA256.base64EncodedString()
        )

        await onSAS(transfer.sas)

        do {
            guard let recipientKey = Data(base64Encoded: transfer.recipientSealPubkey) else {
                throw TransferKitError.badResponse
            }
            let sealedHeader = try SealedStream.sealHeader(
                fileKey: body.fileKey,
                name: name,
                plaintextSize: body.plaintextSize,
                mtime: mtime,
                recipientPublicKey: recipientKey
            )

            // A PUT cannot resume, so a retry restarts it — and the presigned URL
            // cannot be re-minted, so there is no point retrying past its life.
            var attempt = 0
            while true {
                do {
                    try await api.upload(
                        file: temp,
                        to: transfer.upload.url,
                        headers: transfer.upload.headers,
                        onProgress: onProgress
                    )
                    break
                } catch let error where !Retry.isFatal(error) {
                    attempt += 1
                    guard attempt <= 4, Date() < transfer.upload.expiresAt else { throw error }
                    onProgress(0)
                    try await Task.sleep(for: .seconds(Retry.delay(attempt: attempt)))
                }
            }
            try await api.completeTransfer(transferID: transfer.transferID, sealedHeader: sealedHeader.base64EncodedString())
        } catch {
            try? await api.cancelTransfer(transferID: transfer.transferID)
            throw error
        }
    }
}
