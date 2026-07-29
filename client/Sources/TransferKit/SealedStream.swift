import Foundation
import CryptoKit

public enum SealedStream {

    public struct BodyResult: Sendable {
        public let fileKey: Data
        public let ciphertextSHA256: Data
        public let ciphertextSize: Int64
        public let plaintextSize: Int64
    }

    public struct Header: Sendable {
        public let fileKey: Data
        public let name: String
        public let size: Int64
        public let mtime: Date
    }

    private struct HeaderJSON: Codable {
        let v: Int
        let key: String
        let name: String
        let size: Int64
        let mtime: Int
        let z: Bool
    }

    private static let chunkSize = 1024 * 1024
    private static let tagSize = 16
    private static let headerInfo = Data("transfermeit/v1/header".utf8)
    private static let ciphersuite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly

    // Per-chunk nonce: 12 bytes, bytes 4..11 hold the big-endian chunk counter;
    // the final chunk additionally sets byte 0 to 0x80 so a dropped last frame
    // (which would leave a non-final chunk as the last one) cannot decrypt.
    private static func makeNonce(counter: UInt64, final: Bool) throws -> ChaChaPoly.Nonce {
        var bytes = [UInt8](repeating: 0, count: 12)
        withUnsafeBytes(of: counter.bigEndian) { raw in
            for k in 0..<8 { bytes[4 + k] = raw[k] }
        }
        if final { bytes[0] = 0x80 }
        return try ChaChaPoly.Nonce(data: Data(bytes))
    }

    private static func readFully(_ handle: FileHandle, count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let part = try handle.read(upToCount: count - data.count), !part.isEmpty else { break }
            data.append(part)
        }
        return data
    }

    public static func sealBody(input: URL, output: URL) throws -> BodyResult {
        let symKey = SymmetricKey(size: .bits256)
        let fileKeyData = symKey.withUnsafeBytes { Data($0) }

        let inHandle = try FileHandle(forReadingFrom: input)
        defer { try? inHandle.close() }
        FileManager.default.createFile(atPath: output.path, contents: nil)
        guard let outHandle = try? FileHandle(forWritingTo: output) else { throw TransferKitError.badResponse }
        defer { try? outHandle.close() }

        var hasher = SHA256()
        var plaintextSize: Int64 = 0
        var ciphertextSize: Int64 = 0
        var counter: UInt64 = 0

        // The loop body runs once even for empty input, producing exactly one
        // final frame of zero plaintext bytes.
        var current = try readFully(inHandle, count: chunkSize)
        repeat {
            let next = try readFully(inHandle, count: chunkSize)
            let isFinal = next.isEmpty
            let nonce = try makeNonce(counter: counter, final: isFinal)
            let box = try ChaChaPoly.seal(current, using: symKey, nonce: nonce)
            let frameBody = box.ciphertext + box.tag
            let lenData = withUnsafeBytes(of: UInt32(frameBody.count).bigEndian) { Data($0) }
            try outHandle.write(contentsOf: lenData)
            try outHandle.write(contentsOf: frameBody)
            hasher.update(data: lenData)
            hasher.update(data: frameBody)
            plaintextSize += Int64(current.count)
            ciphertextSize += Int64(lenData.count + frameBody.count)
            counter += 1
            current = next
        } while !current.isEmpty

        return BodyResult(
            fileKey: fileKeyData,
            ciphertextSHA256: Data(hasher.finalize()),
            ciphertextSize: ciphertextSize,
            plaintextSize: plaintextSize
        )
    }

    private static func tryOpen(ciphertext: Data, tag: Data, key: SymmetricKey, counter: UInt64, final: Bool) -> Data? {
        guard let nonce = try? makeNonce(counter: counter, final: final),
              let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag) else { return nil }
        return try? ChaChaPoly.open(box, using: key)
    }

    public static func openBody(input: URL, fileKey: Data, output: URL) throws {
        let key = SymmetricKey(data: fileKey)
        let inHandle = try FileHandle(forReadingFrom: input)
        defer { try? inHandle.close() }
        FileManager.default.createFile(atPath: output.path, contents: nil)
        guard let outHandle = try? FileHandle(forWritingTo: output) else { throw TransferKitError.badResponse }
        defer { try? outHandle.close() }

        var counter: UInt64 = 0
        while true {
            let lenData = try readFully(inHandle, count: 4)
            // Clean EOF at a frame boundary without ever decrypting a final-flagged
            // chunk means the stream was cut short.
            guard lenData.count == 4 else { throw TransferKitError.truncated }
            let frameLen = (Int(lenData[lenData.startIndex]) << 24)
                | (Int(lenData[lenData.startIndex + 1]) << 16)
                | (Int(lenData[lenData.startIndex + 2]) << 8)
                | Int(lenData[lenData.startIndex + 3])
            guard frameLen >= tagSize else { throw TransferKitError.tampered }
            let frame = try readFully(inHandle, count: frameLen)
            guard frame.count == frameLen else { throw TransferKitError.truncated }
            let ciphertext = Data(frame.prefix(frameLen - tagSize))
            let tag = Data(frame.suffix(tagSize))

            if let plain = tryOpen(ciphertext: ciphertext, tag: tag, key: key, counter: counter, final: false) {
                try outHandle.write(contentsOf: plain)
                counter += 1
                continue
            }
            if let plain = tryOpen(ciphertext: ciphertext, tag: tag, key: key, counter: counter, final: true) {
                try outHandle.write(contentsOf: plain)
                let trailing = try readFully(inHandle, count: 1)
                if !trailing.isEmpty { throw TransferKitError.tampered }
                return
            }
            throw TransferKitError.tampered
        }
    }

    public static func sealHeader(fileKey: Data, name: String, plaintextSize: Int64, mtime: Date, recipientPublicKey: Data) throws -> Data {
        let header = HeaderJSON(
            v: 1,
            key: fileKey.base64EncodedString(),
            name: name,
            size: plaintextSize,
            mtime: Int(mtime.timeIntervalSince1970),
            z: false
        )
        let headerJSON = try JSONEncoder().encode(header)
        do {
            let recipientKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipientPublicKey)
            var sender = try HPKE.Sender(recipientKey: recipientKey, ciphersuite: ciphersuite, info: headerInfo)
            let ciphertext = try sender.seal(headerJSON)
            return sender.encapsulatedKey + ciphertext
        } catch {
            throw TransferKitError.badHeader
        }
    }

    public static func openHeader(_ sealed: Data, privateKey: Curve25519.KeyAgreement.PrivateKey) throws -> Header {
        guard sealed.count > 32 else { throw TransferKitError.badHeader }
        let encapsulatedKey = Data(sealed.prefix(32))
        let ciphertext = Data(sealed.dropFirst(32))
        do {
            var recipient = try HPKE.Recipient(
                privateKey: privateKey,
                ciphersuite: ciphersuite,
                info: headerInfo,
                encapsulatedKey: encapsulatedKey
            )
            let headerJSON = try recipient.open(ciphertext)
            let header = try JSONDecoder().decode(HeaderJSON.self, from: headerJSON)
            guard header.v == 1, let keyData = Data(base64Encoded: header.key) else {
                throw TransferKitError.badHeader
            }
            return Header(
                fileKey: keyData,
                name: header.name,
                size: header.size,
                mtime: Date(timeIntervalSince1970: TimeInterval(header.mtime))
            )
        } catch let error as TransferKitError {
            throw error
        } catch {
            throw TransferKitError.badHeader
        }
    }
}
