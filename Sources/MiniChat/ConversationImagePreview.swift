import MiniChatCore
import SwiftUI

struct ConversationImageContext: Equatable {
    let host: HostProfile
    let project: String
    let messageID: String
    let online: Bool

    @MainActor
    func preview(_ image: ConversationImage) -> some View {
        ConversationImagePreview(image: image, context: self)
            .id(Target(host: host, project: project, source: image.source))
    }

    private struct Target: Hashable {
        let host: HostProfile
        let project: String
        let source: ConversationImage.Source
    }
}

@MainActor
private final class ImagePreviewState: ObservableObject {
    let cacheID = UUID()
    @Published var thumbnail: CGImage?
    @Published var error: String?
    @Published var allowWebLoad = false
    @Published var attempt = 0
    @Published var showsViewer = false
    @Published var isPerformingAction = false
    @Published var actionError: String?
}

private final class CachedConversationImage {
    let original: ConversationImage.Original
    let thumbnail: CGImage

    init(original: ConversationImage.Original, thumbnail: CGImage) {
        self.original = original
        self.thumbnail = thumbnail
    }

    var bytes: Int { original.data.count + thumbnail.bytesPerRow * thumbnail.height }
}

@MainActor
private struct ConversationImagePreview: View {
    let image: ConversationImage
    let context: ConversationImageContext
    @StateObject private var preview = ImagePreviewState()

    private static let cache: NSCache<NSString, CachedConversationImage> = {
        let cache = NSCache<NSString, CachedConversationImage>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let thumbnail = preview.thumbnail {
                let aspect = CGFloat(thumbnail.width) / CGFloat(thumbnail.height)
                Button { preview.showsViewer = true } label: {
                    Image(thumbnail, scale: 1, label: Text(verbatim: image.name))
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: min(580, CGFloat(thumbnail.width), 360 * aspect), alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .help("点击放大图片")
                .accessibilityHint("打开原图预览")
                .contextMenu {
                    Button("查看原图") { preview.showsViewer = true }
                    Button("复制图片") { perform(.copy) }.disabled(preview.isPerformingAction)
                    Button("保存原图…") { perform(.save) }.disabled(preview.isPerformingAction)
                }
            } else {
                Label(image.name, systemImage: "photo").lineLimit(2).foregroundStyle(.secondary)
                if let error = preview.error {
                    Text(error).textSelection(.enabled).foregroundStyle(.secondary)
                    if image.source != .unavailable {
                        Button("重试") { preview.attempt += 1 }.buttonStyle(.link)
                    }
                } else if requiresWebConsent {
                    Button("加载网页图片") { preview.allowWebLoad = true }.buttonStyle(.link)
                } else if !ready {
                    Text("连接 Mac mini 后加载").foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel("正在加载图片")
                }
            }
        }
        .font(.caption)
        .task(id: Request(ready: ready, attempt: preview.attempt)) { await load() }
        .sheet(isPresented: $preview.showsViewer) {
            ConversationImageViewer(name: image.name) { try await original() }
        }
        .alert("无法处理图片", isPresented: Binding(
            get: { preview.actionError != nil },
            set: { if !$0 { preview.actionError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(preview.actionError ?? "")
        }
    }

    private struct Request: Equatable {
        let ready: Bool
        let attempt: Int
    }

    private var requiresWebConsent: Bool {
        if case .web = image.source { return !preview.allowWebLoad }
        return false
    }

    private var ready: Bool {
        if case .remote = image.source { return context.online }
        return !requiresWebConsent
    }

    private var cacheKey: NSString {
        guard case .remote(let path) = image.source else { return preview.cacheID.uuidString as NSString }
        let host = context.host
        return "\(host.user)@\(host.address):\(host.port)\0\(host.socketPath)\0\(context.project)\0\(context.messageID)\0\(path)" as NSString
    }

    private func load() async {
        guard preview.thumbnail == nil else { return }
        preview.error = nil
        guard ready || Self.cache.object(forKey: cacheKey) != nil else { return }
        do {
            _ = try await original()
        } catch {
            if !Task.isCancelled { preview.error = error.localizedDescription }
        }
    }

    private func original() async throws -> ConversationImage.Original {
        let key = cacheKey
        if let cached = Self.cache.object(forKey: key) {
            preview.thumbnail = cached.thumbnail
            return cached.original
        }
        guard ready else {
            throw ClientError.connection(requiresWebConsent ? "请先加载网页图片。" : "请连接 Mac mini 后读取原图。")
        }
        let loaded = try await image.loadPreview(using: context.host, project: context.project)
        try Task.checkCancellation()
        let cached = CachedConversationImage(original: loaded.original, thumbnail: loaded.thumbnail)
        Self.cache.setObject(cached, forKey: key, cost: cached.bytes)
        preview.thumbnail = loaded.thumbnail
        return loaded.original
    }

    private func perform(_ action: ConversationImageAction) {
        preview.isPerformingAction = true
        Task {
            defer { preview.isPerformingAction = false }
            do {
                let imageData = try await original()
                try await action.run(on: imageData, name: image.name)
            } catch is CancellationError {
                return
            } catch {
                preview.actionError = error.localizedDescription
            }
        }
    }
}
