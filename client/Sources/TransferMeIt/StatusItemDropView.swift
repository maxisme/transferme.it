import AppKit
import UniformTypeIdentifiers

// NSStatusBarButton cannot be subclassed in place, so drops are taken by a
// transparent view laid over it. It has to forward clicks itself: covering the
// button would otherwise swallow every press.
final class StatusItemDropView: NSView {
    var onDrop: ((URL) -> Void)?
    var onClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?

    private var accepting = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        accepting = url(from: sender) != nil
        // The icon badge is what tells you it is a drop target at all.
        if accepting { onHover?(true) }
        return accepting ? .copy : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onHover?(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onHover?(false)
        guard let url = url(from: sender) else { return false }
        onDrop?(url)
        return true
    }

    private func url(from sender: any NSDraggingInfo) -> URL? {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self])
            .flatMap { $0.first as? URL }
            .flatMap { $0.isFileURL ? $0 : nil }
    }
}
