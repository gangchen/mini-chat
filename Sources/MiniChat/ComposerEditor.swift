import AppKit
import MiniChatCore
import SwiftUI
import UniformTypeIdentifiers

enum ComposerPasteboard {
    private static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.gif.identifier),
        .init(UTType.webP.identifier), .init(UTType.heic.identifier)
    ]
    static let types: [NSPasteboard.PasteboardType] = [.fileURL] + imageTypes

    static func canReadAttachments(from board: NSPasteboard) -> Bool {
        board.types?.contains(where: isAttachmentType) == true
    }

    static func isAttachmentType(_ type: NSPasteboard.PasteboardType) -> Bool {
        type == .fileURL || UTType(type.rawValue)?.conforms(to: .image) == true
    }

    static func sources(from board: NSPasteboard) -> [AttachmentSource] {
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])?
            .compactMap { $0 as? URL }.filter(\.isFileURL) ?? []
        if !files.isEmpty { return files.map(AttachmentSource.file) }
        return (board.pasteboardItems ?? []).compactMap { item in
            let otherFormats = item.types.filter { !types.contains($0) && isAttachmentType($0) }
            return (imageTypes + otherFormats).lazy.compactMap { item.data(forType: $0) }
                .first(where: { !$0.isEmpty }).map(AttachmentSource.image)
        }
    }
}

struct ComposerEditor: NSViewRepresentable {
    @Binding var text: String
    let compact: Bool
    @Binding var focusRequested: Bool
    let onFocus: () -> Void
    let onSend: () -> Void
    var onAttachments: ([AttachmentSource]) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = InputScrollView()
        scroll.scrollerStyle = .overlay
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.registerForDraggedTypes(ComposerPasteboard.types)

        let editor = InputView(frame: .zero)
        editor.delegate = context.coordinator
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.font = .systemFont(ofSize: NSFont.systemFontSize)
        editor.textColor = .labelColor
        editor.insertionPointColor = .labelColor
        editor.drawsBackground = false
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.autoresizingMask = [.width]
        editor.textContainerInset = NSSize(width: 6, height: 7)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        editor.setAccessibilityLabel("发给 Mac mini 上的 Codex")
        editor.setAccessibilityHelp("回车发送，Shift 加回车换行，可粘贴图片或拖入本地文件")
        editor.registerForDraggedTypes(Array(Set(editor.registeredDraggedTypes + ComposerPasteboard.types)))
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? InputView else { return }
        context.coordinator.parent = self
        editor.onFocus = onFocus
        editor.onAttachments = onAttachments
        (scroll as? InputScrollView)?.onAttachments = onAttachments
        if focusRequested {
            DispatchQueue.main.async { [weak editor] in
                guard focusRequested, let editor, let window = editor.window else { return }
                focusRequested = false
                editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
                window.makeFirstResponder(editor)
            }
        }
        if editor.string != text, !editor.hasMarkedText() {
            let selection = editor.selectedRange()
            editor.string = text
            let length = (text as NSString).length
            let start = min(selection.location, length)
            editor.setSelectedRange(NSRange(location: start, length: min(selection.length, length - start)))
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard compact, let width = proposal.width, width.isFinite,
              let editor = nsView.documentView as? NSTextView, let font = editor.font else { return nil }
        let inset = editor.textContainerInset
        let padding = editor.textContainer?.lineFragmentPadding ?? 0
        let available = max(1, width - 2 * (inset.width + padding))
        let sample = text.hasSuffix("\n") ? text + " " : text
        let bounds = (sample as NSString).boundingRect(with: CGSize(width: available, height: 76),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        return CGSize(width: width, height: min(76, max(30, ceil(bounds.height) + 2 * inset.height)))
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        if let editor = scroll.documentView as? InputView {
            editor.onFocus = nil
            editor.onAttachments = nil
            editor.delegate = nil
        }
        (scroll as? InputScrollView)?.onAttachments = nil
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerEditor

        init(_ parent: ComposerEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            parent.text = editor.string
        }

        func textView(_ editor: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.insertNewline(_:)),
                  let event = NSApp.currentEvent, event.type == .keyDown,
                  [36, 76].contains(event.keyCode), !editor.hasMarkedText(),
                  (editor as? InputView)?.startedKeyWithMarkedText != true else { return false }
            let modifiers = event.modifierFlags.intersection([.shift, .control, .option])
            guard modifiers.isEmpty else { return false }
            if parent.text != editor.string { parent.text = editor.string }
            parent.onSend()
            return true
        }
    }

    private final class InputView: NSTextView {
        var onFocus: (() -> Void)?
        var onAttachments: (([AttachmentSource]) -> Void)?
        private(set) var startedKeyWithMarkedText = false

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard string.isEmpty else { return }
            let origin = textContainerOrigin
            ("发给 Codex" as NSString).draw(
                at: NSPoint(x: origin.x + (textContainer?.lineFragmentPadding ?? 0), y: origin.y),
                withAttributes: [.font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
                                 .foregroundColor: NSColor.placeholderTextColor]
            )
        }

        override func keyDown(with event: NSEvent) {
            startedKeyWithMarkedText = hasMarkedText()
            defer { startedKeyWithMarkedText = false }
            super.keyDown(with: event)
        }

        override func paste(_ sender: Any?) {
            if !receiveAttachments(from: .general) { super.paste(sender) }
        }

        override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
            ComposerPasteboard.types + super.readablePasteboardTypes.filter { !ComposerPasteboard.types.contains($0) }
        }

        private var canPasteAttachments: Bool {
            isEditable && onAttachments != nil && ComposerPasteboard.canReadAttachments(from: .general)
        }

        override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            if menuItem.action == #selector(paste(_:)), canPasteAttachments { return true }
            return super.validateMenuItem(menuItem)
        }

        override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            if item.action == #selector(paste(_:)), canPasteAttachments { return true }
            return super.validateUserInterfaceItem(item)
        }

        override func readSelection(from board: NSPasteboard) -> Bool {
            receiveAttachments(from: board) || super.readSelection(from: board)
        }

        override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            if ComposerPasteboard.isAttachmentType(type), receiveAttachments(from: board) { return true }
            return super.readSelection(from: board, type: type)
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            if sender.draggingPasteboard.availableType(from: ComposerPasteboard.types) != nil { return .copy }
            return super.draggingEntered(sender)
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            if sender.draggingPasteboard.availableType(from: ComposerPasteboard.types) != nil { return .copy }
            return super.draggingUpdated(sender)
        }

        override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            if sender.draggingPasteboard.availableType(from: ComposerPasteboard.types) != nil { return true }
            return super.prepareForDragOperation(sender)
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            receiveAttachments(from: sender.draggingPasteboard) || super.performDragOperation(sender)
        }

        private func receiveAttachments(from board: NSPasteboard) -> Bool {
            guard isEditable, let onAttachments else { return false }
            let sources = ComposerPasteboard.sources(from: board)
            guard !sources.isEmpty else { return false }
            onAttachments(sources)
            return true
        }

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted {
                Task { @MainActor [weak self] in
                    guard let self, window?.firstResponder === self else { return }
                    onFocus?()
                }
            }
            return accepted
        }
    }

    private final class InputScrollView: NSScrollView {
        var onAttachments: (([AttachmentSource]) -> Void)?

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            sender.draggingPasteboard.availableType(from: ComposerPasteboard.types) == nil ? [] : .copy
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }

        override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            sender.draggingPasteboard.availableType(from: ComposerPasteboard.types) != nil
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            let sources = ComposerPasteboard.sources(from: sender.draggingPasteboard)
            guard let onAttachments, !sources.isEmpty else { return false }
            onAttachments(sources)
            return true
        }
    }
}
