import Testing
import Foundation
import CryptoKit
@testable import TransferKit

private func randomData(count: Int) -> Data {
    guard count > 0 else { return Data() }
    var data = Data(count: count)
    data.withUnsafeMutableBytes { buffer in
        if let base = buffer.baseAddress { arc4random_buf(base, count) }
    }
    return data
}

private func tempURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
}

private func sealFixture(size: Int) throws -> (input: URL, sealed: URL, output: URL, body: SealedStream.BodyResult) {
    let input = tempURL()
    let sealed = tempURL()
    let output = tempURL()
    try randomData(count: size).write(to: input)
    let body = try SealedStream.sealBody(input: input, output: sealed)
    return (input, sealed, output, body)
}

private func cleanup(_ urls: URL...) {
    for url in urls { try? FileManager.default.removeItem(at: url) }
}

@Suite struct WireFormatTests {

    private func roundTrip(size: Int) throws {
        let fixture = try sealFixture(size: size)
        defer { cleanup(fixture.input, fixture.sealed, fixture.output) }

        #expect(fixture.body.plaintextSize == Int64(size))
        let sealedBytes = try Data(contentsOf: fixture.sealed)
        #expect(fixture.body.ciphertextSize == Int64(sealedBytes.count))
        #expect(fixture.body.ciphertextSHA256 == Data(SHA256.hash(data: sealedBytes)))

        let recipient = Curve25519.KeyAgreement.PrivateKey()
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)
        let sealedHeader = try SealedStream.sealHeader(
            fileKey: fixture.body.fileKey,
            name: "payload.bin",
            plaintextSize: fixture.body.plaintextSize,
            mtime: mtime,
            recipientPublicKey: recipient.publicKey.rawRepresentation
        )
        let header = try SealedStream.openHeader(sealedHeader, privateKey: recipient)
        #expect(header.fileKey == fixture.body.fileKey)
        #expect(header.name == "payload.bin")
        #expect(header.size == Int64(size))
        #expect(Int(header.mtime.timeIntervalSince1970) == Int(mtime.timeIntervalSince1970))

        try SealedStream.openBody(input: fixture.sealed, fileKey: header.fileKey, output: fixture.output)
        let original = try Data(contentsOf: fixture.input)
        let roundtripped = try Data(contentsOf: fixture.output)
        #expect(roundtripped == original)
    }

    @Test func roundTripEmpty() throws {
        try roundTrip(size: 0)
    }

    @Test func roundTripOneMiB() throws {
        try roundTrip(size: 1024 * 1024)
    }

    @Test func roundTripTwoAndAHalfMiB() throws {
        try roundTrip(size: 2 * 1024 * 1024 + 512 * 1024)
    }

    @Test func flippedBitInBodyIsTampered() throws {
        let fixture = try sealFixture(size: 4096)
        defer { cleanup(fixture.input, fixture.sealed, fixture.output) }

        var sealedBytes = try Data(contentsOf: fixture.sealed)
        // Flip a bit well past the 4-byte length prefix, inside the ciphertext.
        let index = sealedBytes.count / 2
        sealedBytes[index] ^= 0x01
        try sealedBytes.write(to: fixture.sealed)

        #expect(throws: TransferKitError.tampered) {
            try SealedStream.openBody(input: fixture.sealed, fileKey: fixture.body.fileKey, output: fixture.output)
        }
    }

    @Test func droppedLastFrameIsTruncated() throws {
        // 2.5 MiB seals to three frames; dropping the final frame leaves the
        // stream ending on a non-final chunk.
        let fixture = try sealFixture(size: 2 * 1024 * 1024 + 512 * 1024)
        defer { cleanup(fixture.input, fixture.sealed, fixture.output) }

        let bytes = [UInt8](try Data(contentsOf: fixture.sealed))
        var offset = 0
        var lastFrameStart = 0
        while offset + 4 <= bytes.count {
            let length = (Int(bytes[offset]) << 24)
                | (Int(bytes[offset + 1]) << 16)
                | (Int(bytes[offset + 2]) << 8)
                | Int(bytes[offset + 3])
            lastFrameStart = offset
            offset += 4 + length
        }
        try Data(bytes.prefix(lastFrameStart)).write(to: fixture.sealed)

        #expect(throws: TransferKitError.truncated) {
            try SealedStream.openBody(input: fixture.sealed, fileKey: fixture.body.fileKey, output: fixture.output)
        }
    }

    @Test func wrongRecipientKeyFailsHeader() throws {
        let fixture = try sealFixture(size: 32)
        defer { cleanup(fixture.input, fixture.sealed, fixture.output) }

        let recipient = Curve25519.KeyAgreement.PrivateKey()
        let wrongRecipient = Curve25519.KeyAgreement.PrivateKey()
        let sealedHeader = try SealedStream.sealHeader(
            fileKey: fixture.body.fileKey,
            name: "payload.bin",
            plaintextSize: fixture.body.plaintextSize,
            mtime: Date(),
            recipientPublicKey: recipient.publicKey.rawRepresentation
        )

        #expect(throws: TransferKitError.badHeader) {
            _ = try SealedStream.openHeader(sealedHeader, privateKey: wrongRecipient)
        }
    }
}
