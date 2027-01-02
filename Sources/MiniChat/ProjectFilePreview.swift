import AppKit
import MiniChatCore
import Quartz
import SwiftUI

@MainActor
private final class PreviewState: ObservableObject {
    @Published var data: Data?
    @Published var text: String?
    @Published var temporary: TemporaryFile?
    @Published var error: String?
    @Published var loading = true
}

@MainActor
struct ProjectFilePreview: View {
    let file: ProjectFileLink
    var notice: String? = nil
    let read: () async throws -> Data
    @StateObject private var state = PreviewState()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: file.name).font(.headline)
                    Text(verbatim: file.path).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("保存文件…") {
                    guard let data = state.data else { return }
                    do { try Self.save(data, as: file.name) }
                    catch { state.error = error.localizedDescription }
                }
                .disabled(state.data == nil)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            if let notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            if let error = state.error {
                Text(error).foregroundStyle(.orange).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            if state.loading {
                ProgressView("正在读取文件…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let text = state.text {
                ProjectTextPreview(text: text, line: file.line)
            } else if let temporary = state.temporary {
                FileQuickLook(url: temporary.url)
            } else {
                ContentUnavailableView("无法预览文件", systemImage: "doc")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 650, idealWidth: 810, minHeight: 450, idealHeight: 620)
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await load() }
    }

    private func load() async {
        defer { state.loading = false }
        do {
            let data = try await read()
            try Task.checkCancellation()
            state.data = data
            if !data.starts(with: "%PDF-".utf8),
               let text = String(data: data, encoding: .utf8), !text.contains("\0") {
                state.text = text
            } else {
                state.temporary = try TemporaryFile(name: file.name, data: data)
            }
        } catch is CancellationError {
            return
        } catch {
            state.error = error.localizedDescription
        }
    }

    static func save(_ data: Data, as name: String) throws {
        let dialog = NSSavePanel()
        dialog.nameFieldStringValue = name
        guard dialog.runModal() == .OK, let url = dialog.url else { return }
        try data.write(to: url, options: .atomic)
    }
}

private struct ProjectTextPreview: View {
    let text: String
    let line: Int?

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            VStack(alignment: .leading, spacing: 8) {
                if let line {
                    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                    if lines.indices.contains(line - 1) {
                        Text("第 \(line) 行").font(.caption).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(max(0, line - 16)..<min(lines.count, line + 25), id: \.self) { index in
                                Text(verbatim: "\(index + 1)  \(lines[index].prefix(12_000))")
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 5)
                                    .background(index + 1 == line ? Color.accentColor.opacity(0.16) : Color.clear)
                            }
                        }
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                    } else {
                        Text("文件中没有第 \(line) 行。").font(.caption).foregroundStyle(.secondary)
                        beginning
                    }
                } else {
                    beginning
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var beginning: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: String(decoding: text.utf8.prefix(240_000), as: UTF8.self))
                .font(.system(.body, design: .monospaced))
                .fixedSize(horizontal: true, vertical: false).textSelection(.enabled)
            if text.utf8.count > 240_000 {
                Text("这里显示文件开头，可保存完整文件。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private final class TemporaryFile {
    let url: URL

    init(name: String, data: Data) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mini-chat-preview-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        url = directory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

private struct FileQuickLook: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> NSView {
        guard let preview = QLPreviewView(frame: .zero, style: .normal) else { return NSView() }
        preview.autostarts = true
        return preview
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? QLPreviewView)?.previewItem = url as NSURL
    }
}
