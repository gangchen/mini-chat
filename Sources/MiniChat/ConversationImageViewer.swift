import AppKit
import ImageIO
import MiniChatCore
import SwiftUI
import UniformTypeIdentifiers

enum ConversationImageAction {
    case copy, save

    @MainActor
    func run(on original: ConversationImage.Original, name: String) async throws {
        switch self {
        case .copy:
            try await Self.copy(original, to: .general)
        case .save:
            let panel = NSSavePanel()
            panel.allowedContentTypes = [original.contentType]
            panel.nameFieldStringValue = original.fileName(suggested: name)
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try original.data.write(to: url, options: .atomic)
        }
    }

    @MainActor
    static func copy(_ original: ConversationImage.Original, to pasteboard: NSPasteboard) async throws {
        let item = NSPasteboardItem()
        let type = NSPasteboard.PasteboardType(original.contentType.identifier)
        item.setData(original.data, forType: type)
        if type != .png, type != .tiff {
            let fallback = try await Task.detached(priority: .userInitiated) {
                let bitmap = try original.render()
                let buffer = NSMutableData()
                guard let writer = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil) else {
                    throw ClientError.invalid("无法准备可粘贴的图片。")
                }
                CGImageDestinationAddImage(writer, bitmap, nil)
                guard CGImageDestinationFinalize(writer) else { throw ClientError.invalid("无法复制图片。") }
                return buffer as Data
            }.value
            item.setData(fallback, forType: .png)
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { throw ClientError.invalid("无法写入剪贴板。") }
    }
}

@MainActor
private final class ImageViewerState: ObservableObject {
    @Published var original: ConversationImage.Original?
    @Published var image: CGImage?
    @Published var scale: CGFloat?
    @Published var error: String?
    @Published var isPerformingAction = false
}

@MainActor
struct ConversationImageViewer: View {
    let name: String
    let loadOriginal: () async throws -> ConversationImage.Original
    @Environment(\.dismiss) private var dismiss
    @StateObject private var state = ImageViewerState()
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        GeometryReader { space in
            let fitScale = fit(in: space.size)
            let scale = state.scale ?? fitScale
            VStack(spacing: 0) {
                toolbar(scale: scale, fitScale: fitScale)
                Divider()
                if let image = state.image {
                    canvas(image, scale: scale, fitScale: fitScale)
                } else if let error = state.error {
                    ContentUnavailableView("无法查看原图", systemImage: "photo", description: Text(error))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView("正在读取原图…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let error = state.error, state.image != nil {
                    Text(error).font(.caption).foregroundStyle(.orange).padding(8)
                }
            }
        }
        .frame(minWidth: 760, idealWidth: 880, minHeight: 520, idealHeight: 640)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await showOriginal() }
    }

    private func toolbar(scale: CGFloat, fitScale: CGFloat) -> some View {
        HStack(spacing: 8) {
            Text(state.original?.fileName(suggested: name) ?? name)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            Button { state.scale = clamped(scale / 1.25, fitScale: fitScale) } label: {
                Image(systemName: "minus")
            }.help("缩小")
            Text("\(Int((scale * 100).rounded()))%").monospacedDigit().frame(minWidth: 40)
            Button { state.scale = clamped(scale * 1.25, fitScale: fitScale) } label: {
                Image(systemName: "plus")
            }.help("放大")
            Button("适合窗口") { state.scale = nil }
            Button("原始大小") { state.scale = 1 }
            Button("复制图片") { perform(.copy) }.keyboardShortcut("c", modifiers: .command)
                .disabled(state.original == nil || state.isPerformingAction)
            Button("保存原图…") { perform(.save) }.keyboardShortcut("s", modifiers: .command)
                .disabled(state.original == nil || state.isPerformingAction)
            Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(12)
    }

    private func canvas(_ image: CGImage, scale: CGFloat, fitScale: CGFloat) -> some View {
        GeometryReader { viewport in
            let zoom = clamped(scale * magnification, fitScale: fitScale)
            ScrollView([.horizontal, .vertical]) {
                Image(image, scale: 1, label: Text(verbatim: name))
                    .resizable()
                    .frame(width: CGFloat(image.width) * zoom, height: CGFloat(image.height) * zoom)
                    .frame(minWidth: viewport.size.width, minHeight: viewport.size.height)
            }
            .defaultScrollAnchor(.center)
            .simultaneousGesture(MagnifyGesture()
                .updating($magnification) { change, value, _ in value = change.magnification }
                .onEnded { change in state.scale = clamped(scale * change.magnification, fitScale: fitScale) })
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func fit(in size: CGSize) -> CGFloat {
        guard let image = state.image else { return 1 }
        return min(1, max(1, size.width - 24) / CGFloat(image.width),
                   max(1, size.height - 72) / CGFloat(image.height))
    }

    private func clamped(_ scale: CGFloat, fitScale: CGFloat) -> CGFloat {
        min(8, max(min(fitScale, 0.1), scale))
    }

    private func showOriginal() async {
        do {
            let original = try await loadOriginal()
            state.original = original
            let bitmap = try await Task.detached(priority: .userInitiated) { try original.render() }.value
            try Task.checkCancellation()
            state.image = bitmap
        } catch is CancellationError {
            return
        } catch {
            state.error = error.localizedDescription
        }
    }

    private func perform(_ action: ConversationImageAction) {
        guard let original = state.original else { return }
        state.isPerformingAction = true
        Task {
            defer { state.isPerformingAction = false }
            do {
                try await action.run(on: original, name: name)
                if state.image != nil { state.error = nil }
            } catch {
                state.error = error.localizedDescription
            }
        }
    }
}
