import Foundation

public enum TransferKitError: Error, Equatable, Sendable {
    case truncated
    case tampered
    case badHeader
    case badResponse
    case gone
    case expired
    case server(code: String, status: Int)
    case keychain(OSStatus)
}
