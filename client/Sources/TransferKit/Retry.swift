import Foundation

enum Retry {
    static func delay(attempt: Int) -> TimeInterval {
        min(60, pow(2, Double(attempt - 1)))
    }

    // Anything not named here is treated as retryable, including a 403 from the
    // storage host: the presigned URL only lives 15 minutes and a fresh one is
    // minted on the next attempt.
    static func isFatal(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let error = error as? TransferKitError {
            switch error {
            case .tampered, .badHeader, .badResponse, .gone, .expired: return true
            default: return false
            }
        }
        if let error = error as? URLError {
            // A certificate the machine will not trust, a disk it cannot write
            // to, or a response it cannot parse fails identically every time.
            // Retrying those for an hour only hides the real problem behind a
            // "connection lost" message that is not true.
            switch error.code {
            case .cancelled, .badURL, .unsupportedURL,
                 .secureConnectionFailed, .serverCertificateUntrusted,
                 .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .clientCertificateRejected,
                 .clientCertificateRequired,
                 .userAuthenticationRequired, .userCancelledAuthentication,
                 .cannotDecodeContentData, .cannotDecodeRawData, .cannotParseResponse,
                 .fileIsDirectory, .cannotWriteToFile, .noPermissionsToReadFile,
                 .dataLengthExceedsMaximum:
                return true
            default:
                return false
            }
        }
        return false
    }

    static func isOffline(_ error: any Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return error.code == .notConnectedToInternet
            || error.code == .networkConnectionLost
            || error.code == .cannotFindHost
            || error.code == .cannotConnectToHost
            || error.code == .dnsLookupFailed
    }
}
