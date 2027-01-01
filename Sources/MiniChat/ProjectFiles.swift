import AppKit
import Foundation
import MiniChatCore
import SwiftUI

struct ProjectEntry: Identifiable, Sendable {
    let name: String
    let directory: Bool
    var id: String { name }

    init?(_ entry: JSON) {
        guard let name = entry["fileName"].string, !name.isEmpty, !name.hasPrefix("."),
              !name.contains("/"), name.rangeOfCharacter(from: .controlCharacters) == nil,
              entry["isDirectory"].bool == true || entry["isFile"].bool == true else { return nil }
        self.name = name
        directory = entry["isDirectory"].bool == true
    }
}

@MainActor
private final class FilePanelState: ObservableObject {
    @Published var directory = ""
    @Published var entries: [ProjectEntry] = []
    @Published var loading = false
    @Published var error: String?
    @Published var name = ""
    @Published var data: Data?
    private var revision = UUID()

    func startRequest() -> UUID {
        revision = UUID()
        error = nil
        loading = true
        return revision
    }

    func isCurrent(_ ticket: UUID) -> Bool { revision == ticket }
}

@MainActor
struct ProjectFiles: View {
    let root: String
    @ObservedObject var workspace: WorkspaceModel
    @StateObject private var panel = FilePanelState()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button {
                    if panel.data != nil {
                        panel.data = nil
                        panel.error = nil
                    } else {
                        panel.directory = (panel.directory as NSString).deletingLastPathComponent
                    }
                } label: { Label("返回", systemImage: "chevron.left") }
                    .disabled(panel.loading || panel.data == nil && panel.directory == root)
                Spacer()
                if panel.data != nil {
                    Button("保存…") { save() }
                } else {
                    Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                        .help("刷新").disabled(panel.loading)
                }
            }
            .padding(10)
            if let error = panel.error {
                Text(error).font(.callout).foregroundStyle(.orange).textSelection(.enabled).padding(.horizontal, 10)
            }
            if panel.loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let data = panel.data {
                preview(data)
            } else {
                List(panel.entries) { entry in
                    Button {
                        let path = (panel.directory as NSString).appendingPathComponent(entry.name)
                        if entry.directory { panel.directory = path }
                        else { Task { await open(path: path, name: entry.name) } }
                    } label: {
                        Label(entry.name, systemImage: entry.directory ? "folder" : "doc")
                            .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                }.listStyle(.plain)
            }
        }
        .task { if panel.directory.isEmpty { panel.directory = root } }
        .task(id: panel.directory) { if !panel.directory.isEmpty { await load() } }
    }

    private func preview(_ data: Data) -> some View {
        ScrollView([.horizontal, .vertical]) {
            VStack(alignment: .leading, spacing: 12) {
                Text(panel.name).font(.headline)
                if let text = String(data: data.prefix(240_000), encoding: .utf8),
                   !text.contains("\0") {
                    Text(verbatim: text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    if data.count > 240_000 { Text("预览已截断，可保存完整文件。").font(.caption).foregroundStyle(.secondary) }
                } else {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))
                        .foregroundStyle(.secondary)
                }
            }.padding(13)
        }
    }

    private func load() async {
        let ticket = panel.startRequest()
        let directory = panel.directory
        do {
            let entries = try await workspace.projectEntries(root: root, path: directory)
            guard panel.isCurrent(ticket) else { return }
            panel.entries = entries
            panel.loading = false
        } catch {
            guard panel.isCurrent(ticket) else { return }
            panel.entries = []
            panel.error = error.localizedDescription
            panel.loading = false
        }
    }

    private func open(path: String, name: String) async {
        let ticket = panel.startRequest()
        do {
            let data = try await workspace.projectFile(root: root, path: path)
            guard panel.isCurrent(ticket) else { return }
            panel.name = name
            panel.data = data
            panel.loading = false
        } catch {
            guard panel.isCurrent(ticket) else { return }
            panel.error = error.localizedDescription
            panel.loading = false
        }
    }

    private func save() {
        guard let data = panel.data else { return }
        let dialog = NSSavePanel()
        dialog.nameFieldStringValue = panel.name
        guard dialog.runModal() == .OK, let url = dialog.url else { return }
        do { try data.write(to: url, options: .atomic) }
        catch { panel.error = error.localizedDescription }
    }
}
