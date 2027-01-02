import Foundation
import MiniChatCore
import SwiftUI

struct ConversationState {
    var thread: ThreadSummary
    let draftID = UUID()
    var items: [TimelineItem] = []
    var latestProgressItemID: String?
    var lastTurnEnd: (id: String?, date: Date)?
    var diff = ""
    var plan: [JSON] = []
    var nextHistory: String?
    var draft = ""
    var attachments: [DraftAttachment] = []
    var outbox: [PendingMessage] = []
    var attachmentImports = 0
    var attachmentIssue: String?
    var model = ""
    var effort = ""
    var access: AccessMode = .readOnly
    var usage: ContextUsage?
    var waitingForApproval = false
    var waitingForInput = false
    var issue: String?

    var isSendingAttachments: Bool { outbox.contains { $0.delivery == .sending && !$0.attachments.isEmpty } }
}

struct ProjectThreadPage {
    var rows: [ThreadSummary] = []
    var nextCursor: String?
    var loaded = false
    var request: UUID?
    var error: String?
}

enum InspectorTab: String, Codable, CaseIterable, Identifiable {
    case changes = "变更", files = "文件", plan = "计划", artifacts = "成果"
    var id: String { rawValue }
}

private struct SavedWorkspace: Codable {
    let layout: ConversationLayout.Snapshot
    let sidebarVisible: Bool
    let inspectorVisible: Bool
    let inspectorTab: InspectorTab
    let primaryLayout: Bool?
}

@MainActor
final class WorkspaceModel: ObservableObject {
    enum Phase: Equatable { case offline, connecting, online, reconnecting }

    @Published private(set) var phase: Phase = .offline
    @Published private(set) var issue: String?
    @Published private(set) var profile: HostProfile
    @Published private(set) var threads: [ThreadSummary] = []
    @Published private(set) var threadListIssue: String?
    @Published private(set) var conversations: [String: ConversationState] = [:]
    @Published private(set) var layout = ConversationLayout()
    @Published private(set) var sidebarVisible = true
    @Published private(set) var inspectorVisible = true
    @Published private(set) var inspectorTab = InspectorTab.changes
    @Published private(set) var restoreIssues: [String: String] = [:]
    @Published private(set) var approvals: [Approval] = []
    @Published private(set) var questions: [ConversationQuestion] = []
    @Published private(set) var primaryLayout = false
    @Published private(set) var expandedPane = false
    @Published private(set) var previousTaskLayout: ConversationLayout?
    @Published private(set) var records: [String: WorkspacePersistence.Record] = [:]
    @Published private(set) var notificationEnabled = false
    @Published private(set) var messageJump: MessageJump?
    @Published private(set) var persistenceIssue: String?
    private var store: WorkspacePersistence?
    private var readingPositions: [String: String] = [:]
    private var readingSave: Task<Void, Never>?
    let notifications = WorkspaceNotifications()

    struct MessageJump: Equatable {
        let thread: String
        var item: String?
        let sequence = UUID()
    }
    @Published private(set) var responding: Set<String> = []
    @Published private(set) var activity: [String: String] = [:]
    @Published private(set) var models: [JSON] = []
    @Published private(set) var quota = AccountQuota.fromSnapshot(.null)
    @Published private(set) var busy = false
    @Published private(set) var busyThreads: Set<String> = []
    @Published private(set) var startingDaemon = false
    @Published private(set) var nextSession: String?
    @Published private(set) var uncertain: Set<String> = []
    @Published private(set) var projects: [String] = []
    @Published private(set) var projectPages: [String: ProjectThreadPage] = [:]
    @Published private(set) var projectMapping: ProjectFolderMapping?
    @Published private(set) var cwd = ""
    @Published private(set) var compacting: Set<String> = []
    let hostMonitor = HostMonitor()

    private var tunnel: HostConnection?
    private var rpc: RPCClient?
    private var connectionTask: Task<Void, Never>?
    private var connectionRequested = false
    private var generation = UUID()
    private var resumed: Set<String> = []
    private var inFlight: Set<String> = []
    private var statusRevision: [String: Int] = [:]
    private var freshCompactionUsage: Set<String> = []
    private var quotaUpdated = false
    private var backgroundSubscriptions: Set<String> = []
    private var liveFlags: [String: [JSON]] = [:]
    private var unrestoredComposer: Set<String> = []
    private var artifactCaptures: [String: Task<Void, Never>] = [:]
    private let profileKey = "MiniChat.host.v2"
    private let defaults: UserDefaults

    var online: Bool { phase == .online }
    var focusedID: String? { layout.focusedThreadID }
    var selected: ThreadSummary? { focusedID.flatMap { conversations[$0]?.thread } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: profileKey)
        profile = saved.flatMap { try? JSONDecoder().decode(HostProfile.self, from: $0) } ?? HostProfile()
        loadProjects()
        loadWorkspace(migrate: true)
        loadContinuity()
        notificationEnabled = defaults.bool(forKey: "MiniChat.taskNotifications")
        notifications.open = { [weak self] thread in self?.openTask(thread) }
    }

    func setProfile(_ new: HostProfile) {
        guard new != profile else { return }
        flushReadingPositions()
        disconnect()
        hostMonitor.clearSample()
        profile = new
        defaults.set(try? JSONEncoder().encode(new), forKey: profileKey)
        threads = []
        threadListIssue = nil
        projectPages = [:]
        conversations = [:]
        restoreIssues = [:]
        activity = [:]
        statusRevision = [:]
        uncertain = []
        models = []
        nextSession = nil
        loadProjects()
        loadWorkspace()
        loadContinuity()
    }

    private var projectKey: String { "MiniChat.projects.\(profile.user)@\(profile.address):\(profile.port)" }
    private var projectMappingKey: String { projectKey + ".mount" }
    private var recentThreadKey: String { "MiniChat.thread.\(profile.user)@\(profile.address):\(profile.port)" }
    private var workspaceKey: String {
        "MiniChat.workspace.v1.\(profile.user)@\(profile.address):\(profile.port):\(profile.socketPath)"
    }
    private var connectionKey: String { workspaceKey + ".connected" }

    private func accessKey(_ thread: String) -> String { workspaceKey + ".access." + thread }

    private func makeConversation(_ thread: ThreadSummary) -> ConversationState {
        let access = defaults.string(forKey: accessKey(thread.id)).flatMap(AccessMode.init(rawValue:)) ?? .readOnly
        var conversation = ConversationState(thread: thread, access: access)
        if let store, let record = records[thread.id] {
            conversation.draft = record.draft
            do {
                conversation.attachments = try store.restore(record.attachments)
                conversation.outbox = try record.outbox.map { try store.restore($0) }
                if conversation.outbox.contains(where: { $0.delivery == .uncertain }) { uncertain.insert(thread.id) }
            } catch {
                unrestoredComposer.insert(thread.id)
                conversation.attachmentIssue = "无法恢复队列附件。\(error.localizedDescription)"
            }
        }
        return conversation
    }

    private func loadWorkspace(migrate: Bool = false) {
        expandedPane = false
        previousTaskLayout = nil
        if let data = defaults.data(forKey: workspaceKey),
           let saved = try? JSONDecoder().decode(SavedWorkspace.self, from: data) {
            layout = ConversationLayout(snapshot: saved.layout)
            sidebarVisible = saved.sidebarVisible
            inspectorVisible = saved.inspectorVisible
            inspectorTab = saved.inspectorTab
            primaryLayout = saved.primaryLayout ?? false
            return
        }
        layout = ConversationLayout()
        sidebarVisible = true
        inspectorVisible = true
        inspectorTab = .changes
        primaryLayout = false
        if migrate, let thread = defaults.string(forKey: recentThreadKey), !thread.isEmpty {
            updateLayout { $0.open(thread) }
        }
    }

    private func saveWorkspace() {
        let saved = SavedWorkspace(layout: (previousTaskLayout ?? layout).snapshot, sidebarVisible: sidebarVisible,
                                   inspectorVisible: inspectorVisible, inspectorTab: inspectorTab, primaryLayout: primaryLayout)
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: workspaceKey) }
    }

    func setSidebarVisible(_ visible: Bool) {
        guard sidebarVisible != visible else { return }
        sidebarVisible = visible
        saveWorkspace()
    }

    func setInspectorVisible(_ visible: Bool) {
        guard inspectorVisible != visible else { return }
        inspectorVisible = visible
        saveWorkspace()
    }

    func selectInspectorTab(_ tab: InspectorTab) {
        guard inspectorTab != tab else { return }
        inspectorTab = tab
        saveWorkspace()
    }

    private func loadProjects() {
        projects = defaults.stringArray(forKey: projectKey) ?? []
        projectMapping = defaults.data(forKey: projectMappingKey)
            .flatMap { try? JSONDecoder().decode(ProjectFolderMapping.self, from: $0) }
        cwd = projects.first ?? ""
    }

    func setProjectMapping(_ mapping: ProjectFolderMapping) {
        projectMapping = mapping
        defaults.set(try? JSONEncoder().encode(mapping), forKey: projectMappingKey)
    }

    func chooseProject(_ path: String) {
        guard let directory = ProjectConversations.directory(path) else { return }
        if let project = project(for: directory) {
            cwd = project
        } else {
            cwd = directory
            projects.append(directory)
            defaults.set(projects, forKey: projectKey)
        }
    }

    func forgetProject(_ path: String) {
        projects.removeAll { $0 == path }
        projectPages.removeValue(forKey: path)
        if cwd == path { cwd = projects.first ?? "" }
        defaults.set(projects, forKey: projectKey)
    }

    func project(for cwd: String) -> String? {
        ProjectConversations.project(for: cwd, in: projects)
    }

    func projectConversations(_ path: String) -> [ThreadSummary] {
        let rows = projectPages[path]?.rows ?? []
        let known = Set(rows.map(\.id))
        return threads.filter { project(for: $0.cwd) == path && !known.contains($0.id) } + rows
    }

    func loadProject(_ path: String, append: Bool = false, refresh: Bool = false) {
        guard let client = rpc, online, projects.contains(path) else { return }
        var page = projectPages[path] ?? ProjectThreadPage()
        guard page.request == nil else { return }
        if append {
            guard page.nextCursor != nil else { return }
        } else if page.loaded && !refresh {
            return
        }
        let cursor = append ? page.nextCursor : nil
        let request = UUID()
        page.request = request
        page.error = nil
        projectPages[path] = page
        let revisions = statusRevision
        Task {
            do {
                let data = try await client.requestSnapshot("thread/list",
                    ProjectConversations.listRequest(directory: path, cursor: cursor))
                guard rpc === client, var updated = projectPages[path], updated.request == request else { return }
                var rows = append ? updated.rows : []
                var indexes = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($0.element.id, $0.offset) })
                for summary in (data["data"].array ?? []).compactMap(ThreadSummary.init) {
                    guard project(for: summary.cwd) == path else { continue }
                    let merged = saveSummary(summary, includeInRecent: false)
                    observeListStatus(merged, revisions: revisions)
                    if let index = indexes[merged.id] { rows[index] = merged }
                    else {
                        indexes[merged.id] = rows.count
                        rows.append(merged)
                    }
                }
                updated.rows = rows
                let next = data["nextCursor"].string
                updated.nextCursor = next == cursor ? nil : next
                updated.loaded = true
                updated.request = nil
                projectPages[path] = updated
            } catch {
                guard rpc === client, projectPages[path]?.request == request else { return }
                projectPages[path]?.request = nil
                projectPages[path]?.error = error.localizedDescription
            }
        }
    }

    func focus(_ thread: String) {
        guard let pane = layout.pane(for: thread) else { return }
        updateLayout { $0.focus(pane.id) }
    }

    func closePane(_ id: ConversationLayout.Pane.ID) {
        updateLayout { $0.close(id) }
    }

    func resizePane(_ divider: ConversationLayout.Divider, to fraction: Double) {
        updateLayout { $0.resize(divider, to: fraction) }
    }

    private func updateLayout(_ change: (inout ConversationLayout) -> Void) {
        var updated = layout
        change(&updated)
        guard updated != layout else { return }
        let previous = focusedID
        if layout.panes.count < 2, updated.panes.count > 1 { inspectorVisible = false }
        layout = updated
        if layout.panes.count < 2 || layout.focusedThreadID == nil { expandedPane = false }
        if focusedID != previous, let path = selected?.cwd { rememberFolderPickerPath(path) }
        if !restoreIssues.isEmpty {
            restoreIssues = restoreIssues.filter { updated.pane(for: $0.key) != nil }
        }
        saveWorkspace()
    }

    private func rememberFolderPickerPath(_ path: String) {
        if !path.isEmpty, !HostProfile.isStandaloneConversationDirectory(path) { cwd = path }
    }

    private func show(_ thread: ThreadSummary, split: Bool) {
        if conversations[thread.id] == nil { conversations[thread.id] = makeConversation(thread) }
        updateLayout { $0.open(thread.id, inSplit: split) }
    }

    func connectOnLaunch() {
        guard phase == .offline else { return }
        if !layout.openThreadIDs.isEmpty || defaults.bool(forKey: connectionKey) { connect() }
    }

    func reconnectOnActivation() {
        if connectionRequested, phase == .offline { connect() }
    }

    func connect() {
        guard connectionTask == nil else { return }
        connectionRequested = true
        let id = UUID()
        generation = id
        issue = nil
        restoreIssues = [:]
        phase = .connecting
        connectionTask = Task { [weak self] in await self?.followConnection(id) }
    }

    func disconnect() {
        connectionRequested = false
        generation = UUID()
        connectionTask?.cancel()
        connectionTask = nil
        if let rpc { Task { await rpc.close() } }
        tunnel?.close()
        tunnel = nil
        rpc = nil
        lostConnection()
        phase = .offline
        issue = nil
    }

    func startDaemon() {
        guard !startingDaemon else { return }
        startingDaemon = true
        issue = nil
        let remote = profile
        Task {
            defer { startingDaemon = false }
            do {
                try await remote.startDaemon()
                guard profile == remote else { return }
                disconnect()
                connect()
            } catch {
                if profile == remote { issue = error.localizedDescription }
            }
        }
    }

    private func followConnection(_ id: UUID) async {
        var connectedBefore = false
        var retries = 0
        defer {
            if generation == id {
                connectionTask = nil
                phase = .offline
            }
        }
        while !Task.isCancelled && generation == id {
            var readyAt: ContinuousClock.Instant?
            do {
                let peer = try await HostConnection.open(profile)
                guard generation == id, !Task.isCancelled else { peer.close(); return }
                tunnel = peer
                let client = RPCClient(transport: peer.transport)
                rpc = client
                try await client.initialize()
                guard rpc === client, generation == id, !Task.isCancelled else { peer.close(); return }
                connectedBefore = true
                defaults.set(true, forKey: connectionKey)
                issue = nil

                let reader = Task { await self.receiveEvents(client) }
                let limits = Task { await self.readQuota(client) }
                defer { reader.cancel(); limits.cancel() }
                await restoreWorkspace(client)
                if await client.isOpen, rpc === client, !Task.isCancelled {
                    phase = .online
                    hostMonitor.setConnection(peer)
                    readyAt = .now
                    Task { await self.discoverBackgroundTasks(client) }
                    for thread in Array(conversations.keys) { dispatchNext(thread) }
                    if let catalog = try? await client.request("model/list", ["limit": 100]), rpc === client {
                        models = catalog["data"].array ?? []
                    }
                }
                await reader.value
            } catch is CancellationError {
                break
            } catch {
                if generation == id { issue = error.localizedDescription }
            }
            guard generation == id, !Task.isCancelled else { break }
            let closed = rpc
            rpc = nil
            lostConnection()
            tunnel?.close()
            tunnel = nil
            if let closed { await closed.close() }
            if let readyAt, readyAt.duration(to: .now) >= .seconds(15) { retries = 0 }
            guard generation == id, connectedBefore, retries < 7 else { break }
            phase = .reconnecting
            let seconds = min(12, 1 << retries)
            retries += 1
            do { try await Task.sleep(for: .seconds(seconds)) } catch { break }
        }
    }

    private func restoreWorkspace(_ client: RPCClient) async {
        do { try await loadThreads(client) }
        catch { if rpc === client, !Task.isCancelled { threadListIssue = error.localizedDescription } }
        guard rpc === client, !Task.isCancelled else { return }
        let visible = layout.openThreadIDs
        await withTaskGroup(of: Void.self) { group in
            for thread in visible {
                group.addTask { await self.restoreAfterConnection(thread, client: client) }
            }
        }
        let queued = conversations.keys.filter { conversations[$0]?.outbox.isEmpty == false && !visible.contains($0) }
        for thread in queued { await restoreAfterConnection(thread, client: client) }
    }

    private func restoreAfterConnection(_ thread: String, client: RPCClient) async {
        guard rpc === client, !Task.isCancelled else { return }
        do { try await restore(thread, client: client) }
        catch {
            if rpc === client, !Task.isCancelled, layout.pane(for: thread) != nil {
                restoreIssues[thread] = error.localizedDescription
            }
        }
    }

    private func receiveEvents(_ client: RPCClient) async {
        for await event in client.events {
            guard rpc === client, !Task.isCancelled else { return }
            if case .disconnected(let detail) = event {
                issue = detail
                phase = .reconnecting
                return
            }
            handle(event, client: client)
        }
    }

    private func readQuota(_ client: RPCClient) async {
        guard let snapshot = try? await client.request("account/rateLimits/read"), rpc === client, !Task.isCancelled else { return }
        let initial = AccountQuota.fromSnapshot(snapshot)
        if quotaUpdated { quota.fillMissing(from: initial) }
        else { quota = initial }
    }

    private func lostConnection() {
        hostMonitor.setConnection(nil)
        busy = false
        busyThreads = []
        resumed = []
        approvals = []
        questions = []
        liveFlags = [:]
        backgroundSubscriptions = []
        for task in artifactCaptures.values { task.cancel() }
        artifactCaptures = [:]
        responding = []
        quota = AccountQuota.fromSnapshot(.null)
        quotaUpdated = false
        compacting = []
        freshCompactionUsage = []
        for path in Array(projectPages.keys) { projectPages[path]?.request = nil }
        for thread in Array(conversations.keys) {
            conversations[thread]?.waitingForApproval = false
            conversations[thread]?.waitingForInput = false
            if let sending = conversations[thread]?.outbox.first(where: { $0.delivery == .sending }) {
                setDelivery(thread, sending.id, inFlight.contains(thread) ? .uncertain : .queued)
            }
        }
        uncertain.formUnion(inFlight)
        inFlight.removeAll()
    }

    private func loadThreads(_ client: RPCClient, append: Bool = false) async throws {
        let revisions = statusRevision
        let data = try await client.requestSnapshot("thread/list", ProjectConversations.listRequest(cursor: append ? nextSession : nil))
        guard rpc === client else { return }
        threadListIssue = nil
        let rows = (data["data"].array ?? []).compactMap(ThreadSummary.init)
        let listed = Set(rows.map(\.id))
        if !append {
            threads = layout.openThreadIDs.filter { !listed.contains($0) }.compactMap { conversations[$0]?.thread }
        }
        for thread in rows {
            saveSummary(thread)
            observeListStatus(thread, revisions: revisions)
        }
        nextSession = data["nextCursor"].string
    }

    private func observeListStatus(_ thread: ThreadSummary, revisions: [String: Int]) {
        guard revisions[thread.id] == statusRevision[thread.id], !inFlight.contains(thread.id),
              !compacting.contains(thread.id) else { return }
        var flags: [JSON] = []
        if thread.waiting { flags.append("waitingOnApproval") }
        if thread.waitingForInput == true { flags.append("waitingOnUserInput") }
        liveFlags[thread.id] = flags
        conversations[thread.id]?.waitingForApproval = thread.waiting
        conversations[thread.id]?.waitingForInput = thread.waitingForInput == true
        if thread.status == "active" { activity[thread.id] = activity[thread.id] ?? "" }
        else { activity.removeValue(forKey: thread.id) }
    }

    private func knownThread(_ id: String) -> ThreadSummary? {
        if let summary = conversations[id]?.thread ?? threads.first(where: { $0.id == id }) ?? records[id]?.summary { return summary }
        return projectPages.values.lazy.compactMap { $0.rows.first(where: { $0.id == id }) }.first
    }

    @discardableResult
    private func saveSummary(_ remote: ThreadSummary, includeInRecent: Bool = true) -> ThreadSummary {
        var summary = remote
        if let previous = knownThread(remote.id) {
            if summary.preview?.isEmpty != false { summary.preview = previous.preview }
            if summary.configuredModel == nil {
                summary.configuredModel = previous.configuredModel
                summary.configuredEffort = summary.configuredEffort ?? previous.configuredEffort
            }
        }
        conversations[summary.id]?.thread = summary
        if let index = threads.firstIndex(where: { $0.id == summary.id }) { threads[index] = summary }
        else if includeInRecent { threads.append(summary) }
        if let project = project(for: summary.cwd),
           let index = projectPages[project]?.rows.firstIndex(where: { $0.id == summary.id }) {
            projectPages[project]?.rows[index] = summary
        }
        return summary
    }

    private func renameLocally(_ thread: String, name: String?) {
        guard var summary = knownThread(thread) else { return }
        summary.name = name
        saveSummary(summary)
    }

    func refresh(append: Bool = false) {
        guard let rpc, online, !busy, !append || nextSession != nil else { return }
        perform(rpc) {
            try await self.loadThreads(rpc, append: append)
            if !append { await self.discoverBackgroundTasks(rpc) }
        }
    }

    func open(_ thread: ThreadSummary, split: Bool = false) {
        guard let rpc, online else { return }
        if layout.pane(for: thread.id) != nil {
            updateLayout { $0.open(thread.id, inSplit: split) }
            if conversations[thread.id] == nil || restoreIssues[thread.id] != nil { retryPane(thread.id) }
            return
        }
        guard !split || layout.canOpenSplit else { return }
        show(thread, split: split)
        guard !busyThreads.contains(thread.id) else { return }
        perform(rpc, thread: thread.id, synchronizesHistory: true) { try await self.restore(thread.id, client: rpc) }
    }

    func retryPane(_ thread: String) {
        guard let rpc, online, layout.pane(for: thread) != nil, !busyThreads.contains(thread) else { return }
        perform(rpc, thread: thread, synchronizesHistory: true) { try await self.restore(thread, client: rpc) }
    }

    private func restore(_ thread: String, client: RPCClient) async throws {
        let revision = statusRevision[thread]
        let details = try await client.requestSnapshot("thread/read", ["threadId": .string(thread), "includeTurns": false])
        guard rpc === client, layout.pane(for: thread) != nil || conversations[thread] != nil else { return }
        guard let summary = ThreadSummary(details["thread"]), summary.id == thread else {
            throw ClientError.invalid("Mac mini 未返回这条对话。")
        }
        let merged = saveSummary(summary)
        if conversations[thread] == nil {
            conversations[thread] = makeConversation(merged)
            if focusedID == thread { rememberFolderPickerPath(merged.cwd) }
        }
        if revision == statusRevision[thread] {
            if summary.status == "active" { activity[thread] = activity[thread] ?? "" }
            else { activity.removeValue(forKey: thread) }
            conversations[thread]?.waitingForApproval = summary.waiting
            conversations[thread]?.waitingForInput = summary.waitingForInput == true
        }
        if activity[thread] != nil { try await resume(thread, client: client) }
        try await loadHistory(thread, client: client)
        if let saved = readingAnchor(thread), layout.pane(for: thread) != nil {
            try await loadUntilVisible(saved, thread: thread, client: client)
        }
        reconcileDelivery(thread)
    }

    private func resume(_ thread: String, client: RPCClient) async throws {
        guard !resumed.contains(thread) else { return }
        let reply = try await client.request("thread/resume", ["threadId": .string(thread), "excludeTurns": true])
        guard rpc === client else { return }
        resumed.insert(thread)
        if var summary = ThreadSummary(reply["thread"]) {
            summary.configuredModel = reply["model"].string ?? summary.configuredModel
            summary.configuredEffort = reply["reasoningEffort"].string ?? summary.configuredEffort
            saveSummary(summary)
        }
    }

    func loadEarlier(_ thread: String) {
        guard let rpc, online, conversations[thread]?.nextHistory != nil, !busyThreads.contains(thread) else { return }
        perform(rpc, thread: thread, synchronizesHistory: true) { try await self.loadHistory(thread, client: rpc, older: true) }
    }

    private func loadHistory(_ thread: String, client: RPCClient, older: Bool = false) async throws {
        var request: [String: JSON] = [
            "threadId": .string(thread), "limit": 8, "sortDirection": "desc", "itemsView": "full"
        ]
        if older, let cursor = conversations[thread]?.nextHistory { request["cursor"] = .string(cursor) }
        let revision = statusRevision[thread]
        let data = try await client.requestSnapshot("thread/turns/list", .object(request))
        guard rpc === client, var conversation = conversations[thread] else { return }
        let turns = data["data"].array ?? []
        let history = turns.reversed().flatMap { turn in
            (turn["items"].array ?? []).compactMap { TimelineItem.history($0, turn: turn) }
        }
        if older {
            var known = Set(conversation.items.map(\.id))
            conversation.items = history.filter { known.insert($0.id).inserted } + conversation.items
        } else {
            let existing = Dictionary(conversation.items.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            var known = Set(history.map(\.id))
            let before = conversation.items.prefix { !known.contains($0.id) }
            let earliestOverlap = before.count < conversation.items.count
            let prefix = earliestOverlap ? before.filter { known.insert($0.id).inserted } : []
            conversation.items = prefix + history.map { item in
                guard let live = existing[item.id] else { return item }
                if (item.status == "inProgress" || item.kind == "agentMessage"),
                   live.text.hasPrefix(item.text), live.text.count > item.text.count {
                    var streamed = live
                    streamed.timestamp = TimelineTimestamp.preferred(live.timestamp, fallback: item.timestamp)
                    return streamed
                }
                var stored = item
                stored.timestamp = TimelineTimestamp.preferred(item.timestamp, fallback: live.timestamp)
                return stored
            } + conversation.items.filter { known.insert($0.id).inserted }
            if revision == statusRevision[thread], let newest = turns.first {
                if let active = turns.first(where: { $0["status"] == "inProgress" })?["id"].string {
                    activity[thread] = active
                }
                let turnID = newest["id"].string
                if let end = TimelineTimestamp.date(newest["completedAt"]) {
                    conversation.lastTurnEnd = (turnID, end)
                } else if turnID != conversation.lastTurnEnd?.id {
                    conversation.lastTurnEnd = nil
                }
            }
            if conversation.diff.isEmpty, let newest = turns.first {
                conversation.diff = (newest["items"].array ?? []).flatMap { $0["changes"].array ?? [] }
                    .compactMap { $0["diff"].string }.joined(separator: "\n")
            }
        }
        conversation.nextHistory = data["nextCursor"].string
        conversations[thread] = conversation
        indexArtifacts(history, thread: thread)
        restoreIssues.removeValue(forKey: thread)
    }

    func newChat(in project: String? = nil, split: Bool = false) {
        guard let rpc, online, !busy, !split || layout.canOpenSplit else { return }
        let host = profile
        perform(rpc) {
            guard self.rpc === rpc else { return }
            let directory: String
            if let project {
                guard project.hasPrefix("/") else { throw ClientError.invalid("项目目录必须是 Mac mini 上的绝对路径。") }
                directory = project
            } else {
                directory = try await host.createStandaloneConversationDirectory()
            }
            guard self.rpc === rpc else { return }
            let reply = try await rpc.request("thread/start", [
                "cwd": .string(directory), "approvalPolicy": AccessMode.readOnly.approvalPolicy,
                "sandbox": AccessMode.readOnly.sandbox
            ])
            guard self.rpc === rpc, var thread = ThreadSummary(reply["thread"]) else { return }
            thread.configuredModel = reply["model"].string ?? thread.configuredModel
            thread.configuredEffort = reply["reasoningEffort"].string ?? thread.configuredEffort
            self.threads.insert(thread, at: 0)
            self.resumed.insert(thread.id)
            if !split || self.layout.canOpenSplit { self.show(thread, split: split) }
            else { self.issue = "已创建对话。分屏已满，可在侧栏选择新对话。" }
        }
    }

    func binding<Value>(_ thread: String, _ key: WritableKeyPath<ConversationState, Value>, default fallback: Value) -> Binding<Value> {
        Binding(get: { self.conversations[thread]?[keyPath: key] ?? fallback },
                set: { value in
                    self.conversations[thread]?[keyPath: key] = value
                    if key == \ConversationState.draft { self.saveComposer(thread) }
                })
    }

    func chooseModel(_ model: String, for thread: String) {
        guard var conversation = conversations[thread], conversation.model != model else { return }
        conversation.model = model
        conversation.effort = ""
        conversations[thread] = conversation
    }

    func chooseAccess(_ access: AccessMode, for thread: String) {
        guard conversations[thread] != nil else { return }
        let key = accessKey(thread)
        if access == .readOnly { defaults.removeObject(forKey: key) }
        else { defaults.set(access.rawValue, forKey: key) }
        conversations[thread]?.access = access
    }

    func addAttachments(_ sources: [AttachmentSource], to thread: String) {
        guard !sources.isEmpty, let current = conversations[thread] else { return }
        let space = DraftAttachment.countLimit - current.attachments.count
        let available = DraftAttachment.messageLimit - current.attachments.reduce(0) { $0 + $1.byteCount }
        guard space > 0, available > 0 else {
            conversations[thread]?.attachmentIssue = "每条消息最多 10 个附件，总大小不能超过 100 MB。"
            return
        }
        conversations[thread]?.attachmentImports += 1
        conversations[thread]?.attachmentIssue = nil
        let initial = Task.detached(priority: .userInitiated) {
            var files: [DraftAttachment] = []
            var bytes = 0
            var failures: [String] = []
            for source in sources.prefix(space) {
                do {
                    let file = try DraftAttachment(source)
                    guard bytes + file.byteCount <= available else {
                        throw ClientError.invalid("这条消息的附件总大小不能超过 100 MB。")
                    }
                    files.append(file)
                    bytes += file.byteCount
                } catch {
                    failures.append("\(source.name)：\(error.localizedDescription)")
                }
            }
            if sources.count > space { failures.append("每条消息最多可添加 10 个附件。") }
            return (files, failures)
        }
        Task {
            let (files, failures) = await initial.value
            guard var conversation = conversations[thread], conversation.draftID == current.draftID else { return }
            var bytes = conversation.attachments.reduce(0) { $0 + $1.byteCount }
            var notices = failures
            for file in files {
                guard conversation.attachments.count < DraftAttachment.countLimit,
                      bytes + file.byteCount <= DraftAttachment.messageLimit else {
                    notices.append("\(file.name)：超过本条消息的附件数量或总大小限制。")
                    continue
                }
                conversation.attachments.append(file)
                bytes += file.byteCount
            }
            conversation.attachmentImports -= 1
            if let notice = notices.first {
                conversation.attachmentIssue = notices.count > 1 ? "\(notice) 另有 \(notices.count - 1) 个附件未添加。" : notice
            }
            conversations[thread] = conversation
            saveComposer(thread)
        }
    }

    func removeAttachment(_ id: DraftAttachment.ID, from thread: String) {
        conversations[thread]?.attachments.removeAll { $0.id == id }
        conversations[thread]?.attachmentIssue = nil
        saveComposer(thread)
    }

    func canSend(_ thread: String) -> Bool {
        guard let conversation = conversations[thread], !unrestoredComposer.contains(thread) else { return false }
        return conversation.attachmentImports == 0
            && (!conversation.attachments.isEmpty || !conversation.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func send(_ thread: String) {
        guard canSend(thread), let conversation = conversations[thread] else { return }
        let text = conversation.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = conversation.thread.cwd
        guard text.utf8.count <= 64_000 else { conversations[thread]?.issue = "这条消息超过 64 KB。"; return }
        guard conversation.access != .workspaceWrite || path.hasPrefix("/") && path != "/" else {
            conversations[thread]?.issue = "启用工作区写入前，请打开带项目目录的对话。"
            return
        }
        let next = PendingMessage(text: text, attachments: conversation.attachments, access: conversation.access,
                                  model: conversation.model, effort: conversation.effort, cwd: path,
                                  waitsForIdle: !online || activity[thread] != nil || !conversation.outbox.isEmpty
                                      || busyThreads.contains(thread) || uncertain.contains(thread))
        conversations[thread]?.outbox.append(next)
        conversations[thread]?.draft = ""
        conversations[thread]?.attachments = []
        conversations[thread]?.attachmentIssue = nil
        guard saveComposer(thread) else {
            conversations[thread] = conversation
            return
        }
        dispatchNext(thread)
    }

    func canSteer(_ thread: String) -> Bool {
        online && !busyThreads.contains(thread) && !uncertain.contains(thread)
            && !compacting.contains(thread) && activity[thread]?.isEmpty == false
    }

    func steer(_ message: PendingMessage, thread: String) {
        guard canSteer(thread), let rpc, let turn = activity[thread],
              message.delivery == .queued || message.delivery == .paused else { return }
        dispatch(message, thread: thread, client: rpc, steering: turn)
    }

    func withdraw(_ id: PendingMessage.ID, thread: String) {
        guard var conversation = conversations[thread],
              let index = conversation.outbox.firstIndex(where: { $0.id == id }),
              [.queued, .paused].contains(conversation.outbox[index].delivery) else { return }
        guard conversation.draft.isEmpty, conversation.attachments.isEmpty, conversation.attachmentImports == 0 else {
            conversations[thread]?.issue = "输入框已有草稿，可在队列内直接编辑这条消息。"
            return
        }
        let message = conversation.outbox.remove(at: index)
        conversation.draft = message.text
        conversation.attachments = message.attachments
        conversations[thread] = conversation
        if saveComposer(thread) { dispatchNext(thread) }
    }

    func retry(_ id: PendingMessage.ID, thread: String) {
        guard conversations[thread]?.outbox.first(where: { $0.id == id })?.delivery == .paused else { return }
        setDelivery(thread, id, .queued)
        dispatchNext(thread)
    }

    private func dispatchNext(_ thread: String) {
        guard let rpc, online, !busyThreads.contains(thread), activity[thread] == nil, !uncertain.contains(thread),
              !compacting.contains(thread),
              let message = conversations[thread]?.outbox.first, message.delivery == .queued else { return }
        dispatch(message, thread: thread, client: rpc, steering: nil)
    }

    private func dispatch(_ message: PendingMessage, thread: String, client: RPCClient, steering turn: String?) {
        let remote = profile
        guard setDelivery(thread, message.id, .sending) else { return }
        perform(client, thread: thread) {
            do {
                try await self.resume(thread, client: client)
                guard self.rpc === client, self.online else { return }
                let input = try await self.prepareInput(message, thread: thread, remote: remote)
                guard self.rpc === client, self.online else { return }
                try await self.submit(message, input: input, thread: thread, client: client, steering: turn)
            } catch {
                guard self.rpc === client else { return }
                if self.inFlight.remove(thread) != nil, (error as? ClientError)?.deliveryUncertain == true {
                    self.setDelivery(thread, message.id, .uncertain)
                    self.uncertain.insert(thread)
                } else {
                    self.setDelivery(thread, message.id, .paused)
                }
                throw error
            }
        }
    }

    private func prepareInput(_ message: PendingMessage, thread: String, remote: HostProfile) async throws -> [JSON] {
        guard !message.attachments.isEmpty else { return [UploadedAttachments.textInput(message.text)] }
        if let uploaded = message.uploaded { return uploaded.turnInput(text: message.text) }
        let uploaded = try await remote.uploadAttachments(message.attachments)
        if profile == remote, let index = conversations[thread]?.outbox.firstIndex(where: { $0.id == message.id }) {
            conversations[thread]?.outbox[index].uploaded = uploaded
        }
        return uploaded.turnInput(text: message.text)
    }

    private func submit(_ message: PendingMessage, input: [JSON], thread: String, client: RPCClient,
                        steering turn: String?) async throws {
        if let turn {
            guard activity[thread] == turn else { setDelivery(thread, message.id, .queued); return }
        } else {
            if message.waitsForIdle {
                let details = try await client.request("thread/read", ["threadId": .string(thread), "includeTurns": false])
                guard rpc === client, online else { return }
                if details["thread"]["status"]["type"] == "active" {
                    activity[thread] = activity[thread] ?? ""
                }
            }
            guard activity[thread] == nil else { setDelivery(thread, message.id, .queued); return }
            activity[thread] = ""
        }

        guard saveComposer(thread) else {
            if turn == nil, activity[thread] == "" { activity.removeValue(forKey: thread) }
            throw ClientError.invalid("发送前无法保存本地队列。")
        }
        inFlight.insert(thread)
        do {
            let reply = try await client.request(turn == nil ? "turn/start" : "turn/steer",
                                                 message.parameters(thread: thread, input: input, steering: turn))
            guard rpc === client else { return }
            inFlight.remove(thread)
            if turn == nil, activity[thread] == "", let started = reply["turn"]["id"].string {
                activity[thread] = started
            }
            conversations[thread]?.outbox.removeAll { $0.id == message.id }
            saveComposer(thread)
            recordPreview(thread, text: message.preview)
        } catch {
            guard rpc === client else { return }
            if turn == nil, activity[thread] == "" { activity.removeValue(forKey: thread) }
            if turn != nil, let error = error as? ClientError, case .remote = error {
                inFlight.remove(thread)
                setDelivery(thread, message.id, .queued)
                conversations[thread]?.issue = "当前任务暂时不能插话。消息会留在队列，等这一轮结束后发送。"
                return
            }
            throw error
        }
    }

    @discardableResult
    private func setDelivery(_ thread: String, _ id: PendingMessage.ID, _ delivery: PendingMessage.Delivery) -> Bool {
        guard let index = conversations[thread]?.outbox.firstIndex(where: { $0.id == id }),
              let previous = conversations[thread]?.outbox[index].delivery else { return false }
        conversations[thread]?.outbox[index].delivery = delivery
        if saveComposer(thread) { return true }
        if delivery == .sending { conversations[thread]?.outbox[index].delivery = previous }
        return false
    }

    private func recordPreview(_ thread: String, text: String) {
        guard var summary = conversations[thread]?.thread, summary.preview?.isEmpty != false, !text.isEmpty else { return }
        summary.preview = text
        saveSummary(summary)
    }

    func clearUncertainty(_ thread: String) {
        guard let rpc, online, !busyThreads.contains(thread) else { return }
        perform(rpc, thread: thread) {
            let details = try await rpc.request("thread/read", ["threadId": .string(thread), "includeTurns": false])
            guard self.rpc === rpc else { return }
            if details["thread"]["status"]["type"] == "active" {
                self.conversations[thread]?.issue = "远端已有一轮在运行，完成后可重新发送。"
                return
            }
            try await self.loadHistory(thread, client: rpc)
            guard self.rpc === rpc else { return }
            self.reconcileDelivery(thread)
            self.uncertain.remove(thread)
            self.activity.removeValue(forKey: thread)
            if let message = self.conversations[thread]?.outbox.first(where: { $0.delivery == .uncertain }) {
                self.setDelivery(thread, message.id, .paused)
            }
        }
    }

    func interrupt(_ thread: String) {
        guard let rpc, online, let turn = activity[thread], !turn.isEmpty else { return }
        Task {
            do { _ = try await rpc.request("turn/interrupt", ["threadId": .string(thread), "turnId": .string(turn)]) }
            catch { if self.rpc === rpc { conversations[thread]?.issue = error.localizedDescription } }
        }
    }

    func compactionUnavailable(_ thread: String) -> String? {
        guard online else { return "连接 Mac mini 后可压缩。" }
        if compacting.contains(thread) { return "正在压缩上下文…" }
        if activity[thread] != nil || busyThreads.contains(thread) { return "会话空闲后可压缩。" }
        if uncertain.contains(thread) { return "核对上一条消息的发送状态后可压缩。" }
        guard let conversation = conversations[thread],
              (conversation.usage?.used ?? 0) > 0 || conversation.items.contains(where: { $0.kind == "userMessage" }) else {
            return "当前会话尚无可压缩的历史。"
        }
        return nil
    }

    func compactContext(_ thread: String) {
        guard let client = rpc, compactionUnavailable(thread) == nil else { return }
        compacting.insert(thread)
        freshCompactionUsage.remove(thread)
        perform(client, thread: thread) {
            do {
                try await self.resume(thread, client: client)
                guard self.rpc === client else { return }
                let snapshot = try await client.request("thread/read", ["threadId": .string(thread), "includeTurns": false])
                guard self.rpc === client else { return }
                guard self.activity[thread] == nil, snapshot["thread"]["status"]["type"] != "active" else {
                    throw ClientError.invalid("当前会话还有任务在运行，结束后可压缩。")
                }
                self.activity[thread] = ""
                _ = try await client.request("thread/compact/start", ["threadId": .string(thread)])
            } catch {
                if self.rpc === client {
                    self.compacting.remove(thread)
                    self.freshCompactionUsage.remove(thread)
                    if self.activity[thread] == "" { self.activity.removeValue(forKey: thread) }
                }
                throw error
            }
        }
    }

    func answer(_ approval: Approval, decision: String) {
        guard let rpc, online, let response = approval.response(for: decision), !responding.contains(approval.id),
              approvals.contains(where: { $0.id == approval.id }) else { return }
        responding.insert(approval.id)
        Task {
            do { try await rpc.reply(id: approval.requestID, result: response) }
            catch {
                guard self.rpc === rpc else { return }
                responding.remove(approval.id)
                conversations[approval.threadID]?.issue = "审批结果未确认。\(error.localizedDescription)"
            }
        }
    }

    func rename(_ thread: ThreadSummary, to name: String) {
        guard let rpc, online, !busy else { return }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        perform(rpc) {
            _ = try await rpc.request("thread/name/set", ["threadId": .string(thread.id), "name": .string(title)])
            if self.rpc === rpc { self.renameLocally(thread.id, name: title) }
        }
    }

    func archive(_ thread: ThreadSummary) {
        guard let rpc, online, !busy, !busyThreads.contains(thread.id), activity[thread.id] == nil,
              !uncertain.contains(thread.id), !compacting.contains(thread.id),
              conversations[thread.id]?.outbox.isEmpty != false else { return }
        perform(rpc) {
            _ = try await rpc.request("thread/archive", ["threadId": .string(thread.id)])
            guard self.rpc === rpc else { return }
            if let pane = self.layout.pane(for: thread.id) { self.closePane(pane.id) }
            self.conversations.removeValue(forKey: thread.id)
            self.resumed.remove(thread.id)
            self.threads.removeAll { $0.id == thread.id }
            for path in Array(self.projectPages.keys) {
                self.projectPages[path]?.rows.removeAll { $0.id == thread.id }
            }
            if let path = self.project(for: thread.cwd), self.projectPages[path]?.request != nil {
                self.projectPages[path]?.request = nil
                self.loadProject(path, refresh: true)
            }
            try await self.loadThreads(rpc)
        }
    }

    func directories(at path: String) async throws -> [String] {
        guard let rpc else { throw ClientError.connection("请先连接 Mac mini。") }
        let result = try await rpc.request("fs/readDirectory", ["path": .string(path)])
        return (result["entries"].array ?? []).compactMap { entry in
            guard entry["isDirectory"].bool == true, let name = entry["fileName"].string,
                  name != ".", name != "..", !name.contains("/"), !name.hasPrefix(".") else { return nil }
            return name
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func createDirectory(at path: String) async throws {
        guard let rpc else { throw ClientError.connection("请先连接 Mac mini。") }
        _ = try await rpc.request("fs/createDirectory", ["path": .string(path), "recursive": false])
        guard self.rpc === rpc else { throw ClientError.connection("连接已变更，请核对远端目录。") }
    }

    func projectEntries(root: String, path: String) async throws -> [ProjectEntry] {
        guard let rpc, selected?.cwd == root else {
            throw ClientError.connection("请连接并打开带项目目录的对话。")
        }
        let entry = try await checkProjectPath(root: root, path: path, client: rpc)
        let result = try await rpc.request("fs/readDirectory", ["path": .string(entry.path)])
        return (result["entries"].array ?? []).compactMap(ProjectEntry.init).sorted { first, second in
            if first.directory != second.directory { return first.directory }
            return first.name.localizedStandardCompare(second.name) == .orderedAscending
        }
    }

    func projectFile(root: String, path: String) async throws -> Data {
        guard let rpc, selected?.cwd == root else {
            throw ClientError.connection("请连接并打开带项目目录的对话。")
        }
        return try await readProjectFile(root: root, path: path, client: rpc)
    }

    func conversationFile(_ link: ProjectFileLink, thread: String) async throws -> Data {
        guard let rpc, online else { throw ClientError.connection("请先连接 Mac mini。") }
        guard let root = conversations[thread]?.thread.cwd, !root.isEmpty else {
            throw ClientError.invalid("这条对话没有项目目录。")
        }
        return try await readProjectFile(root: root, path: link.path, client: rpc)
    }

    private func readProjectFile(root: String, path: String, client: RPCClient, limit: Int = 8 * 1024 * 1024) async throws -> Data {
        let entry = try await checkProjectPath(root: root, path: path, client: client)
        guard entry.metadata["isFile"].bool == true, let size = entry.metadata["sizeBytes"].integer, size <= limit else {
            throw ClientError.invalid("只能读取大小已知且不超过 \(limit / (1024 * 1024)) MB 的普通文件。")
        }
        let response = try await client.request("fs/readFile", ["path": .string(entry.path)])
        guard rpc === client else { throw ClientError.connection("连接已变更，请重新打开文件。") }
        guard let base64 = response["dataBase64"].string, let data = Data(base64Encoded: base64), data.count <= limit else {
            throw ClientError.invalid("无法读取文件，或文件在读取时超过大小限制。")
        }
        return data
    }

    private func checkProjectPath(root: String, path: String, client: RPCClient) async throws -> (path: String, metadata: JSON) {
        let rootPath = try ProjectFileLink.scopedPath(root, in: root)
        let target = try ProjectFileLink.scopedPath(path, in: rootPath)
        var candidate = rootPath
        var metadata = try await client.request("fs/getMetadata", ["path": .string(rootPath)])
        if target != rootPath {
            for segment in target.dropFirst(rootPath.count + 1).split(separator: "/") {
                candidate += "/" + segment
                metadata = try await client.request("fs/getMetadata", ["path": .string(candidate)])
                if metadata["isSymlink"].bool == true {
                    throw ClientError.invalid("文件预览不会跟随项目内的符号链接。")
                }
            }
        }
        return (target, metadata)
    }

    private func perform(_ client: RPCClient, thread: String? = nil, synchronizesHistory: Bool = false,
                         _ action: @escaping () async throws -> Void) {
        if let thread {
            busyThreads.insert(thread)
            if synchronizesHistory { restoreIssues.removeValue(forKey: thread) }
            else { conversations[thread]?.issue = nil }
        } else {
            busy = true
            issue = nil
        }
        Task {
            defer {
                if rpc === client {
                    if let thread {
                        busyThreads.remove(thread)
                        dispatchNext(thread)
                    }
                    else { busy = false }
                }
            }
            do { try await action() }
            catch {
                guard rpc === client else { return }
                if let thread {
                    if synchronizesHistory {
                        if layout.pane(for: thread) != nil { restoreIssues[thread] = error.localizedDescription }
                    } else {
                        conversations[thread]?.issue = error.localizedDescription
                    }
                } else { issue = error.localizedDescription }
            }
        }
    }

    private func handle(_ event: RPCEvent, client: RPCClient) {
        switch event {
        case .request(let requestID, let method, let payload):
            if let approval = Approval(id: requestID, method: method, payload: payload) {
                approvals.removeAll { $0.id == approval.id }
                approvals.append(approval)
                notifyTask(approval.threadID, reason: "等待审批")
            } else if let question = ConversationQuestion(id: requestID, method: method, payload: payload) {
                questions.removeAll { $0.id == question.id }
                questions.append(question)
                notifyTask(question.threadID, reason: "等待回答")
            } else {
                issue = "当前版本尚未接入远端请求 \(method)。"
                Task { try? await client.declineUnsupported(id: requestID) }
            }
        case .notification(let name, let data): notify(name, data)
        case .disconnected: break
        }
    }

    private func notify(_ name: String, _ data: JSON) {
        switch name {
        case "account/rateLimits/updated":
            quota.merge(data["rateLimits"])
            quotaUpdated = true
            return
        case "serverRequest/resolved":
            let key = data["requestId"].display
            approvals.removeAll { $0.id == key }
            questions.removeAll { $0.id == key }
            responding.remove(key)
            return
        default: break
        }
        guard let thread = data["threadId"].string else { return }
        switch name {
        case "thread/name/updated":
            renameLocally(thread, name: data["threadName"].string)
        case "thread/settings/updated":
            if var summary = conversations[thread]?.thread, let model = data["threadSettings"]["model"].string {
                summary.configuredModel = model
                summary.configuredEffort = data["threadSettings"]["effort"].string
                saveSummary(summary)
            }
        case "turn/started":
            statusRevision[thread, default: 0] += 1
            activity[thread] = data["turn"]["id"].string ?? ""
            conversations[thread]?.lastTurnEnd = nil
        case "turn/completed":
            if let active = activity[thread], !active.isEmpty, let finished = data["turn"]["id"].string, finished != active { return }
            statusRevision[thread, default: 0] += 1
            activity.removeValue(forKey: thread)
            let turn = data["turn"]
            conversations[thread]?.lastTurnEnd = (turn["id"].string, TimelineTimestamp.date(turn["completedAt"]) ?? .now)
            responding.subtract(approvals.filter { $0.threadID == thread }.map(\.id))
            responding.subtract(questions.filter { $0.threadID == thread }.map(\.id))
            questions.removeAll { $0.threadID == thread }
            approvals.removeAll { $0.threadID == thread }
            conversations[thread]?.waitingForApproval = false
            conversations[thread]?.waitingForInput = false
            if compacting.remove(thread) != nil, freshCompactionUsage.remove(thread) == nil,
               data["turn"]["status"] == "completed" {
                conversations[thread]?.usage = nil
            }
            if let message = turn["error"]["message"].string { conversations[thread]?.issue = message }
            if let status = turn["status"].string, status == "completed" || status == "failed" {
                recordActivity(thread, turn: turn["id"].string, status: status,
                               date: TimelineTimestamp.date(turn["completedAt"]) ?? .now)
            }
            liveFlags.removeValue(forKey: thread)
            if turn["status"] == "completed" { captureArtifacts(thread, turn: turn["id"].string) }
            dispatchNext(thread)
        case "item/started", "item/completed":
            guard let item = TimelineItem.notification(data, completed: name == "item/completed") else { return }
            if name == "item/completed" { indexArtifacts([item], thread: thread) }
            guard conversations[thread] != nil else { return }
            upsert(item, thread: thread)
            if item.kind == "userMessage" { recordPreview(thread, text: item.text) }
            else if item.kind != "reasoning" { recordProgressItem(item.id, thread: thread) }
        case "item/agentMessage/delta", "item/commandExecution/outputDelta":
            guard conversations[thread] != nil, let id = data["itemId"].string, let delta = data["delta"].string else { return }
            let isCommand = name == "item/commandExecution/outputDelta"
            if let index = conversations[thread]?.items.firstIndex(where: { $0.id == id }) {
                if !isCommand || (conversations[thread]?.items[index].text.utf8.count ?? 0) < 160_000 {
                    conversations[thread]?.items[index].text += delta
                }
            } else {
                var item = TimelineItem(id: id, kind: isCommand ? "commandExecution" : "agentMessage",
                                        title: isCommand ? "执行命令" : "Codex", text: delta,
                                        timestamp: TimelineTimestamp(date: .now, approximate: true))
                item.turnID = data["turnId"].string
                item.streaming = !isCommand
                conversations[thread]?.items.append(item)
            }
            recordProgressItem(id, thread: thread)
        case "turn/diff/updated":
            conversations[thread]?.diff = data["diff"].string ?? ""
        case "turn/plan/updated":
            conversations[thread]?.plan = data["plan"].array ?? []
        case "thread/tokenUsage/updated":
            if let usage = ContextUsage(data["tokenUsage"]) {
                conversations[thread]?.usage = usage
                if compacting.contains(thread) { freshCompactionUsage.insert(thread) }
            }
        case "thread/status/changed":
            statusRevision[thread, default: 0] += 1
            let flags = data["status"]["activeFlags"].array ?? []
            liveFlags[thread] = flags
            conversations[thread]?.waitingForApproval = flags.contains("waitingOnApproval")
            conversations[thread]?.waitingForInput = flags.contains("waitingOnUserInput")
            if data["status"]["type"] == "active" {
                activity[thread] = activity[thread] ?? ""
                if online, !resumed.contains(thread), !busyThreads.contains(thread), let rpc {
                    Task { await subscribeBackground(thread, client: rpc) }
                }
            }
            else if !inFlight.contains(thread), activity[thread]?.isEmpty != false {
                activity.removeValue(forKey: thread)
                dispatchNext(thread)
            }
        case "error":
            if data["willRetry"].bool != true, let message = data["error"]["message"].string {
                conversations[thread]?.issue = message
            }
        default: break
        }
    }

    private func recordProgressItem(_ id: String, thread: String) {
        if conversations[thread]?.latestProgressItemID != id {
            conversations[thread]?.latestProgressItemID = id
        }
    }

    private func upsert(_ item: TimelineItem, thread: String) {
        if let index = conversations[thread]?.items.firstIndex(where: { $0.id == item.id }) {
            var updated = item
            if let previous = conversations[thread]?.items[index] {
                if updated.text.isEmpty { updated.text = previous.text }
                if updated.images.isEmpty { updated.images = previous.images }
                updated.commandActivity = updated.commandActivity ?? previous.commandActivity
                updated.turnID = updated.turnID ?? previous.turnID
                updated.clientMessageID = updated.clientMessageID ?? previous.clientMessageID
                updated.timestamp = item.kind == "userMessage"
                    ? TimelineTimestamp.preferred(previous.timestamp, fallback: item.timestamp)
                    : TimelineTimestamp.preferred(item.timestamp, fallback: previous.timestamp)
            }
            conversations[thread]?.items[index] = updated
        } else {
            conversations[thread]?.items.append(item)
        }
    }
}

extension WorkspaceModel {
    func togglePrimaryLayout() {
        primaryLayout.toggle()
        expandedPane = false
        saveWorkspace()
    }

    func toggleFocusMode() {
        guard layout.panes.count > 1, focusedID != nil else { return }
        expandedPane.toggle()
    }

    func exitFocusMode() {
        expandedPane = false
    }

    func focusPane(at index: Int) {
        guard layout.panes.indices.contains(index) else { return }
        updateLayout { $0.focus($0.panes[index].id) }
    }

    func cyclePane(backwards: Bool = false) {
        guard let index = layout.panes.firstIndex(where: { $0.id == layout.focusedPaneID }),
              layout.panes.count > 1 else { return }
        let count = layout.panes.count
        focusPane(at: (index + (backwards ? count - 1 : 1)) % count)
    }

    func dropThread(_ thread: String, pane: ConversationLayout.Pane.ID?) -> Bool {
        guard let summary = knownThread(thread), let rpc, online else { return false }
        if let pane {
            if conversations[thread] == nil { conversations[thread] = makeConversation(summary) }
            updateLayout { $0.place(thread, in: pane) }
            if !busyThreads.contains(thread) {
                perform(rpc, thread: thread, synchronizesHistory: true) { try await self.restore(thread, client: rpc) }
            }
        } else {
            if layout.pane(for: thread) != nil { focus(thread) }
            else if layout.canOpenSplit { open(summary, split: true) }
            else { return false }
        }
        return true
    }

    private func loadContinuity() {
        readingSave?.cancel()
        readingPositions = [:]
        records = [:]
        unrestoredComposer = []
        persistenceIssue = nil
        let storageKey = workspaceKey + ".storage"
        let id = defaults.string(forKey: storageKey).flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(id.uuidString, forKey: storageKey)
        let persistence = WorkspacePersistence(id: id)
        do {
            records = try persistence.load()
            store = persistence
        } catch {
            store = nil
            persistenceIssue = "本地工作记录无法读取。\(error.localizedDescription)"
        }
        for (thread, record) in records where record.summary != nil &&
            (!record.draft.isEmpty || !record.attachments.isEmpty || !record.outbox.isEmpty) {
            if let summary = record.summary { conversations[thread] = makeConversation(summary) }
        }
    }

    private func writeRecords(_ next: [String: WorkspacePersistence.Record]) -> Bool {
        guard let store else { return false }
        do {
            try store.write(next)
            persistenceIssue = nil
            if records != next { records = next }
            return true
        } catch {
            persistenceIssue = "无法保存本地工作记录。\(error.localizedDescription)"
            return false
        }
    }

    private func updateRecord(_ thread: String, _ edit: (inout WorkspacePersistence.Record) -> Void) {
        var entry = records[thread] ?? WorkspacePersistence.Record()
        edit(&entry)
        if let summary = knownThread(thread) { entry.summary = summary }
        guard entry != records[thread] else { return }
        var next = records
        next[thread] = entry.isEmpty ? nil : entry
        _ = writeRecords(next)
    }

    @discardableResult
    private func saveComposer(_ thread: String) -> Bool {
        guard let store, let conversation = conversations[thread], !unrestoredComposer.contains(thread) else { return false }
        do {
            let previous = records[thread] ?? WorkspacePersistence.Record()
            var record = previous
            record.summary = conversation.thread
            record.draft = conversation.draft
            record.attachments = try store.save(conversation.attachments)
            record.outbox = try conversation.outbox.map { try store.save($0) }
            let oldIDs = Set((previous.attachments + previous.outbox.flatMap(\.attachments)).map(\.id))
            let newIDs = Set((record.attachments + record.outbox.flatMap(\.attachments)).map(\.id))
            var next = records
            next[thread] = record.isEmpty ? nil : record
            guard writeRecords(next) else { return false }
            store.discard(oldIDs.subtracting(newIDs))
            return true
        } catch {
            persistenceIssue = "无法保存草稿或附件。\(error.localizedDescription)"
            return false
        }
    }

    func readingAnchor(_ thread: String) -> String? {
        let item = readingPositions[thread] ?? records[thread]?.reading
        return item == "" ? nil : item
    }

    func rememberReading(_ item: String?, thread: String) {
        let marker = item ?? ""
        guard readingPositions[thread] != marker else { return }
        readingPositions[thread] = marker
        readingSave?.cancel()
        readingSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            self?.flushReadingPositions()
        }
    }

    func flushReadingPositions() {
        readingSave?.cancel()
        readingSave = nil
        guard !readingPositions.isEmpty else { return }
        var next = records
        for (thread, item) in readingPositions {
            guard let summary = knownThread(thread) else { continue }
            var entry = next[thread] ?? WorkspacePersistence.Record()
            entry.summary = summary
            entry.reading = item.isEmpty ? nil : item
            next[thread] = entry.isEmpty ? nil : entry
        }
        if next != records { _ = writeRecords(next) }
    }

    private func loadUntilVisible(_ item: String, thread: String, client: RPCClient) async throws {
        while rpc === client, !Task.isCancelled,
              let conversation = conversations[thread],
              !conversation.items.contains(where: { $0.id == item }), let cursor = conversation.nextHistory {
            try await loadHistory(thread, client: client, older: true)
            if conversations[thread]?.nextHistory == cursor { break }
        }
    }

    func editQueued(_ id: UUID, text: String, thread: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = conversations[thread]?.outbox.firstIndex(where: { $0.id == id }),
              let message = conversations[thread]?.outbox[index],
              [.paused, .queued].contains(message.delivery), cleaned.utf8.count <= 64_000,
              !cleaned.isEmpty || !message.attachments.isEmpty else { return }
        conversations[thread]?.outbox[index].text = cleaned
        saveComposer(thread)
    }

    func removeQueued(_ id: UUID, thread: String) {
        guard let index = conversations[thread]?.outbox.firstIndex(where: { $0.id == id }),
              let message = conversations[thread]?.outbox[index], [.paused, .queued].contains(message.delivery) else { return }
        conversations[thread]?.outbox.remove(at: index)
        if saveComposer(thread) { dispatchNext(thread) }
        else { conversations[thread]?.outbox.insert(message, at: index) }
    }

    func moveQueued(_ source: UUID, before target: UUID, thread: String) -> Bool {
        guard source != target, var conversation = conversations[thread],
              let from = conversation.outbox.firstIndex(where: { $0.id == source }),
              let to = conversation.outbox.firstIndex(where: { $0.id == target }),
              [.paused, .queued].contains(conversation.outbox[from].delivery),
              [.paused, .queued].contains(conversation.outbox[to].delivery) else { return false }
        let message = conversation.outbox.remove(at: from)
        conversation.outbox.insert(message, at: to)
        conversations[thread] = conversation
        if saveComposer(thread) { dispatchNext(thread) }
        return true
    }

    private func reconcileDelivery(_ thread: String) {
        guard let conversation = conversations[thread], let message = conversation.outbox.first(where: { $0.delivery == .uncertain }),
              conversation.items.contains(where: {
                  $0.kind == "userMessage" && $0.clientMessageID?.lowercased() == message.id.uuidString.lowercased()
              }) else { return }
        conversations[thread]?.outbox.removeAll { $0.id == message.id }
        uncertain.remove(thread)
        saveComposer(thread)
    }

    func answer(_ question: ConversationQuestion, values: [String: String]) {
        guard let rpc, online, let result = question.response(values), !responding.contains(question.id),
              questions.contains(where: { $0.id == question.id }) else { return }
        responding.insert(question.id)
        Task {
            do { try await rpc.reply(id: question.requestID, result: result) }
            catch {
                guard self.rpc === rpc else { return }
                responding.remove(question.id)
                conversations[question.threadID]?.issue = "回答未确认。\(error.localizedDescription)"
            }
        }
    }

    var inbox: [TaskInboxEntry] {
        let ids = Set(activity.keys).union(records.keys).union(approvals.map(\.threadID)).union(questions.map(\.threadID))
        return ids.compactMap { id -> TaskInboxEntry? in
            let summary = knownThread(id)
            let question = questions.first { $0.threadID == id }
            let approval = approvals.first { $0.threadID == id }
            let unread = records[id]?.unread
            let phase: TaskInboxEntry.Kind
            let detail: String?
            if question != nil || conversations[id]?.waitingForInput == true ||
                (online && activity[id] != nil && liveFlags[id]?.contains("waitingOnUserInput") == true) {
                phase = .question
                detail = question?.prompts.first(where: { !$0.secret })?.question
            } else if approval != nil || conversations[id]?.waitingForApproval == true ||
                (online && activity[id] != nil && liveFlags[id]?.contains("waitingOnApproval") == true) {
                phase = .approval
                detail = approval?.title
            } else if let unread {
                phase = unread.status == "failed" ? .failed : .completed
                detail = nil
            } else if activity[id] != nil {
                phase = online ? .running : .offline
                detail = nil
            } else { return nil }
            return TaskInboxEntry(id: id, title: summary?.title ?? String(id.prefix(12)), kind: phase,
                                  detail: detail, date: unread?.date ?? summary?.updatedAt)
        }.sorted {
            if $0.kind != $1.kind { return $0.kind.rawValue < $1.kind.rawValue }
            if $0.date != $1.date { return ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
            return $0.id < $1.id
        }
    }

    func setTaskNotifications(_ enabled: Bool) {
        notificationEnabled = enabled
        defaults.set(enabled, forKey: "MiniChat.taskNotifications")
        if enabled {
            Task {
                if !(await notifications.enable()) {
                    notificationEnabled = false
                    defaults.set(false, forKey: "MiniChat.taskNotifications")
                    issue = "请在 macOS 系统设置中允许 Mini Chat 发送通知。"
                }
            }
        }
    }

    private func notifyTask(_ thread: String, reason: String, event: String? = nil) {
        guard notificationEnabled, focusedID != thread || !notifications.windowIsActive else { return }
        notifications.post(thread: thread, title: knownThread(thread)?.title ?? "Mini Chat",
                           reason: reason, event: event)
    }

    private func recordActivity(_ thread: String, turn: String?, status: String, date: Date) {
        let previous = records[thread]?.unread
        if previous?.turn == turn, previous?.status == status { return }
        updateRecord(thread) { $0.unread = WorkspaceActivity(date: date, status: status, turn: turn) }
        notifyTask(thread, reason: status == "failed" ? "任务失败" : "任务完成", event: turn)
    }

    func markRead(_ thread: String) {
        guard records[thread]?.unread != nil else { return }
        updateRecord(thread) { $0.unread = nil }
    }

    private func openTaskConversation(_ summary: ThreadSummary) {
        if online, layout.pane(for: summary.id) == nil, !layout.canOpenSplit, previousTaskLayout == nil {
            previousTaskLayout = layout
        }
        open(summary)
    }

    func returnToTaskLayout() {
        guard let saved = previousTaskLayout else { return }
        previousTaskLayout = nil
        updateLayout { $0.restorePanes(from: saved) }
    }

    func openTask(_ id: String) {
        if let summary = knownThread(id) {
            openTaskConversation(summary)
            if records[id]?.unread != nil {
                jump(to: nil, thread: id)
            }
        } else if let rpc, online {
            Task {
                guard let response = try? await rpc.requestSnapshot("thread/read", ["threadId": .string(id), "includeTurns": false]),
                      self.rpc === rpc, let summary = ThreadSummary(response["thread"]) else { return }
                openTaskConversation(summary)
                jump(to: nil, thread: id)
            }
        }
    }

    func jump(to item: String?, thread: String) {
        guard let rpc, online else { return }
        Task {
            if let item {
                while self.rpc === rpc, focusedID == thread, busyThreads.contains(thread) {
                    do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                }
                guard self.rpc === rpc, focusedID == thread else { return }
                try? await loadUntilVisible(item, thread: thread, client: rpc)
            }
            guard self.rpc === rpc, focusedID == thread else { return }
            messageJump = MessageJump(thread: thread, item: item)
        }
    }

    var allArtifacts: [ThreadArtifact] {
        let sorted = records.values.flatMap(\.artifacts)
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        var seen: Set<[String]> = []
        return sorted.filter { seen.insert([$0.thread, $0.turn ?? $0.item, $0.path]).inserted }
    }

    private func indexArtifacts(_ items: [TimelineItem], thread: String) {
        guard let root = knownThread(thread)?.cwd, !root.isEmpty else { return }
        var entries = records[thread]?.artifacts ?? []
        var known = Set(entries.map(\.id))
        let before = entries.count
        for item in items where ["agentMessage", "fileChange", "imageGeneration"].contains(item.kind) {
            var paths = item.fileOutputs
            if item.kind == "agentMessage", item.text.contains("](") {
                let source = item.text.utf8.count <= 16_384 ? item.text :
                    String(decoding: item.text.utf8.suffix(16_384), as: UTF8.self)
                if let text = try? AttributedString(markdown: source) {
                    paths += text.runs.compactMap { run in
                        (run.link ?? run.imageURL).flatMap(ProjectFileLink.init)?.path
                    }
                }
            }
            for image in item.images {
                if case .remote(let path) = image.source { paths.append(path) }
            }
            for path in paths {
                let isImage = item.kind == "imageGeneration"
                let scoped = try? ProjectFileLink.scopedPath(path, in: root)
                guard let target = scoped ?? (isImage && path.hasPrefix("/") ? path : nil) else { continue }
                let entry = ThreadArtifact(thread: thread, item: item.id, turn: item.turnID, path: target,
                                           date: item.timestamp?.date, archivedImage: isImage && scoped == nil)
                if known.insert(entry.id).inserted { entries.append(entry) }
            }
        }
        if entries.count != before { updateRecord(thread) { $0.artifacts = entries } }
        for item in items where item.kind == "imageGeneration" {
            for (index, image) in item.images.enumerated() {
                if case .embedded = image.source { archiveEmbeddedImage(image, item: item, index: index, thread: thread, root: root) }
            }
        }
    }

    private func archiveEmbeddedImage(_ image: ConversationImage, item: TimelineItem, index: Int, thread: String, root: String) {
        let hint = "\(item.id)-\(index)"
        let prefix = "embedded:" + hint
        guard records[thread]?.artifacts.contains(where: { $0.path.hasPrefix(prefix + ".") }) != true else { return }
        let host = profile
        let storeID = store?.root
        Task {
            guard let original = try? await image.loadOriginal(using: host, project: root),
                  store?.root == storeID else { return }
            let suffix = original.contentType.preferredFilenameExtension ?? "png"
            let entry = ThreadArtifact(thread: thread, item: item.id, turn: item.turnID,
                                       path: prefix + "." + suffix, date: item.timestamp?.date,
                                       archivedImage: false)
            updateRecord(thread) { record in
                if !record.artifacts.contains(entry) { record.artifacts.append(entry) }
            }
            if let cache = artifactCache(entry) { try? writeArtifact(original.data, to: cache) }
        }
    }

    private func captureArtifacts(_ thread: String, turn: String?) {
        guard let turn, let rpc, let root = knownThread(thread)?.cwd else { return }
        let family = allArtifacts.filter { $0.thread == thread && $0.turn == turn && !$0.path.hasPrefix("embedded:") }
        guard !family.isEmpty else { return }
        let key = thread + "#" + turn
        artifactCaptures[key]?.cancel()
        artifactCaptures[key] = Task {
            defer { artifactCaptures[key] = nil }
            var savedBytes = 0
            for artifact in family.prefix(12) {
                guard !Task.isCancelled, self.rpc === rpc, savedBytes < 32 * 1024 * 1024 else { return }
                guard !hasCachedArtifact(artifact), !artifact.archivedImage,
                      let data = try? await readProjectFile(root: root, path: artifact.path, client: rpc),
                      let cache = artifactCache(artifact), !Task.isCancelled, self.rpc === rpc else { continue }
                do { try writeArtifact(data, to: cache); savedBytes += data.count } catch { continue }
            }
        }
    }

    func artifactData(_ artifact: ThreadArtifact) async throws -> Data {
        if let cached = artifactCache(artifact), let data = try? Data(contentsOf: cached, options: .mappedIfSafe) {
            return data
        }
        if artifact.path.hasPrefix("embedded:") { throw ClientError.invalid("本地图片快照不可用，请在原始消息中打开。") }
        guard let rpc, online, let root = knownThread(artifact.thread)?.cwd else {
            throw ClientError.connection("请先连接 Mac mini。")
        }
        let data: Data
        if artifact.archivedImage {
            data = try await profile.fetchConversationImage(path: artifact.path, project: root)
        } else {
            data = try await readProjectFile(root: root, path: artifact.path, client: rpc, limit: 40 * 1024 * 1024)
        }
        guard self.rpc === rpc else { throw CancellationError() }
        if !hasLaterArtifact(artifact), let url = artifactCache(artifact) { try? writeArtifact(data, to: url) }
        return data
    }

    func dragArtifact(_ artifact: ThreadArtifact) async throws -> URL {
        if let cached = artifactCache(artifact), FileManager.default.fileExists(atPath: cached.path) { return cached }
        let data = try await artifactData(artifact)
        if let cached = artifactCache(artifact), FileManager.default.fileExists(atPath: cached.path) { return cached }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent(artifact.name)
        try writeArtifact(data, to: url)
        return url
    }

    func hasLaterArtifact(_ artifact: ThreadArtifact) -> Bool {
        guard let entries = records[artifact.thread]?.artifacts,
              let index = entries.firstIndex(of: artifact) else { return false }
        return entries.contains { other in
            guard other.path == artifact.path, other.id != artifact.id,
                  other.turn == nil || other.turn != artifact.turn else { return false }
            if let date = artifact.date, let otherDate = other.date, date != otherDate { return otherDate > date }
            return (entries.firstIndex(of: other) ?? 0) > index
        }
    }

    func hasCachedArtifact(_ artifact: ThreadArtifact) -> Bool {
        artifactCache(artifact).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    private func artifactCache(_ artifact: ThreadArtifact) -> URL? {
        guard let store, let index = records[artifact.thread]?.artifacts.firstIndex(of: artifact),
              let thread = artifact.thread.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              !thread.isEmpty, !artifact.name.isEmpty, artifact.name != ".", artifact.name != ".." else { return nil }
        return store.root.appendingPathComponent("Artifacts").appendingPathComponent(thread)
            .appendingPathComponent(String(index)).appendingPathComponent(artifact.name)
    }

    private func writeArtifact(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
    }

    private func discoverBackgroundTasks(_ client: RPCClient) async {
        var ids = Set(activity.keys)
        if let loaded = try? await client.request("thread/loaded/list", [:]) {
            ids.formUnion((loaded["data"].array ?? []).compactMap(\.string))
        }
        ids.subtract(layout.openThreadIDs)
        let pending = ids.sorted()
        for offset in stride(from: 0, to: pending.count, by: 8) {
            guard rpc === client, online, !Task.isCancelled else { return }
            await withTaskGroup(of: Void.self) { group in
                for id in pending[offset..<min(offset + 8, pending.count)] {
                    group.addTask { await self.subscribeBackground(id, client: client) }
                }
            }
        }
    }

    private func subscribeBackground(_ thread: String, client: RPCClient) async {
        guard rpc === client, online, !resumed.contains(thread), !busyThreads.contains(thread),
              backgroundSubscriptions.insert(thread).inserted else { return }
        defer { if rpc === client { backgroundSubscriptions.remove(thread) } }
        let revision = statusRevision[thread]
        guard let state = try? await client.requestSnapshot("thread/read", ["threadId": .string(thread), "includeTurns": false]),
              rpc === client, let summary = ThreadSummary(state["thread"]) else { return }
        saveSummary(summary)
        observeListStatus(summary, revisions: revision.map { [thread: $0] } ?? [:])
        if activity[thread] != nil { try? await resume(thread, client: client) }
    }

    var searchableThreads: [ThreadSummary] {
        var seen: Set<String> = []
        return (threads + projectPages.values.flatMap(\.rows) + records.values.compactMap(\.summary))
            .filter { seen.insert($0.id).inserted }
    }

    func searchConversations(_ query: String) async throws -> [ThreadSummary] {
        guard let rpc, online else { return [] }
        let result = try await rpc.request("thread/list", [
            "limit": 40, "searchTerm": .string(query), "sortKey": "updated_at",
            "modelProviders": [], "sourceKinds": ["cli", "vscode", "exec", "appServer", "unknown"]
        ])
        guard self.rpc === rpc else { return [] }
        return (result["data"].array ?? []).compactMap(ThreadSummary.init)
            .filter { $0.title.localizedCaseInsensitiveContains(query) }
    }
}
