import MiniChatCore
import SwiftUI

@MainActor
struct QuickOpen: View {
    let model: WorkspaceModel
    let actions: [Action]
    let openArtifact: (ThreadArtifact) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searching: Bool
    @StateObject private var search = SearchState()

    private final class SearchState: ObservableObject {
        @Published var query = ""
        @Published var remote: [ThreadSummary] = []
        @Published var selection: String?
        @Published var loading = false
        @Published var error: String?
    }

    struct Action: Identifiable {
        let title: String
        let icon: String
        let run: () -> Void
        var id: String { title }
    }

    private struct Entry: Identifiable {
        let id: String
        let title: String
        let detail: String
        let icon: String
        let run: () -> Void
    }

    private var term: String { search.query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var entries: [Entry] {
        let matching: (String) -> Bool = { term.isEmpty || $0.localizedCaseInsensitiveContains(term) }
        var entries = actions.filter { matching($0.title) }.map { action in
            Entry(id: "action-" + action.id, title: action.title, detail: "操作", icon: action.icon, run: action.run)
        }
        entries += model.projects.filter(matching).map { project in
            Entry(id: "project-" + project, title: "在 \((project as NSString).lastPathComponent) 新建对话", detail: project,
                  icon: "folder") { model.newChat(in: project) }
        }
        var seen: Set<String> = []
        entries += (model.searchableThreads + search.remote).filter { thread in
            (matching(thread.title) || matching(thread.cwd) || thread.preview.map(matching) == true)
                && seen.insert(thread.id).inserted
        }.prefix(55).map { thread in
            Entry(id: "thread-" + thread.id, title: thread.title, detail: thread.cwd, icon: "bubble.left") {
                model.open(thread)
            }
        }
        entries += model.allArtifacts.filter { matching($0.path) }.prefix(20).map { artifact in
            Entry(id: "artifact-" + artifact.id, title: artifact.name, detail: artifact.path, icon: "doc") {
                openArtifact(artifact)
            }
        }
        return entries
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索会话、项目、成果或操作", text: $search.query)
                    .textFieldStyle(.plain).focused($searching)
                    .onSubmit { runSelected() }
                if search.loading { ProgressView().controlSize(.small) }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).labelStyle(.iconOnly)
            }
            .padding(12)
            Divider()
            if let error = search.error {
                Text(error).font(.caption).foregroundStyle(.secondary).padding(8)
            }
            if entries.isEmpty {
                ContentUnavailableView.search(text: term).frame(height: 135)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(entries) { entry in
                                Button { run(entry) } label: {
                                    HStack(spacing: 9) {
                                        Image(systemName: entry.icon).frame(width: 18)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(entry.title).lineLimit(1)
                                            if !entry.detail.isEmpty {
                                                Text(entry.detail).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(6)
                                    .background(search.selection == entry.id ? Color.accentColor.opacity(0.15) : .clear,
                                                in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(entry.id)
                            }
                        }
                        .padding(6)
                    }
                    .frame(height: 350)
                    .onChange(of: search.selection) { _, id in if let id { proxy.scrollTo(id) } }
                }
            }
        }
        .frame(width: 560)
        .onAppear { searching = true; search.selection = entries.first?.id }
        .onKeyPress(.downArrow) { move(1); return .handled }
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .task(id: term) {
            search.remote = []
            search.selection = entries.first?.id
            search.error = nil
            search.loading = false
            let value = term
            guard !value.isEmpty, model.online else { return }
            do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
            search.loading = true
            do {
                let matches = try await model.searchConversations(value)
                guard !Task.isCancelled, term == value else { return }
                search.remote = matches
                if search.selection == nil { search.selection = entries.first?.id }
            } catch {
                if !Task.isCancelled, term == value { search.error = "远端搜索暂不可用，仍可使用已加载结果。" }
            }
            if !Task.isCancelled, term == value { search.loading = false }
        }
    }

    private func move(_ direction: Int) {
        let entries = entries
        guard !entries.isEmpty else { return }
        let index = entries.firstIndex { $0.id == search.selection } ?? (direction > 0 ? -1 : entries.count)
        search.selection = entries[min(max(index + direction, 0), entries.count - 1)].id
    }

    private func runSelected() {
        if let entry = entries.first(where: { $0.id == search.selection }) ?? entries.first { run(entry) }
    }

    private func run(_ entry: Entry) {
        dismiss()
        entry.run()
    }
}
