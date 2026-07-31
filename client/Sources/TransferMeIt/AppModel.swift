import Foundation
import Observation
import CryptoKit
import ServiceManagement
import TransferKit

@MainActor
@Observable
final class AppModel {
    enum Activity {
        case idle, waiting, uploading, downloading, dropTarget
    }

    var deviceReady = false
    var code: String?
    var codeExpiresAt: Date?
    var codeIssuedAt: Date?
    var inbox: [InboxItem] = []
    var sendProgress: Double?
    private(set) var receiveProgress: Double?
    private(set) var receiveStatus: String?
    private(set) var pending: [PendingDownload] = PendingDownload.load()
    private(set) var received: [ReceivedFile] = ReceivedFile.load()
    var lastSAS: String?
    var banner: String?
    var deviceID: String?
    var offerNames: [String: String] = [:]
    var stagedFile: URL?
    var dragHovering = false

    var saveLocation: String? = UserDefaults.standard.string(forKey: "saveLocation") {
        didSet {
            UserDefaults.standard.set(saveLocation, forKey: "saveLocation")
            if saveLocation == nil { autoDownload = false }
        }
    }

    // Without a fixed destination there is nowhere to put the file unattended,
    // so the two settings can never be on independently.
    var autoDownload: Bool = UserDefaults.standard.bool(forKey: "autoDownload") {
        didSet { UserDefaults.standard.set(autoDownload, forKey: "autoDownload") }
    }

    var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet { applyLaunchAtLogin() }
    }

    var serverURL: String = UserDefaults.standard.string(forKey: "serverURL") ?? "https://api.transferme.it" {
        didSet {
            UserDefaults.standard.set(serverURL, forKey: "serverURL")
            guard deviceReady else { return }
            // The identity belongs to the old server, so pointing at a new one
            // has to go through the same re-registration as a cold start.
            Task {
                makeClients()
                if await identityRejected() {
                    try? KeyStore().delete()
                    try? await register()
                    makeClients()
                }
                startRealtime()
                await issueCode()
                await refreshInbox()
            }
        }
    }

    @ObservationIgnored private var api: APIClient?
    @ObservationIgnored private var realtime: RealtimeClient?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var renewTask: Task<Void, Never>?
    @ObservationIgnored private var authToken: Data?
    @ObservationIgnored private var privateKey: Curve25519.KeyAgreement.PrivateKey?
    @ObservationIgnored private var started = false
    @ObservationIgnored private let notifier = TransferNotifier()
    @ObservationIgnored var openPanel: (() -> Void)?
    @ObservationIgnored private var seenOffers: Set<String> = []
    @ObservationIgnored private var downloads: [String: Task<Void, Never>] = [:]

    private let appVersion = "1.0"
    private let renewLeadTime: TimeInterval = 10 * 60
    private let renewRetryDelay: TimeInterval = 60
    private let renewMinDelay: TimeInterval = 30

    private var baseURL: URL {
        URL(string: serverURL) ?? URL(string: "http://localhost:8787")!
    }

    var activity: Activity {
        if dragHovering { return .dropTarget }
        if sendProgress != nil { return .uploading }
        if receiveProgress != nil { return .downloading }
        return inbox.isEmpty ? .idle : .waiting
    }

    init() {
        notifier.start(model: self)
        // A menu-bar app that isn't running receives nothing, so it opts in on
        // first launch — but only once, or turning it off would never stick.
        if !UserDefaults.standard.bool(forKey: "launchAtLoginConfigured") {
            UserDefaults.standard.set(true, forKey: "launchAtLoginConfigured")
            launchAtLogin = true
            applyLaunchAtLogin()
        }
        Task { await start() }
    }

    private func applyLaunchAtLogin() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        do {
            if launchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            banner = "Could not change the login setting."
        }
    }

    var downloadDirectory: URL {
        if let saveLocation { return URL(fileURLWithPath: saveLocation) }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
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
            makeClients()
            // A stored identity the server no longer knows — fresh backend,
            // wiped database, revoked token — would otherwise 401 forever.
            if await identityRejected() {
                try? KeyStore().delete()
                try await register()
                makeClients()
            }
            started = true
            deviceReady = true
            resumePending()
            await issueCode()
            await refreshInbox()
            startRealtime()
        } catch {
            banner = friendly(error)
        }
    }

    private func identityRejected() async -> Bool {
        guard let api else { return false }
        do {
            _ = try await api.inbox()
            return false
        } catch TransferKitError.server(_, let status) where status == 401 {
            return true
        } catch {
            return false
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
            codeIssuedAt = Date()
            // The tier decides the TTL and the free tier's is only 10 minutes, so
            // the lead time has to scale with the actual lifetime — a fixed lead
            // longer than the TTL would re-issue instantly in a loop.
            let lifetime = response.expiresAt.timeIntervalSinceNow
            let lead = min(renewLeadTime, lifetime / 2)
            scheduleRenewal(after: lifetime - lead)
        } catch {
            code = nil
            codeExpiresAt = nil
            codeIssuedAt = nil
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
            offerNames = Dictionary(uniqueKeysWithValues: inbox.map { ($0.transferID, decryptName($0)) })
            let fresh = inbox.filter { !seenOffers.contains($0.transferID) }
            seenOffers = Set(inbox.map(\.transferID))
            notifier.inboxChanged(inbox)
            guard !fresh.isEmpty else { return }
            if autoDownload, saveLocation != nil {
                for item in fresh { await accept(item) }
            } else {
                openPanel?()
            }
        } catch {
            banner = friendly(error)
        }
    }

    // The name lives in the HPKE-sealed header, so it only exists once decrypted;
    // an older server that omits the header leaves us with nothing to show.
    private func decryptName(_ item: InboxItem) -> String {
        guard let privateKey,
              let sealed = item.sealedHeader.flatMap({ Data(base64Encoded: $0) }),
              let header = try? SealedStream.openHeader(sealed, privateKey: privateKey)
        else { return "File" }
        return header.name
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
            try await Sender().send(
                file: url,
                toCode: recipient,
                api: api,
                onSAS: { sas in await MainActor.run { self.lastSAS = sas } },
                // Callbacks can land after the transfer finished and cleared the
                // progress, which would otherwise leave it stuck at 99%.
                onProgress: { fraction in
                    Task { @MainActor in if self.sendProgress != nil { self.sendProgress = fraction } }
                }
            )
            banner = "Sent."
        } catch {
            fail(error)
        }
    }

    // Accepting buys the user 24 hours, so the intent is written down before any
    // bytes move and the download is owned by a task, not by this call.
    func accept(_ item: InboxItem) async {
        guard downloads[item.transferID] == nil else { return }
        banner = nil
        let record = PendingDownload(
            transferID: item.transferID,
            name: offerNames[item.transferID] ?? "File",
            size: item.ciphertextSize,
            expiresAt: item.expiresAt
        )
        if !pending.contains(record) {
            pending.append(record)
            PendingDownload.save(pending)
        }
        startDownload(record)
    }

    private func resumePending() {
        let expired = pending.filter { $0.expiresAt <= Date() }
        for record in expired { try? FileManager.default.removeItem(at: record.partial) }
        if !expired.isEmpty {
            pending.removeAll { $0.expiresAt <= Date() }
            PendingDownload.save(pending)
            banner = expired.count == 1
                ? "\(expired[0].name) expired before it finished downloading."
                : "\(expired.count) transfers expired before they finished downloading."
            openPanel?()
        }
        for record in pending { startDownload(record) }
    }

    private func startDownload(_ record: PendingDownload) {
        guard let api, let privateKey, downloads[record.transferID] == nil else { return }
        receiveProgress = 0
        receiveStatus = "Starting"
        let directory = downloadDirectory
        downloads[record.transferID] = Task { @MainActor [weak self] in
            do {
                let result = try await Receiver().receive(
                    transferID: record.transferID,
                    api: api,
                    privateKey: privateKey,
                    saveInto: directory,
                    partial: record.partial,
                    deadline: record.expiresAt,
                    onPhase: { phase in Task { @MainActor in self?.apply(phase) } }
                )
                // The file appearing in the history list is the confirmation;
                // a banner that lingers under everything else is just noise.
                self?.recordReceived(result.savedTo)
                self?.banner = nil
                await self?.refreshInbox()
            } catch {
                self?.fail(error)
            }
            self?.finishDownload(record.transferID)
        }
    }

    private func apply(_ phase: ReceivePhase) {
        switch phase {
        case .downloading(let fraction):
            receiveProgress = fraction
            receiveStatus = "Downloading"
        case .retrying(let delay):
            receiveStatus = "Connection lost — retrying in \(Int(delay))s"
        case .offline(let delay):
            receiveStatus = "Waiting for network — retrying in \(Int(delay))s"
        case .verifying:
            receiveStatus = "Verifying"
        }
    }

    private func finishDownload(_ transferID: String) {
        downloads[transferID] = nil
        pending.removeAll { $0.transferID == transferID }
        PendingDownload.save(pending)
        if downloads.isEmpty {
            receiveProgress = nil
            receiveStatus = nil
        }
    }

    // A transfer can fail long after the panel was dismissed, and a banner
    // nobody is looking at is the same as no error at all.
    private func fail(_ error: Error) {
        banner = friendly(error)
        openPanel?()
    }

    private func recordReceived(_ url: URL) {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)??.int64Value
        received.insert(
            ReceivedFile(name: url.lastPathComponent, path: url.path, size: size ?? 0, receivedAt: Date()),
            at: 0
        )
        ReceivedFile.save(received)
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
        for task in downloads.values { task.cancel() }
        downloads = [:]
        try? KeyStore().delete()
        authToken = nil
        privateKey = nil
        deviceID = nil
        api = nil
        realtime = nil
        deviceReady = false
        code = nil
        codeExpiresAt = nil
        codeIssuedAt = nil
        inbox = []
        offerNames = [:]
        lastSAS = nil
        sendProgress = nil
        receiveProgress = nil
        receiveStatus = nil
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
        case .gone: return "That transfer is no longer available."
        case .expired: return "The transfer expired before it finished."
        case .server(let code, let status): return "Server error \(status) (\(code))."
        case .keychain(let status): return "Keychain error (\(status))."
        }
    }
}
