import MiniChatCore
import SwiftUI

struct PhoneMessage: View {
    let item: TimelineItem
    let read: (String) async throws -> Data
    @Environment(\.openURL) private var openURL

    var body: some View {
        if ["userMessage", "agentMessage", "imageGeneration"].contains(item.kind) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Text(item.title).font(.subheadline.weight(.semibold))
                    if let timestamp = item.timestamp {
                        let date = timestamp.date.formatted(date: .numeric, time: .shortened)
                        Text(timestamp.approximate ? "约 \(date)" : date).font(.caption).monospacedDigit()
                    }
                }
                .foregroundStyle(.secondary)
                if !item.text.isEmpty {
                    let blocks = MarkdownDocument(item.text).blocks
                    ForEach(blocks.indices, id: \.self) { block(blocks[$0]) }
                }
                ForEach(item.images.indices, id: \.self) {
                    PhoneImage(image: item.images[$0], read: read)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(item.kind == "userMessage" ? 12 : 0)
            .background(item.kind == "userMessage" ? Color.teal.opacity(0.08) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 14))
        } else {
            DisclosureGroup {
                if item.kind == "commandExecution" {
                    Text(item.title).font(.caption.monospaced()).textSelection(.enabled)
                }
                if !item.text.isEmpty {
                    Text(item.text).font(.caption.monospaced()).textSelection(.enabled)
                }
            } label: {
                Label(item.kind == "commandExecution" ? "执行命令" : item.title,
                      systemImage: item.kind == "commandExecution" ? "terminal" : "list.bullet.rectangle")
                    .font(.subheadline)
            }
            .padding(9).background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 9))
        }
    }

    private func block(_ block: MarkdownDocument.Block) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let marker = block.marker { Text(marker).foregroundStyle(.secondary) }
            blockContent(block.content)
        }
        .padding(.leading, CGFloat(block.listDepth * 12 + block.quoteDepth * 10))
    }

    @ViewBuilder
    private func blockContent(_ content: MarkdownDocument.Block.Content) -> some View {
        switch content {
        case .paragraph(let text): inline(text)
        case .heading(let level, let text): inline(text).font(level == 1 ? .title2 : .headline)
        case .code(_, let code):
            ScrollView(.horizontal) {
                Text(verbatim: code).font(.caption.monospaced()).textSelection(.enabled).padding(10)
            }
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        case .divider: Divider()
        case .table(let table):
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(table.rows.indices, id: \.self) { row in
                        HStack(alignment: .top, spacing: 0) {
                            ForEach(table.columns.indices, id: \.self) { column in
                                inline(table.rows[row][column])
                                    .font(row == 0 ? .caption.weight(.semibold) : .caption)
                                    .padding(8)
                                    .frame(width: 160, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .background(row == 0 ? Color.teal.opacity(0.14) : Color.clear)
                        Divider()
                    }
                }.background(.quaternary.opacity(0.30))
            }.clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder
    private func inline(_ text: AttributedString) -> some View {
        let segments = MarkdownDocument.inlineContent(text)
        if segments.count == 1, case .text(let copy) = segments[0] {
            Text(copy).textSelection(.enabled)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(segments.indices, id: \.self) { index in
                    switch segments[index] {
                    case .text(let copy): Text(copy).textSelection(.enabled)
                    case .image(let image): PhoneImage(image: image, read: read)
                    case .fileLink(let title, let url):
                        Button { openURL(url) } label: { Text(title).underline().foregroundStyle(Color.accentColor) }
                            .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

@MainActor
private final class PhoneImageState: ObservableObject {
    @Published var bitmap: CGImage?
    @Published var error: String?
    @Published var loaded = false
    @Published var requested = false
    @Published var full = false
}

private struct PhoneImage: View {
    let image: ConversationImage
    let read: (String) async throws -> Data
    @StateObject private var state = PhoneImageState()

    private var requiresTap: Bool {
        if case .web = image.source { return true }
        return false
    }

    var body: some View {
        Group {
            if let bitmap = state.bitmap {
                Button { state.full = true } label: {
                    Image(bitmap, scale: 1, label: Text(image.name))
                        .resizable().scaledToFit().frame(maxHeight: 300)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain).accessibilityHint("点按放大")
            } else if let error = state.error {
                Label(error, systemImage: "photo").font(.caption).foregroundStyle(.secondary)
            } else if requiresTap && !state.requested {
                Button("加载网页图片") { state.requested = true }.font(.caption)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: state.requested) { await load() }
        .sheet(isPresented: $state.full) {
            if let bitmap = state.bitmap {
                NavigationStack {
                    Image(bitmap, scale: 1, label: Text(image.name)).resizable().scaledToFit()
                        .padding().navigationTitle(image.name)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { state.full = false } } }
                }
            }
        }
    }

    private func load() async {
        guard !state.loaded, !requiresTap || state.requested else { return }
        do {
            switch image.source {
            case .remote(let path): state.bitmap = try ConversationImage.thumbnail(try await read(path))
            default: state.bitmap = try await image.load(using: HostProfile(), project: "")
            }
            state.loaded = true
        } catch is CancellationError {
            return
        } catch {
            state.error = error.localizedDescription
        }
    }
}

@MainActor
private final class PhoneFileState: ObservableObject {
    nonisolated let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("mini-chat-" + UUID().uuidString)
    @Published var text: String?
    @Published var error: String?
    @Published var url: URL?

    deinit { try? FileManager.default.removeItem(at: folder) }
}

struct PhoneFilePreview: View {
    let link: ProjectFileLink
    let load: () async throws -> Data
    @StateObject private var state = PhoneFileState()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let text = state.text {
                    ScrollView {
                        Text(text).font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                    }
                } else if let error = state.error {
                    ContentUnavailableView("无法打开文件", systemImage: "doc", description: Text(error))
                } else if state.url != nil {
                    ContentUnavailableView("文件已就绪", systemImage: "doc",
                                           description: Text("从分享菜单打开或保存。"))
                } else {
                    ProgressView("读取文件")
                }
            }
            .navigationTitle(link.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    if let url = state.url { ShareLink(item: url) }
                }
            }
        }
        .task {
            do {
                let data = try await load()
                try Task.checkCancellation()
                let folder = state.folder
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                let file = folder.appendingPathComponent(link.name)
                do {
                    try data.write(to: file, options: [.atomic, .completeFileProtection])
                } catch {
                    try? FileManager.default.removeItem(at: folder)
                    throw error
                }
                state.url = file
                if let text = String(data: data, encoding: .utf8), !text.contains("\0") {
                    if let line = link.line {
                        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                        if lines.indices.contains(line - 1) {
                            state.text = (max(0, line - 8)..<min(lines.count, line + 20))
                                .map { "\($0 + 1)  \(lines[$0].prefix(4000))" }.joined(separator: "\n")
                            return
                        }
                    }
                    state.text = String(decoding: text.utf8.prefix(160_000), as: UTF8.self)
                }
            } catch is CancellationError {
                return
            } catch {
                state.error = error.localizedDescription
            }
        }
    }
}
