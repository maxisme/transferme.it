import Foundation

struct PendingDownload: Codable, Identifiable, Hashable {
    var transferID: String
    var name: String
    var size: Int64
    var expiresAt: Date

    var id: String { transferID }

    // The id comes from the server, so it must not be able to steer the partial
    // file out of our own directory.
    var partial: URL {
        let safe = transferID.replacingOccurrences(of: "/", with: "_")
        return PendingDownload.partialsURL.appendingPathComponent(safe)
    }
}

extension PendingDownload {
    private static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("TransferMeIt")
    }()

    static let partialsURL = directory.appendingPathComponent("partials")
    private static let storeURL = directory.appendingPathComponent("pending.json")

    static func load() -> [PendingDownload] {
        guard let data = try? Data(contentsOf: storeURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([PendingDownload].self, from: data)) ?? []
    }

    static func save(_ downloads: [PendingDownload]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(downloads) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: storeURL, options: .atomic)
    }
}
