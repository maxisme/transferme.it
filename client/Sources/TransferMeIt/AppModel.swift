import Foundation
import Observation
import CryptoKit
import TransferKit

@MainActor
@Observable
final class AppModel {
    var deviceReady = false
    var code: String?
    var codeExpiresAt: Date?
    var inbox: [InboxItem] = []
    var sendProgress: Double?
    var lastSAS: String?
    var banner: String?
    var deviceID: String?

    var serverURL: String = UserDefaults.standard.string(forKey: "serverURL") ?? "http://localhost:8080" {
        didSet {
            UserDefaults.standard.set(serverURL, forKey: "serverURL")
            guard deviceReady else { return }
            makeClients()
            startRealtime()
            Task { await issueCode(); await refreshInbox() }
        }
    }

    @ObservationIgnored private var api: APIClient?
    @ObservationIgnored private var realtime: RealtimeClient?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var renewTask: Task<Void, Never>?
    @ObservationIgnored private var authToken: Data?
    @ObservationIgnored private var privateKey: Curve25519.KeyAgreement.PrivateKey?
    @ObservationIgnored private var started = false

    private let appVersion = "1.0"
    private let renewLeadTime: TimeInterval = 10 * 60
    private let renewRetryDelay: TimeInterval = 60
    private let renewMinDelay: TimeInterval = 30

    private var baseURL: URL {
        URL(string: serverURL) ?? URL(string: "http://localhost:8080")!
    }

    init() {
        Task { await start() }
    }

    func start() async {
        guard !started else { return }
        do {
            let store = try KeyStore.load()
            if let token = store.authToken, let key = store.sealPrivateKey, let id = store.deviceID {
                authToken = token
                privateKey = key
                deviceID = id
            } else {
                try await register()
            }
            started = true
            deviceReady = true
            makeClients()
            await issueCode()
            await refreshInbox()
            startRealtime()
        } catch {
            banner = friendly(error)
        }
    }

    private func register() async throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let unauthed = APIClient(baseURL: baseURL, token: nil)
        let registration = try await unauthed.registerDevice(
            sealPublicKey: key.publicKey.rawRepresentation,
            appVersion: appVersion
        )
        var store = KeyStore()
        store.authToken = registration.authToken
        store.sealPrivateKey = key
        store.deviceID = registration.deviceID
        try store.save()

        authToken = registration.authToken
        privateKey = key
        deviceID = registration.deviceID
    }

    private func makeClients() {
        api = APIClient(baseURL: baseURL, token: authToken)
        realtime = RealtimeClient(baseURL: baseURL, token: authToken)
    }

    private func startRealtime() {
        guard let realtime else { return }
        eventTask?.cancel()
        eventTask = Task { @MainActor [weak self] in
            for await event in await realtime.events() {
                guard let self else { return }
                switch event {
                case .message(let type, _):
                    switch type {
                    case "transfer.declined":
                        self.banner = "Your transfer was declined."
                    case "transfer.completed":
                        self.banner = "Your transfer was collected."
                        await self.refreshInbox()
                    case "transfer.offered":
                        await self.refreshInbox()
                    default:
                        break
                    }
                case .reconnected:
                    await self.refreshInbox()
                }
            }
        }
    }

    func issueCode() async {
        guard let api else { return }
        do {
            let response = try await api.createCode(kind: "rotating")
            code = response.code
            codeExpiresAt = response.expiresAt
            // The tier decides the TTL and the free tier's is only 10 minutes, so
            // the lead time has to scale with the actual lifetime — a fixed lead
            // longer than the TTL would re-issue instantly in a loop.
            let lifetime = response.expiresAt.timeIntervalSinceNow
            let lead = min(renewLeadTime, lifetime / 2)
            scheduleRenewal(after: lifetime - lead)
        } catch {
            code = nil
            codeExpiresAt = nil
            banner = friendly(error)
            scheduleRenewal(after: renewRetryDelay)
        }
    }

    // Rotate before the code actually dies. The server keeps the old code alive
    // until its own expiry, so a code already shared with someone still works
    // through the overlap.
    private func scheduleRenewal(after delay: TimeInterval) {
        renewTask?.cancel()
        let sleepFor = max(renewMinDelay, delay)
        renewTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(sleepFor))
            guard !Task.isCancelled, let self else { return }
            await self.issueCode()
        }
    }

    func refreshInbox() async {
        guard let api else { return }
        do {
            inbox = try await api.inbox().transfers
        } catch {
            banner = friendly(error)
        }
    }

    func send(url: URL, to recipientCode: String) async {
        guard let api else { return }
        let recipient = recipientCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recipient.isEmpty else {
            banner = "Enter the recipient's code first."
            return
        }
        banner = nil
        lastSAS = nil
        sendProgress = 0
        defer { sendProgress = nil }
        do {
            try await Sender().send(file: url, toCode: recipient, api: api) { sas in
                await MainActor.run { self.lastSAS = sas }
            }
            banner = "Sent."
        } catch {
            banner = friendly(error)
        }
    }

    func accept(_ item: InboxItem) async {
        guard let api, let privateKey else { return }
        banner = nil
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        do {
            let result = try await Receiver().receive(
                transferID: item.transferID,
                api: api,
                privateKey: privateKey,
                saveInto: downloads
            )
            lastSAS = result.sas
            banner = "Saved \(result.savedTo.lastPathComponent)"
            await refreshInbox()
        } catch {
            banner = friendly(error)
        }
    }

    func decline(_ item: InboxItem) async {
        guard let api else { return }
        do {
            try await api.decline(transferID: item.transferID)
            await refreshInbox()
        } catch {
            banner = friendly(error)
        }
    }

    func resetDevice() {
        eventTask?.cancel()
        eventTask = nil
        renewTask?.cancel()
        renewTask = nil
        try? KeyStore().delete()
        authToken = nil
        privateKey = nil
        deviceID = nil
        api = nil
        realtime = nil
        deviceReady = false
        code = nil
        codeExpiresAt = nil
        inbox = []
        lastSAS = nil
        sendProgress = nil
        started = false
        banner = "Device reset — registering again."
        Task { await start() }
    }

    private func friendly(_ error: Error) -> String {
        guard let error = error as? TransferKitError else { return error.localizedDescription }
        switch error {
        case .truncated: return "Transfer was incomplete."
        case .tampered: return "Verification failed — the file may be corrupted."
        case .badHeader: return "Could not read the secure header."
        case .badResponse: return "Unexpected response from the server."
        case .server(let code, let status): return "Server error \(status) (\(code))."
        case .keychain(let status): return "Keychain error (\(status))."
        }
    }
}
