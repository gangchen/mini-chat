import AppKit
import CoreTransferable
import MiniChatCore
import SwiftUI
import UniformTypeIdentifiers

struct ThreadArtifact: Identifiable, Codable, Hashable {
    let thread: String
    let item: String
    let turn: String?
    let path: String
    let date: Date?
    let archivedImage: Bool

    var id: String { thread + "#" + item + "#" + path }
    var name: String { (path as NSString).lastPathComponent }
}

struct ArtifactDrag: Transferable {
    let path: String
    let fetch: @MainActor () async throws -> URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { entry in
            SentTransferredFile(try await entry.fetch(), allowAccessingOriginalFile: false)
        }
        .suggestedFileName { $0.path }
    }
}

@MainActor
struct ArtifactsView: View {
    let model: WorkspaceModel
    let entries: [ThreadArtifact]
    let open: (ThreadArtifact) -> Void
    let reveal: (ThreadArtifact) -> Void

    var body: some View {
        if entries.isEmpty {
            ContentUnavailableView("此对话暂未记录成果", systemImage: "doc.on.doc")
        } else {
            let grouped = Dictionary(grouping: entries) { [$0.thread, $0.path] }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(entries) { entry in
                        Button { open(entry) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "doc")
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                                    let versions = grouped[[entry.thread, entry.path]] ?? []
                                    let timestamp = entry.date.map { $0.formatted(date: .abbreviated, time: .standard) }
                                    let version = versions.count > 1
                                        ? versions.firstIndex(of: entry).map { "版本 \(versions.count - $0)" } : nil
                                    let detail = [version, timestamp].compactMap { $0 }.joined(separator: " · ")
                                    if !detail.isEmpty {
                                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(7).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(entry.path)
                        .draggable(ArtifactDrag(path: entry.name) { try await model.dragArtifact(entry) })
                        .contextMenu {
                            Button("预览或下载") { open(entry) }
                            Button("复制远端路径") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(entry.path, forType: .string)
                            }
                            Button("跳转到来源消息") { reveal(entry) }
                        }
                    }
                }
                .padding(6)
            }
        }
    }
}
