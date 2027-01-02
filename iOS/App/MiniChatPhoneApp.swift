import MiniChatCore
import MiniChatMobile
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@main
struct MiniChatPhoneApp: App {
    @StateObject private var workspace = MobileWorkspace()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            PhoneWorkspaceView(workspace: workspace)
                .tint(.teal)
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active { workspace.setForeground(true) }
                    if phase == .background { workspace.setForeground(false) }
                }
        }
    }
}

@MainActor
private final class PhoneNavigation: ObservableObject {
    @Published var path: [String] = []
    @Published var search = ""
    @Published var settings = false
    @Published var quota = false
    @Published var starting = false
}

struct PhoneWorkspaceView: View {
    @ObservedObject var workspace: MobileWorkspace
    @StateObject private var ui = PhoneNavigation()

    private var filtered: [ThreadSummary] {
        workspace.threads.filter { row in
            ui.search.isEmpty || row.title.localizedCaseInsensitiveContains(ui.search)
                || row.cwd.localizedCaseInsensitiveContains(ui.search)
        }
    }

    var body: some View {
        NavigationStack(path: $ui.path) {
            Group {
                if !workspace.host.isConfigured {
                    ContentUnavailableView {
                        Label("连接 Mac mini", systemImage: "desktopcomputer.and.arrow.down")
                    } description: {
                        Text("使用 iPhone 访问 Mac mini 上的 Codex 会话。")
                    } actions: {
                        Button("设置连接") { ui.settings = true }.buttonStyle(.borderedProminent)
                    }
                } else {
                    sessions
                }
            }
            .navigationTitle("Mini Chat")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { ui.settings = true } label: {
                        Image(systemName: "slider.horizontal.3")
                    }.accessibilityLabel("连接设置")
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("在默认目录新建") { create(nil) }
                        ForEach(Array(Set(workspace.threads.map(\.cwd).filter { !$0.isEmpty })).sorted(), id: \.self) { folder in
                            Button { create(folder) } label: { Label(folder, systemImage: "folder") }
                        }
                    } label: { Image(systemName: "square.and.pencil") }
                    .accessibilityLabel("新对话").disabled(!workspace.connected || ui.starting)
                }
            }
            .navigationDestination(for: String.self) { id in
                PhoneConversationView(workspace: workspace, id: id)
            }
        }
        .sheet(isPresented: $ui.settings) { PhoneHostSettings(workspace: workspace) }
        .sheet(isPresented: $ui.quota) { PhoneQuota(workspace: workspace) }
        .onChange(of: ui.path) { _, path in workspace.select(path.last) }
        .onChange(of: workspace.host) { _, _ in ui.path = workspace.selectedID.map { [$0] } ?? [] }
        .task {
            if ui.path.isEmpty, let selected = workspace.selectedID { ui.path = [selected] }
        }
    }

    private var sessions: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    Circle().fill(workspace.connected ? Color.green : Color.secondary).frame(width: 7, height: 7)
                    Text(workspace.phase.rawValue).font(.subheadline.weight(.medium))
                    Spacer()
                    if let quota = workspace.quota.primary ?? workspace.quota.secondary {
                        Button("剩余 \(quota.remainingPercent)%") { ui.quota = true }.monospacedDigit()
                    }
                    if workspace.phase == .offline {
                        Button("连接") { workspace.connect() }
                    }
                }
                if let issue = workspace.issue {
                    Text(issue).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Section("会话") {
                ForEach(filtered) { thread in
                    NavigationLink(value: thread.id) { sessionRow(thread) }
                }
                if workspace.listing && workspace.threads.isEmpty {
                    ProgressView("正在读取会话")
                } else if filtered.isEmpty {
                    Text(ui.search.isEmpty ? "暂无对话" : "没有匹配的对话").foregroundStyle(.secondary)
                }
                if workspace.nextSessions != nil && ui.search.isEmpty {
                    Button("加载更多会话") { Task { await workspace.refresh(more: true) } }
                        .disabled(workspace.listing || !workspace.connected)
                }
            }
        }
        .searchable(text: $ui.search, prompt: "搜索会话或项目")
        .refreshable { await workspace.refresh() }
    }

    private func sessionRow(_ thread: ThreadSummary) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "bubble.left")
                .font(.body).foregroundStyle(.teal)
                .frame(width: 34, height: 34)
                .background(Color.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(thread.title).font(.body.weight(.medium)).lineLimit(2)
                if !thread.cwd.isEmpty {
                    Text((thread.cwd as NSString).lastPathComponent).font(.caption)
                        .foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if workspace.approvals.contains(where: { $0.threadID == thread.id }) || thread.waiting {
                Image(systemName: "hand.raised").foregroundStyle(.orange).accessibilityLabel("等待审批")
            } else if workspace.conversations[thread.id].map({ $0.activity != nil }) ?? (thread.status == "active") {
                Circle().fill(.teal).frame(width: 7, height: 7).accessibilityLabel("运行中")
            }
        }
        .padding(.vertical, 4)
    }

    private func create(_ folder: String?) {
        ui.starting = true
        Task {
            defer { ui.starting = false }
            if let id = await workspace.newChat(in: folder) { ui.path = [id] }
        }
    }
}

@MainActor
private final class HostSettingsState: ObservableObject {
    @Published var host: MobileHost
    @Published var publicKey = ""
    @Published var error: String?
    init(host: MobileHost) { self.host = host }
}

private struct PhoneHostSettings: View {
    @ObservedObject var workspace: MobileWorkspace
    @StateObject private var state: HostSettingsState
    @Environment(\.dismiss) private var dismiss

    @MainActor
    init(workspace: MobileWorkspace) {
        self.workspace = workspace
        _state = StateObject(wrappedValue: HostSettingsState(host: workspace.host))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Mac mini") {
                    TextField("SSH 地址", text: $state.host.address, prompt: Text("mac-mini.local")).phoneLiteralInput()
                    TextField("SSH 用户", text: $state.host.user).phoneLiteralInput()
                    TextField("端口", value: $state.host.port, format: .number.grouping(.never))
                    TextField("远端 socket 的绝对路径", text: $state.host.socketPath).phoneLiteralInput()
                    TextField("SSH 主机指纹", text: $state.host.fingerprint, prompt: Text("SHA256:…")).phoneLiteralInput()
                }
                Section("这台设备的 SSH 公钥") {
                    if !state.publicKey.isEmpty {
                        Text(state.publicKey).font(.caption.monospaced()).textSelection(.enabled)
                        Button("复制公钥") { copyText(state.publicKey) }
                    }
                    Text("把公钥加入远端用户的 authorized_keys，并填写 Mac mini 的主机指纹。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let error = state.error { Text(error).foregroundStyle(.orange) }
                }
                if workspace.phase != .offline {
                    Section { Button("断开连接", role: .destructive) { workspace.disconnect(); dismiss() } }
                }
            }
            .navigationTitle("连接设置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存并连接") {
                        workspace.configure(state.host)
                        dismiss()
                    }
                    .disabled(!state.host.trimmed().isConfigured || state.publicKey.isEmpty)
                }
            }
            .task {
                do { state.publicKey = try PhoneIdentity.loadOrCreate().publicKey }
                catch { state.error = error.localizedDescription }
            }
        }
    }
}

private struct PhoneQuota: View {
    @ObservedObject var workspace: MobileWorkspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let primary = workspace.quota.primary { row(primary, name: "主要限额") }
                if let secondary = workspace.quota.secondary { row(secondary, name: "次要限额") }
            }
            .navigationTitle("账户额度")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }

    private func row(_ window: AccountQuota.Window, name: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(name).font(.headline)
            ProgressView(value: Double(window.remainingPercent), total: 100) {
                Text("剩余 \(window.remainingPercent)%")
            }
            if let reset = window.resetTime {
                Text(reset.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private extension View {
    @ViewBuilder
    func phoneLiteralInput() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        self
        #endif
    }
}

@MainActor
private func copyText(_ text: String) {
    #if os(iOS)
    UIPasteboard.general.string = text
    #else
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #endif
}
