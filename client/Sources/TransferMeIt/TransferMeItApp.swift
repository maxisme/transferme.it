import AppKit
import Observation
import SwiftUI

@main
struct TransferMeItApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    // The panel is the whole UI, so there is no scene to show — but `App`
    // demands one, and an empty Settings scene never opens a window.
    var body: some Scene {
        Settings {}
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        model.openPanel = { [weak self] in self?.showPanel() }

        popover.behavior = .transient
        let hosting = NSHostingController(rootView: ContentView().environment(model))
        // Without this the popover keeps its first measured height and clips the
        // panel when the offer section appears or disappears.
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        if let button = item.button {
            let drop = StatusItemDropView(frame: button.bounds)
            drop.autoresizingMask = [.width, .height]
            drop.onClick = { [weak self] in self?.toggle() }
            drop.onHover = { [weak self] hovering in self?.model.dragHovering = hovering }
            drop.onDrop = { [weak self] url in
                guard let self else { return }
                model.stagedFile = url
                showPanel()
            }
            button.addSubview(drop)
        }
        statusItem = item
        observeActivity()
    }

    // onChange fires before the model actually mutates, so re-read (and re-arm)
    // on the next turn of the main actor.
    private func observeActivity() {
        withObservationTracking {
            statusItem?.button?.image = Self.menuBarIcon(for: model.activity)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeActivity() }
        }
    }

    @objc private func toggle() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPanel()
        }
    }

    func showPanel() {
        guard let button = statusItem?.button else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    // The bundled PNG is absent when running the bare `swift build` binary, and a
    // status item with no image is invisible rather than obviously broken.
    private static let cloud: NSImage? = Bundle.main.url(forResource: "MenuBarIconTemplate", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }
        ?? NSImage(systemSymbolName: "cloud", accessibilityDescription: nil)

    // The mark is 1.67:1, so it eats nearly twice the width of the square system
    // icons at the same height — sized down to sit level with them.
    private static let iconHeight: CGFloat = 13
    private static let badgeSide: CGFloat = 11

    private static func menuBarIcon(for activity: AppModel.Activity) -> NSImage? {
        guard let cloud, cloud.size.height > 0 else { return nil }
        // The artwork is wide, not square, so the width follows from its own
        // aspect ratio; hardcoding a square would squash a replacement asset.
        let size = NSSize(
            width: (iconHeight * cloud.size.width / cloud.size.height).rounded(),
            height: iconHeight
        )
        let badge = badgeSymbol(for: activity).flatMap {
            NSImage(systemSymbolName: $0, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: badgeSide, weight: .black))
        }
        let image = NSImage(size: size, flipped: false) { rect in
            cloud.draw(in: rect)
            guard let badge else { return true }
            let badgeRect = NSRect(x: rect.maxX - badgeSide, y: 0.5, width: badgeSide, height: badgeSide)
            // Everything flattens to one tinted silhouette, so the badge only
            // reads if an oversized copy of it first knocks a gap in the cloud.
            badge.draw(in: badgeRect.insetBy(dx: -2, dy: -2), from: .zero, operation: .destinationOut, fraction: 1)
            badge.draw(in: badgeRect)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Transfer Me It"
        return image
    }

    private static func badgeSymbol(for activity: AppModel.Activity) -> String? {
        switch activity {
        case .idle: nil
        case .waiting: "circle.fill"
        case .uploading: "arrowtriangle.up.fill"
        case .downloading: "arrowtriangle.down.fill"
        case .dropTarget: "plus.circle.fill"
        }
    }
}
