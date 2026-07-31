import AppKit
import UserNotifications
import TransferKit

@MainActor
final class TransferNotifier: NSObject, UNUserNotificationCenterDelegate {
    private static let category = "transfer.offered"
    private static let acceptAction = "accept"
    private static let declineAction = "decline"

    private weak var model: AppModel?
    private var authorized = false
    private var notified: Set<String> = []

    // UNUserNotificationCenter.current() traps when the process has no bundle,
    // which is exactly what `swift build`'s bare binary is.
    private var available: Bool { Bundle.main.bundleIdentifier != nil }

    func start(model: AppModel) {
        guard available else { return }
        self.model = model
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.category,
                actions: [
                    UNNotificationAction(identifier: Self.acceptAction, title: "Accept"),
                    UNNotificationAction(identifier: Self.declineAction, title: "Decline", options: [.destructive]),
                ],
                intentIdentifiers: []
            )
        ])
        Task {
            authorized = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        }
    }

    func inboxChanged(_ inbox: [InboxItem]) {
        // Only record what was actually shown, so an inbox that arrives before
        // the authorization answer is still notified on the next refresh.
        guard available, authorized else { return }
        let fresh = inbox.filter { !notified.contains($0.transferID) }
        notified = Set(inbox.map(\.transferID))
        for item in fresh {
            post(item)
        }
    }

    private func post(_ item: InboxItem) {
        let content = UNMutableNotificationContent()
        content.title = "Incoming file"
        let name = model?.offerNames[item.transferID] ?? "File"
        content.body = "\(name) — \(item.ciphertextSize.formatted(.byteCount(style: .file))) — safety words: \(item.sas)"
        content.sound = .default
        content.categoryIdentifier = Self.category
        content.userInfo = ["transfer_id": item.transferID]
        let request = UNNotificationRequest(identifier: item.transferID, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // The delegate protocol is not main-actor isolated and its arguments are not
    // Sendable, so these hop over with plain strings rather than the objects.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let action = response.actionIdentifier
        let transferID = response.notification.request.content.userInfo["transfer_id"] as? String
        completionHandler()
        Task { @MainActor in
            await handle(action: action, transferID: transferID)
        }
    }

    private func handle(action: String, transferID: String?) async {
        guard let model, let item = model.inbox.first(where: { $0.transferID == transferID }) else {
            openPanel()
            return
        }
        switch action {
        case Self.acceptAction:
            await model.accept(item)
        case Self.declineAction:
            await model.decline(item)
        default:
            openPanel()
        }
    }

    private func openPanel() {
        model?.openPanel?()
    }
}
