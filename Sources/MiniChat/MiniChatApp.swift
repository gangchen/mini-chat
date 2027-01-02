import AppKit
import MiniChatCore
import SwiftUI

@main
struct MiniChatApp: App {
    @StateObject private var state = WorkspaceModel()
    @StateObject private var ui = WindowOptions()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Mini Chat", id: "main") { WorkspaceWindow(state: state, ui: ui) }
            .defaultSize(width: 1100, height: 730)
            .windowToolbarStyle(.unifiedCompact(showsTitle: false))
            .commands {
                CommandMenu("工作台") {
                    Button("快速打开…") { showWorkspace(); ui.quickOpen = true }.keyboardShortcut("k")
                    Button("任务中心") { showWorkspace(); ui.inbox = true }.keyboardShortcut("i", modifiers: [.command, .shift])
                    Button("下一个待处理任务") {
                        if let next = state.inbox.first(where: { $0.kind.needsAttention && $0.id != state.focusedID })
                            ?? state.inbox.first(where: { $0.kind.needsAttention }) {
                            showWorkspace()
                            state.openTask(next.id)
                        }
                    }
                    .keyboardShortcut("l", modifiers: [.command, .option])
                    Button("返回原分屏") { state.returnToTaskLayout() }
                        .keyboardShortcut("[", modifiers: [.command, .option])
                        .disabled(state.previousTaskLayout == nil)
                    Divider()
                    Button(state.expandedPane ? "恢复分屏" : "放大当前分屏") { state.toggleFocusMode() }
                        .keyboardShortcut("f", modifiers: [.command, .shift])
                        .disabled(state.layout.panes.count < 2 || state.focusedID == nil)
                    Button(state.primaryLayout ? "切换到网格布局" : "切换到主从布局") { state.togglePrimaryLayout() }
                    Button("下一个分屏") { state.cyclePane() }.keyboardShortcut(.tab, modifiers: .control)
                    Button("上一个分屏") { state.cyclePane(backwards: true) }
                        .keyboardShortcut(.tab, modifiers: [.control, .shift])
                    ForEach(0..<4) { index in
                        Button("聚焦分屏 \(index + 1)") { state.focusPane(at: index) }
                            .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                            .disabled(!state.layout.panes.indices.contains(index))
                    }
                }
            }
        MenuBarExtra {
            TaskInbox(model: state, showWindow: showWorkspace)
        } label: {
            let count = state.inbox.count { $0.kind.needsAttention }
            Label(count > 0 ? String(count) : "Mini Chat", systemImage: "bubble.left.and.bubble.right")
        }
        .menuBarExtraStyle(.window)
    }

    private func showWorkspace() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
private final class WindowOptions: ObservableObject {
    enum Sheet: String, Identifiable { case host, folder, rename; var id: String { rawValue } }
    @Published var search = ""
    @Published var sheet: Sheet?
    @Published var edits = HostProfile()
    @Published var name = ""
    @Published var renaming: ThreadSummary?
    @Published var showsQuota = false
    @Published var showsHostStatus = false
    @Published var projectExpansion = ProjectExpansion()
    @Published var quickOpen = false
    @Published var inbox = false
    @Published var artifact: ThreadArtifact?
    @Published var showsAllArtifacts = false
}

@MainActor
private struct WorkspaceWindow: View {
    @ObservedObject var state: WorkspaceModel
    @ObservedObject var ui: WindowOptions
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView(columnVisibility: Binding(
            get: { state.sidebarVisible ? .all : .detailOnly },
            set: { state.setSidebarVisible($0 != .detailOnly) }
        )) {
            sidebar
                .navigationSplitViewColumnWidth(min: 215, ideal: 260, max: 340)
        } detail: {
            VStack(spacing: 0) {
                if let issue = state.issue {
                    WorkspaceBanner(message: issue, icon: "exclamationmark.circle", color: .orange)
                }
                if let storage = state.persistenceIssue {
                    WorkspaceBanner(message: storage, icon: "externaldrive.badge.exclamationmark", color: .orange)
                }
                tiledConversations
            }
            .inspector(isPresented: Binding(get: { state.inspectorVisible }, set: { state.setInspectorVisible($0) })) {
                inspector.inspectorColumnWidth(min: 240, ideal: 300, max: 560)
            }
        }
        .frame(minWidth: 760, minHeight: 490)
        .searchable(text: $ui.search, placement: .toolbar, prompt: "搜索已加载的对话")
        .onChange(of: ui.search) { _, search in
            if !search.isEmpty, !state.sidebarVisible { state.setSidebarVisible(true) }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                HostStatus(monitor: state.hostMonitor, online: state.online, connectionStatus: connectionStatus,
                           showsDetails: $ui.showsHostStatus, editHost: editHost)
                Button {
                    state.refresh()
                    refreshOpenProjects()
                } label: { Label("刷新会话", systemImage: "arrow.clockwise") }
                    .labelStyle(.iconOnly)
                    .help("刷新会话").disabled(!state.online || state.busy)
            }
            ToolbarItemGroup(placement: .primaryAction) {
                let attention = state.inbox.count { $0.kind.needsAttention }
                Button { ui.inbox.toggle() } label: {
                    Label(attention > 0 ? "待处理 \(attention)" : "任务",
                          systemImage: attention > 0 ? "tray.full.fill" : "tray")
                }
                .help("查看全部会话的任务状态")
                .popover(isPresented: $ui.inbox, arrowEdge: .bottom) { TaskInbox(model: state) }
                if state.previousTaskLayout != nil {
                    Button { state.returnToTaskLayout() } label: {
                        Label("返回原分屏", systemImage: "arrow.uturn.backward")
                    }
                    .labelStyle(.iconOnly).help("返回查看任务之前的分屏")
                }
                Button { ui.showsQuota.toggle() } label: {
                    Text((state.quota.primary ?? state.quota.secondary).map { "剩余 \($0.remainingPercent)%" } ?? "额度 —")
                        .monospacedDigit()
                }
                .help("查看 Codex 账户限额")
                .popover(isPresented: $ui.showsQuota, arrowEdge: .bottom) { QuotaPopover(quota: state.quota) }
                Menu {
                    Button(state.expandedPane ? "恢复分屏" : "放大当前分屏") { state.toggleFocusMode() }
                        .disabled(state.layout.panes.count < 2 || state.focusedID == nil)
                    Button(state.primaryLayout ? "网格布局" : "主从布局") { state.togglePrimaryLayout() }
                    Divider()
                    Button("新建分屏对话") { state.newChat(split: true) }
                        .disabled(!state.online || state.busy || !state.layout.canOpenSplit)
                    if let focusedProject {
                        Button("在当前项目新建分屏对话") { state.newChat(in: focusedProject, split: true) }
                            .disabled(!state.online || state.busy || !state.layout.canOpenSplit)
                    }
                    if let focused = state.layout.focusedPaneID {
                        Button("关闭当前分屏") { state.closePane(focused) }.disabled(state.layout.panes.count < 2)
                    }
                } label: {
                    Label("分屏", systemImage: "rectangle.split.2x1")
                }
                .labelStyle(.iconOnly).help("分屏，也可将会话拖到这里")
                .dropDestination(for: PaneDrag.self) { values, _ in
                    guard let item = values.first else { return false }
                    return state.dropThread(item.thread, pane: nil)
                }
                Button { state.setInspectorVisible(!state.inspectorVisible) } label: {
                    Label("检查器", systemImage: "sidebar.right")
                }
                .labelStyle(.iconOnly).help("显示或隐藏检查器")
            }
        }
        .sheet(item: $ui.sheet) { sheet in
            switch sheet {
            case .host: hostSheet
            case .folder:
                FolderSheet(initialPath: state.cwd.isEmpty ? "/Users/\(state.profile.user)" : state.cwd,
                            mapping: state.projectMapping, read: state.directories,
                            makeDirectory: state.createDirectory, saveMapping: state.setProjectMapping) {
                    state.chooseProject($0)
                    if let path = state.project(for: $0) {
                        ui.projectExpansion.set(path, expanded: true)
                        state.loadProject(path)
                    }
                    ui.sheet = nil
                }
            case .rename: renameSheet
            }
        }
        .sheet(isPresented: $ui.quickOpen) {
            QuickOpen(model: state, actions: quickActions) { artifact in
                DispatchQueue.main.async { ui.artifact = artifact }
            }
        }
        .sheet(item: $ui.artifact) { artifact in
            let notice = state.hasLaterArtifact(artifact) && !state.hasCachedArtifact(artifact)
                ? "此路径有较新的成果记录。预览读取远端当前文件。" : nil
            ProjectFilePreview(file: ProjectFileLink(path: artifact.path), notice: notice) {
                try await state.artifactData(artifact)
            }
        }
        .onKeyPress(.escape) {
            guard state.expandedPane else { return .ignored }
            state.exitFocusMode()
            return .handled
        }
        .environment(\.openURL, OpenURLAction { url in
            ["http", "https"].contains(url.scheme ?? "") ? .systemAction : .discarded
        })
        .onChange(of: state.focusedID, initial: true) { _, _ in followFocusedProject() }
        .onChange(of: focusedProject) { _, _ in followFocusedProject() }
        .onChange(of: state.profile) { _, _ in
            ui.projectExpansion = ProjectExpansion()
            followFocusedProject()
        }
        .onChange(of: state.online) { _, online in
            if online { refreshOpenProjects() }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            state.hostMonitor.setActive(phase == .active)
        }
        .onAppear {
            state.connectOnLaunch()
            state.notifications.bringForward = {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        .onDisappear { state.flushReadingPositions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            state.flushReadingPositions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state.reconnectOnActivation()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            state.reconnectOnActivation()
        }
    }

    private var quickActions: [QuickOpen.Action] {
        var actions: [QuickOpen.Action] = [
            .init(title: "任务中心", icon: "tray") { ui.inbox = true },
            .init(title: "查看全部成果", icon: "doc.on.doc") {
                ui.showsAllArtifacts = true
                state.selectInspectorTab(.artifacts)
                state.setInspectorVisible(true)
            }
        ]
        if state.online {
            actions.append(.init(title: "新建对话", icon: "square.and.pencil") { state.newChat() })
            if state.layout.canOpenSplit {
                actions.append(.init(title: "新建分屏对话", icon: "rectangle.split.2x1") { state.newChat(split: true) })
            }
            if let next = state.inbox.first(where: { $0.kind.needsAttention }) {
                actions.append(.init(title: "跳到待处理会话", icon: "arrow.right.circle") { state.openTask(next.id) })
            }
        }
        if state.layout.panes.count > 1 {
            actions.append(.init(title: state.expandedPane ? "恢复分屏" : "放大当前分屏",
                                 icon: "arrow.up.left.and.arrow.down.right") { state.toggleFocusMode() })
            actions.append(.init(title: state.primaryLayout ? "网格布局" : "主从布局",
                                 icon: "square.grid.2x2") { state.togglePrimaryLayout() })
        }
        return actions
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            if let error = state.threadListIssue {
                Text("对话列表暂未同步").font(.caption).foregroundStyle(.secondary)
                    .help(error).padding(.horizontal, 12).padding(.vertical, 6)
            }
            List {
                if !state.projects.isEmpty {
                    Section("项目") {
                        ForEach(state.projects, id: \.self) { projectRow($0) }
                    }
                }
                let other = filtered(state.threads.filter { state.project(for: $0.cwd) == nil })
                if !other.isEmpty || state.nextSession != nil || state.projects.isEmpty {
                    Section("对话") {
                        ForEach(other) { threadRow($0, showFolder: true) }
                        if state.nextSession != nil, ui.search.isEmpty {
                            Button("加载更多对话") { state.refresh(append: true) }
                                .disabled(!state.online || state.busy)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            Divider()
            HStack {
                Button { ui.sheet = .folder } label: { Label("项目", systemImage: "folder.badge.plus") }
                Spacer()
                Button { state.newChat() } label: { Label("新对话", systemImage: "square.and.pencil") }
                    .keyboardShortcut("n", modifiers: .command)
                    .help("新建项目外对话")
            }
            .padding(12)
            .disabled(!state.online || state.busy)
        }
    }

    private var focusedProject: String? {
        state.selected.flatMap { state.project(for: $0.cwd) }
    }

    private func followFocusedProject() {
        ui.projectExpansion.follow(focusedProject)
        if let focusedProject { state.loadProject(focusedProject) }
    }

    private func refreshOpenProjects() {
        for path in state.projects where ui.projectExpansion.contains(path) {
            state.loadProject(path, refresh: true)
        }
    }

    private func projectRow(_ path: String) -> some View {
        let page = state.projectPages[path]
        let children = filtered(state.projectConversations(path))
        let searching = !ui.search.isEmpty && !children.isEmpty
        return DisclosureGroup(isExpanded: Binding(
            get: { ui.projectExpansion.contains(path) || searching },
            set: { expanded in
                ui.projectExpansion.set(path, expanded: expanded)
                if expanded {
                    state.chooseProject(path)
                    state.loadProject(path)
                }
            }
        )) {
            ForEach(children) { threadRow($0, showFolder: false) }
            if page?.request != nil {
                ProgressView().controlSize(.small).accessibilityLabel("正在加载项目对话")
            } else if let error = page?.error {
                Button("重试") {
                    let hasMore = page?.nextCursor != nil
                    state.loadProject(path, append: hasMore, refresh: !hasMore)
                }
                .help(error).disabled(!state.online)
            } else if page?.nextCursor != nil {
                Button("加载更多项目对话") { state.loadProject(path, append: true) }
                    .disabled(!state.online)
            } else if children.isEmpty, page?.loaded == true, ui.search.isEmpty {
                Text("暂无对话").font(.caption).foregroundStyle(.secondary)
            }
        } label: {
            Label(URL(fileURLWithPath: path).lastPathComponent,
                  systemImage: focusedProject == path ? "folder.fill" : "folder")
                .fontWeight(focusedProject == path ? .semibold : .regular)
                .foregroundStyle(focusedProject == path ? Color.accentColor : Color.primary)
                .lineLimit(1)
                .help(path)
                .contextMenu {
                    Button("在此项目新建对话") {
                        ui.projectExpansion.set(path, expanded: true)
                        state.loadProject(path)
                        state.newChat(in: path)
                    }.disabled(!state.online || state.busy)
                    Button("从列表移除") {
                        ui.projectExpansion.set(path, expanded: false)
                        state.forgetProject(path)
                    }
                }
        }
    }

    private func threadRow(_ thread: ThreadSummary, showFolder: Bool) -> some View {
        Button {
            let split = NSEvent.modifierFlags.contains(.option) && state.layout.canOpenSplit
            state.open(thread, split: split && state.layout.pane(for: thread.id) == nil)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: state.approvals.contains(where: { $0.threadID == thread.id })
                      ? "exclamationmark.bubble" : "bubble")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(thread.title).lineLimit(2)
                    if showFolder, !thread.cwd.isEmpty, !HostProfile.isStandaloneConversationDirectory(thread.cwd) {
                        Text(URL(fileURLWithPath: thread.cwd).lastPathComponent)
                            .font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if state.layout.panes.count > 1, state.layout.pane(for: thread.id) != nil {
                    Image(systemName: "rectangle.split.2x1").font(.caption2).foregroundStyle(.secondary)
                }
                if state.activity[thread.id] != nil {
                    Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .background(state.focusedID == thread.id ? Color.accentColor.opacity(0.15) : .clear,
                        in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!state.online)
        .draggable(PaneDrag(thread: thread.id))
        .contextMenu {
            Button("在分屏中打开") { state.open(thread, split: true) }
                .disabled(!state.online || (!state.layout.canOpenSplit && state.layout.pane(for: thread.id) == nil))
            Button("重命名…") {
                ui.renaming = thread
                ui.name = thread.title
                ui.sheet = .rename
            }
            Button("归档") { state.archive(thread) }
                .disabled(state.activity[thread.id] != nil || state.busyThreads.contains(thread.id)
                          || state.compacting.contains(thread.id) || state.uncertain.contains(thread.id) || state.busy
                          || state.conversations[thread.id]?.outbox.isEmpty == false)
        }
    }

    private func filtered(_ threads: [ThreadSummary]) -> [ThreadSummary] {
        guard !ui.search.isEmpty else { return threads }
        return threads.filter {
            $0.title.localizedCaseInsensitiveContains(ui.search) || $0.cwd.localizedCaseInsensitiveContains(ui.search)
        }
    }

    @ViewBuilder
    private var tiledConversations: some View {
        let panes = state.layout.panes
        if panes.isEmpty {
            ContentUnavailableView {
                Label(state.online ? "打开对话" : "通过 SSH 连接 Mac mini",
                      systemImage: state.online ? "bubble.left.and.text.bubble.right" : "desktopcomputer")
            } actions: {
                if state.online {
                    Button("新对话") { state.newChat() }.disabled(state.busy)
                } else if !state.profile.isConfigured {
                    Button("设置连接", action: editHost).buttonStyle(.borderedProminent)
                } else if state.phase == .offline {
                    Button("连接 \(state.profile.address)") { state.connect() }.buttonStyle(.borderedProminent)
                } else {
                    ProgressView().controlSize(.small)
                    Button("停止连接") { state.disconnect() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ConversationTiles(layout: state.layout, resize: state.resizePane, primaryLayout: state.primaryLayout,
                              expanded: state.expandedPane, drop: state.dropThread) { pane in
                if let thread = pane.threadID {
                    if state.conversations[thread] != nil {
                        ConversationPane(state: state, thread: thread, compact: panes.count > 1 && !state.expandedPane,
                                         overview: panes.count > 1 && state.primaryLayout && pane.id != state.layout.focusedPaneID)
                            .id(thread)
                    } else {
                        restoringPane(pane, thread: thread)
                    }
                } else {
                    emptyPane(pane)
                }
            }
        }
    }

    private func restoringPane(_ pane: ConversationLayout.Pane, thread: String) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button { state.focus(thread) } label: {
                    Text("恢复上次的对话").lineLimit(1)
                }
                .buttonStyle(.plain)
                Spacer()
                Button { state.closePane(pane.id) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("关闭分屏")
            }
            .padding(10)
            .background(state.layout.focusedPaneID == pane.id ? Color.accentColor.opacity(0.12) : Color.clear)
            Divider()
            ContentUnavailableView {
                if state.restoreIssues[thread] != nil {
                    Label("暂时无法打开对话", systemImage: "bubble.left")
                } else if state.phase == .offline {
                    Label("等待连接 Mac mini", systemImage: "desktopcomputer")
                } else {
                    Label("正在恢复对话", systemImage: "clock.arrow.circlepath")
                }
            } description: {
                if let error = state.restoreIssues[thread] { Text(error).lineLimit(3) }
            } actions: {
                if state.phase == .offline {
                    Button("重新连接") { state.connect() }
                } else if state.online, state.restoreIssues[thread] != nil {
                    Button("重试") { state.retryPane(thread) }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func emptyPane(_ pane: ConversationLayout.Pane) -> some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button { state.closePane(pane.id) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("关闭分屏")
            }
            .padding(8)
            if state.layout.focusedPaneID == pane.id { Color.accentColor.opacity(0.35).frame(height: 1) }
            ContentUnavailableView {
                Label("在侧栏选择对话", systemImage: "rectangle.split.2x1")
            } actions: {
                Button("新对话") { state.newChat(split: true) }.disabled(!state.online || state.busy)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var inspector: some View {
        VStack(spacing: 0) {
            Picker("检查器", selection: Binding(get: { state.inspectorTab }, set: { state.selectInspectorTab($0) })) {
                ForEach(InspectorTab.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding(12)
            Divider()
            let conversation = state.focusedID.flatMap { state.conversations[$0] }
            switch state.inspectorTab {
            case .changes: DiffView(diff: conversation?.diff ?? "")
            case .files:
                if let directory = state.selected?.cwd, !directory.isEmpty {
                    ProjectFiles(root: directory, workspace: state)
                        .id(directory)
                } else {
                    ContentUnavailableView("打开一个项目对话", systemImage: "folder")
                }
            case .artifacts:
                HStack {
                    Toggle("所有会话", isOn: $ui.showsAllArtifacts).toggleStyle(.checkbox)
                    Spacer()
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                ArtifactsView(model: state, entries: state.allArtifacts.filter {
                    ui.showsAllArtifacts || $0.thread == state.focusedID
                }, open: { ui.artifact = $0 }, reveal: { artifact in
                    state.openTask(artifact.thread)
                    state.jump(to: artifact.item, thread: artifact.thread)
                })
            case .plan:
                let plan = conversation?.plan ?? []
                if plan.isEmpty {
                    ContentUnavailableView("此轮没有计划", systemImage: "list.bullet")
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(Array(plan.enumerated()), id: \.offset) { _, step in
                                Label(step["step"].string ?? "", systemImage: step["status"] == "completed" ? "checkmark.circle.fill" : "circle")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }.padding(16)
                    }
                }
            }
        }
    }

    private func editHost() {
        ui.edits = state.profile
        ui.sheet = .host
    }

    private var hostSheet: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Mac mini 连接").font(.title2.weight(.semibold))
            Form {
                TextField("地址", text: $ui.edits.address, prompt: Text("mac-mini.local"))
                TextField("SSH 用户", text: $ui.edits.user)
                TextField("端口", value: $ui.edits.port, format: .number.grouping(.never))
                TextField("密钥路径（可选）", text: $ui.edits.identityPath)
                TextField("Codex 路径", text: $ui.edits.codexPath, prompt: Text("Mac mini 上的绝对路径"))
                TextField("远端 socket", text: $ui.edits.socketPath, prompt: Text("Mac mini 上的绝对路径"))
            }.formStyle(.grouped)
            Text("使用系统已信任的 SSH 主机指纹。Mac mini 上的登录由 Codex 管理。")
                .font(.footnote).foregroundStyle(.secondary)
            HStack {
                Button("取消") { ui.sheet = nil }.keyboardShortcut(.cancelAction)
                if state.phase != .offline { Button("断开") { state.disconnect(); ui.sheet = nil } }
                Spacer()
                Button("启动远端服务") {
                    state.setProfile(ui.edits)
                    ui.sheet = nil
                    state.startDaemon()
                }.disabled(state.startingDaemon || !ui.edits.isConfigured)
                Button("连接") {
                    state.setProfile(ui.edits)
                    ui.sheet = nil
                    state.connect()
                }.keyboardShortcut(.defaultAction).disabled(!ui.edits.isConfigured)
            }
        }
        .padding(20)
        .frame(width: 630)
    }

    private var renameSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("重命名对话").font(.headline)
            TextField("标题", text: $ui.name).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消") { ui.sheet = nil }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    if let thread = ui.renaming { state.rename(thread, to: ui.name) }
                    ui.sheet = nil
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(width: 350)
    }

    private var connectionStatus: String {
        if state.startingDaemon { return "正在启动远端服务" }
        switch state.phase {
        case .offline: return "未连接"
        case .connecting: return "正在连接"
        case .online: return "已连接"
        case .reconnecting: return "正在重连"
        }
    }

}

struct TimelineRow: View {
    let item: TimelineItem
    let images: ConversationImageContext
    let compact: Bool
    var live = false
    private var isCommand: Bool { item.kind == "commandExecution" }
    private var isDialogue: Bool { ["userMessage", "agentMessage", "imageGeneration"].contains(item.kind) }

    var body: some View {
        if isDialogue {
            VStack(alignment: .leading, spacing: compact ? 3 : 7) {
                HStack(spacing: 9) {
                    Text(item.title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    if let timestamp = item.timestamp {
                        let label = timestamp.date.formatted(date: .numeric, time: .shortened)
                        Text(timestamp.approximate ? "约 \(label)" : label)
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            .help(timestamp.approximate ? "近似时间" : label)
                    }
                }
                if live && item.text.utf8.count > 8_192 {
                    Text("正在输出 · 显示最新内容").font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: String(decoding: item.text.utf8.suffix(4_096), as: UTF8.self)).textSelection(.enabled)
                } else if !item.text.isEmpty {
                    MessageContent(source: item.text, images: images).equatable()
                }
                ForEach(item.images.indices, id: \.self) { index in
                    images.preview(item.images[index])
                }
            }
            .padding(item.kind == "userMessage" ? (compact ? 7 : 12) : 0)
            .background(item.kind == "userMessage" ? Color.accentColor.opacity(0.08) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10))
        } else {
            DisclosureGroup {
                if isCommand, item.title != "执行命令" {
                    Text(verbatim: item.title)
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 5)
                }
                if !item.text.isEmpty {
                    Text(verbatim: item.text)
                        .font(item.kind == "commandExecution" ? .system(.caption, design: .monospaced) : .callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 5)
                }
            } label: {
                HStack {
                    Image(systemName: isCommand ? "terminal" : "text.alignleft")
                    Text(isCommand ? "执行命令" : item.title).lineLimit(2)
                    Spacer()
                    if let status = item.status {
                        Text(statusLabel(status)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(compact ? 5 : 9)
            .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func statusLabel(_ status: String) -> String {
        switch status {
        case "inProgress": return "进行中"
        case "completed": return "完成"
        case "failed": return "失败"
        case "declined": return "已拒绝"
        case "interrupted": return "已中断"
        default: return status
        }
    }
}

struct ApprovalCard: View {
    let approval: Approval
    let responding: Bool
    let answer: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(approval.title, systemImage: "hand.raised").font(.subheadline.weight(.semibold))
            if let location = approval.location { Text(location).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            if let reason = approval.payload["reason"].string { Text(reason).font(.callout).textSelection(.enabled) }
            if !approval.detail.isEmpty {
                Text(verbatim: approval.detail).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
            if responding {
                Text("等待远端确认").font(.caption).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack { buttons }
                VStack(alignment: .trailing, spacing: 5) { buttons }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.35)) }
    }

    private var buttons: some View {
        ForEach(approval.choices.reversed(), id: \.self) { choice in
            Button(buttonTitle(choice)) { answer(choice) }.disabled(responding)
        }
    }

    private func buttonTitle(_ choice: String) -> String {
        switch choice {
        case "accept": return "允许一次"
        case "acceptForSession": return "本会话始终允许"
        case "decline": return "拒绝"
        default: return "取消任务"
        }
    }
}

private struct DiffView: View {
    let diff: String

    var body: some View {
        if diff.isEmpty {
            ContentUnavailableView("此轮没有文件变更", systemImage: "doc.text.magnifyingglass")
        } else {
            let lines = diff.components(separatedBy: "\n")
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(lines.prefix(6000).enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line.isEmpty ? " " : line)
                            .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            .padding(.horizontal, 7)
                            .frame(minWidth: 260, alignment: .leading)
                            .padding(.vertical, 2)
                            .background(tint(line))
                    }
                    if lines.count > 6000 { Text("显示前 6,000 行").font(.caption).padding(8) }
                }.padding(.vertical, 6)
            }
            .contextMenu {
                Button("复制完整 diff") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(diff, forType: .string)
                }
            }
        }
    }

    private func tint(_ line: String) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("@@") { return .accentColor.opacity(0.12) }
        if line.hasPrefix("+") { return .green.opacity(0.16) }
        if line.hasPrefix("-") { return .red.opacity(0.14) }
        return .clear
    }
}
