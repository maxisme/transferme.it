import Foundation

struct RegisterDeviceRequest: Encodable {
    let sealPubkey: String
    let platform: String
    let appVersion: String
    enum CodingKeys: String, CodingKey {
        case sealPubkey = "seal_pubkey"
        case platform
        case appVersion = "app_version"
    }
}

struct RegisterDeviceResponse: Decodable {
    let deviceID: String
    let authToken: String
    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case authToken = "auth_token"
    }
}

public struct DeviceRegistration: Sendable {
    public let deviceID: String
    public let authToken: Data
}

struct CreateCodeRequest: Encodable {
    let kind: String
}

public struct CreateCodeResponse: Decodable, Sendable {
    public let code: String
    public let kind: String
    public let expiresAt: Date
    enum CodingKeys: String, CodingKey {
        case code
        case kind
        case expiresAt = "expires_at"
    }
}

struct CreateTransferRequest: Encodable {
    let recipientCode: String
    let ciphertextSize: Int64
    let ciphertextSHA256: String
    enum CodingKeys: String, CodingKey {
        case recipientCode = "recipient_code"
        case ciphertextSize = "ciphertext_size"
        case ciphertextSHA256 = "ciphertext_sha256"
    }
}

public struct UploadInstructions: Decodable, Sendable {
    public let url: String
    public let method: String
    public let headers: [String: String]
    public let expiresAt: Date
    enum CodingKeys: String, CodingKey {
        case url
        case method
        case headers
        case expiresAt = "expires_at"
    }
}

public struct CreateTransferResponse: Decodable, Sendable {
    public let transferID: String
    public let recipientSealPubkey: String
    public let sas: String
    public let expiresAt: Date
    public let upload: UploadInstructions
    enum CodingKeys: String, CodingKey {
        case transferID = "transfer_id"
        case recipientSealPubkey = "recipient_seal_pubkey"
        case sas
        case expiresAt = "expires_at"
        case upload
    }
}

struct CompleteTransferRequest: Encodable {
    let sealedHeader: String
    enum CodingKeys: String, CodingKey {
        case sealedHeader = "sealed_header"
    }
}

public struct InboxItem: Decodable, Sendable, Identifiable {
    public let transferID: String
    public let ciphertextSize: Int64
    public let sealedHeader: String?
    public let sas: String
    public let createdAt: Date
    public let expiresAt: Date
    public var id: String { transferID }
    enum CodingKeys: String, CodingKey {
        case transferID = "transfer_id"
        case ciphertextSize = "ciphertext_size"
        case sealedHeader = "sealed_header"
        case sas
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }
}

public struct InboxResponse: Decodable, Sendable {
    public let transfers: [InboxItem]
}

public struct DownloadInstructions: Decodable, Sendable {
    public let url: String
    public let expiresAt: Date
    enum CodingKeys: String, CodingKey {
        case url
        case expiresAt = "expires_at"
    }
}

public struct AcceptTransferResponse: Decodable, Sendable {
    public let sealedHeader: String
    public let ciphertextSHA256: String
    public let ciphertextSize: Int64
    public let sas: String
    public let download: DownloadInstructions
    enum CodingKeys: String, CodingKey {
        case sealedHeader = "sealed_header"
        case ciphertextSHA256 = "ciphertext_sha256"
        case ciphertextSize = "ciphertext_size"
        case sas
        case download
    }
}

struct ServerError: Decodable {
    let error: String
    let message: String
}
