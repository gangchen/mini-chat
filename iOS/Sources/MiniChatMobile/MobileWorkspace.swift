import Combine
import Foundation
import MiniChatCore

public struct MobileModel: Identifiable {
    public let id: String
    public let name: String
    public let efforts: [String]
    public let isDefault: Bool

    init?(_ json: JSON) {
        guard let id = json["model"].string ?? json["id"].string, !id.isEmpty else { return nil }
        self.id = id
        name = json["displayName"].string ?? id
        efforts = json["supportedReasoningEfforts"].array?.compactMap { $0["reasoningEffort"].string } ?? []
        isDefault = json["isDefault"].bool == true
    }
}

public struct MobileConversation {
    public var thread: ThreadSummary
    public var items: [TimelineItem] = []
    public var nextCursor: String?
    public var activity: String?
    public var usage: ContextUsage?
    public var loading = false
    public var sending = false
    public var uncertain = false
    public var waitingForApproval = false
    public var issue: String?
    public var access = AccessMode.readOnly
    public var model: String?
    public var effort: String?
    public var draft = ""
    public var photo: Data?
}

@MainActor
public final class MobileWorkspace: ObservableObject {
    public enum Phase: String { case offline = "未连接", connecting = "正在连接", online = "已连接", reconnecting = "正在重连" }

    @Published public private(set) var host: MobileHost
    @Published public private(set) var phase: Phase = .offline
    @Published public private(set) var issue: String?
    @Published public private(set) var quota = AccountQuota.fromSnapshot(.null)
    @Published public private(set) var models: [MobileModel] = []
    @Published public private(set) var threads: [ThreadSummary] = []
    @Published public private(set) var conversations: [String: MobileConversation] = [:]
    @Published public private(set) var approvals: [Approval] = []
    @Published public private(set) var listing = false
    @Published public private(set) var nextSessions: String?
    @Published public private(set) var selectedID: String?

    private let defaults: UserDefaults
    private let loadIdentity: () throws -> PhoneIdentity
    private let profileKey = "MiniChatPhone.host"
    private var connection: MobileSSHConnection?
    private var rpc: RPCClient?
    private var pump: Task<Void, Never>?
    private var generation = UUID()
    private var subscriptions: Set<String> = []
    private var inFlight: Set<String> = []
    private var activityRevision: [String: Int] = [:]
    private var requested = false
    private var foreground = true
    private var quotaUpdated = false

    public convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, loadIdentity: PhoneIdentity.loadOrCreate)
    }

    init(defaults: UserDefaults, loadIdentity: @escaping () throws -> PhoneIdentity) {
        self.defaults = defaults
        self.loadIdentity = loadIdentity
        host = defaults.data(forKey: profileKey).flatMap { try? JSONDecoder().decode(MobileHost.self, from: $0) } ?? MobileHost()
        selectedID = defaults.string(forKey: lastThreadKey)
        requested = host.isConfigured
    }

    public var connected: Bool { phase == .online }

    private var lastThreadKey: String { "MiniChatPhone.last.\(host.user)@\(host.address):\(host.port):\(host.socketPath)" }

    public func configure(_ profile: MobileHost) {
        let profile = profile.trimmed()
        if profile != host {
            stopConnection()
            host = profile
            defaults.set(try? JSONEncoder().encode(profile), forKey: profileKey)
            threads = []
            conversations = [:]
            activityRevision = [:]
            nextSessions = nil
            quota = AccountQuota.fromSnapshot(.null)
            models = []
            selectedID = defaults.string(forKey: lastThreadKey)
        }
        connect()
    }

    public func connect() {
        guard host.isConfigured else { issue = "请先设置 Mac mini 的 SSH 连接。"; return }
        requested = true
        guard foreground, pump == nil else { return }
        let ticket = UUID()
        generation = ticket
        phase = .connecting
        issue = nil
        let profile = host
        pump = Task { [weak self] in await self?.run(profile, ticket: ticket) }
    }

    public func disconnect() {
        requested = false
        stopConnection()
        issue = nil
    }

    public func setForeground(_ active: Bool) {
        guard foreground != active else {
            if active, requested { connect() }
            return
        }
        foreground = active
        if active {
            if requested { connect() }
        } else {
            stopConnection()
        }
    }

    private func stopConnection() {
        generation = UUID()
        pump?.cancel()
        pump = nil
        tearDown()
        phase = .offline
    }

    private func tearDown() {
        if let rpc { Task { await rpc.close() } }
        rpc = nil
        connection?.close()
        connection = nil
        listing = false
        subscriptions = []
        approvals = []
        quotaUpdated = false
        for thread in inFlight {
            conversations[thread]?.uncertain = true
        }
        inFlight = []
        for id in conversations.keys {
            conversations[id]?.sending = false
            conversations[id]?.loading = false
            conversations[id]?.waitingForApproval = false
        }
    }

    private func run(_ host: MobileHost, ticket: UUID) async {
        var retries = 0
        var connectedOnce = false
        defer {
            if generation == ticket {
                phase = .offline
                pump = nil
            }
        }
        while generation == ticket, foreground, !Task.isCancelled {
            var readyAt: ContinuousClock.Instant?
            do {
                let identity = try loadIdentity()
                let peer = try await MobileSSHConnection.open(host: host, identity: identity)
                guard generation == ticket, !Task.isCancelled else { peer.close(); return }
                connection = peer
                let client = RPCClient(transport: peer.transport)
                rpc = client
                try await client.initialize()
                guard rpc === client, !Task.isCancelled else { return }
                connectedOnce = true
                issue = nil
                phase = .online
                readyAt = .now
                let events = Task { await self.receive(client) }
                let quotaReader = Task { await self.readQuota(client) }
                let modelReader = Task { await self.readModels(client) }
                defer { events.cancel(); quotaReader.cancel(); modelReader.cancel() }
                await refresh()
                if let selectedID, rpc === client, !Task.isCancelled {
                    await open(selectedID)
                }
                await events.value
            } catch is CancellationError {
                break
            } catch {
                if generation == ticket { issue = error.localizedDescription }
            }
            guard generation == ticket, foreground, !Task.isCancelled else { break }
            tearDown()
            if let readyAt, readyAt.duration(to: .now) >= .seconds(15) { retries = 0 }
            guard connectedOnce, retries < 5 else { break }
            phase = .reconnecting
            let delay = min(8, 1 << retries)
            retries += 1
            do { try await Task.sleep(for: .seconds(delay)) } catch { break }
        }
    }

    public func refresh(more: Bool = false) async {
        guard let client = rpc, !listing, !more || nextSessions != nil else { return }
        listing = true
        defer { if rpc === client { listing = false } }
        do {
            let reply = try await client.requestSnapshot("thread/list",
                ProjectConversations.listRequest(cursor: more ? nextSessions : nil, limit: 50))
            guard rpc === client else { return }
            let rows = (reply["data"].array ?? []).compactMap(ThreadSummary.init)
            if more {
                let existing = Set(threads.map(\.id))
                threads += rows.filter { !existing.contains($0.id) }
            } else {
                threads = rows
            }
            nextSessions = reply["nextCursor"].string
            issue = nil
        } catch is CancellationError {
            return
        } catch {
            if rpc === client, connected { issue = error.localizedDescription }
        }
    }

    public func select(_ thread: String?) {
        selectedID = thread
        defaults.set(thread, forKey: lastThreadKey)
    }

    public func open(_ id: String) async {
        if conversations[id] == nil, let row = threads.first(where: { $0.id == id }) {
            conversations[id] = MobileConversation(thread: row, waitingForApproval: row.waiting)
        }
        guard let client = rpc, conversations[id]?.loading != true, !subscriptions.contains(id) else { return }
        await sync(id, client: client, older: false)
    }

    public func reload(_ id: String, older: Bool = false) async {
        guard let client = rpc, conversations[id]?.loading != true,
              !older || conversations[id]?.nextCursor != nil else { return }
        await sync(id, client: client, older: older)
    }

    private func sync(_ id: String, client: RPCClient, older: Bool) async {
        let revision = activityRevision[id]
        if conversations[id] == nil {
            guard let seed = ThreadSummary(["id": .string(id)]) else { return }
            conversations[id] = MobileConversation(thread: seed)
        }
        conversations[id]?.loading = true
        defer { if rpc === client { conversations[id]?.loading = false } }
        do {
            if !subscriptions.contains(id) {
                let resumed = try await client.request("thread/resume", ["threadId": .string(id), "excludeTurns": true])
                guard rpc === client else { return }
                if var thread = ThreadSummary(resumed["thread"]) {
                    thread.configuredModel = resumed["model"].string ?? thread.configuredModel
                    thread.configuredEffort = resumed["reasoningEffort"].string ?? thread.configuredEffort
                    store(thread)
                    if activityRevision[id] == revision {
                        conversations[id]?.waitingForApproval = thread.waiting
                        conversations[id]?.activity = thread.status == "active" ? "" : nil
                    }
                }
            }
            var params: [String: JSON] = ["threadId": .string(id), "limit": 6, "itemsView": "full", "sortDirection": "desc"]
            if older, let cursor = conversations[id]?.nextCursor { params["cursor"] = .string(cursor) }
            let reply = try await client.requestSnapshot("thread/turns/list", .object(params))
            guard rpc === client, var detail = conversations[id] else { return }
            let turns = reply["data"].array ?? []
            let history = turns.reversed().flatMap { turn in
                (turn["items"].array ?? []).compactMap { TimelineItem.history($0, turn: turn) }
            }
            detail.items = Self.merge(stored: history, existing: detail.items, older: older)
            if !older, activityRevision[id] == revision {
                detail.activity = turns.first(where: { $0["status"] == "inProgress" })?["id"].string ?? detail.activity
            }
            detail.nextCursor = reply["nextCursor"].string
            detail.issue = nil
            conversations[id] = detail
            subscriptions.insert(id)
        } catch is CancellationError {
            return
        } catch {
            if rpc === client { conversations[id]?.issue = error.localizedDescription }
        }
    }

    nonisolated static func merge(stored: [TimelineItem], existing: [TimelineItem], older: Bool) -> [TimelineItem] {
        if older {
            var known = Set(existing.map(\.id))
            return stored.filter { known.insert($0.id).inserted } + existing
        }
        var restored = Set(stored.map(\.id))
        let live = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { _, latter in latter })
        let untouched = existing.prefix { !restored.contains($0.id) }
        let before = untouched.count < existing.count ? untouched.filter { restored.insert($0.id).inserted } : []
        let current = stored.map { item in
            guard let update = live[item.id], update.text.hasPrefix(item.text),
                  update.text.count > item.text.count else { return item }
            return update
        }
        return before + current + existing.filter { restored.insert($0.id).inserted }
    }

    public func newChat(in directory: String?) async -> String? {
        guard let client = rpc, connected else { return nil }
        var body: [String: JSON] = ["approvalPolicy": "never", "sandbox": "read-only"]
        if let directory, directory.hasPrefix("/") { body["cwd"] = .string(directory) }
        do {
            let response = try await client.request("thread/start", .object(body))
            guard rpc === client, var thread = ThreadSummary(response["thread"]) else { return nil }
            thread.configuredModel = response["model"].string ?? thread.configuredModel
            thread.configuredEffort = response["reasoningEffort"].string ?? thread.configuredEffort
            conversations[thread.id] = MobileConversation(thread: thread)
            subscriptions.insert(thread.id)
            store(thread)
            select(thread.id)
            return thread.id
        } catch {
            if rpc === client { issue = error.localizedDescription }
            return nil
        }
    }

    public func updateDraft(_ id: String, _ draft: String) { conversations[id]?.draft = draft }
    public func updatePhoto(_ id: String, _ photo: Data?) { conversations[id]?.photo = photo }
    public func setAccess(_ id: String, _ access: AccessMode) { conversations[id]?.access = access }

    public func selectModel(_ id: String, _ model: String?) {
        conversations[id]?.model = model
        conversations[id]?.effort = nil
    }

    public func selectEffort(_ id: String, _ effort: String?) { conversations[id]?.effort = effort }

    public func canSend(_ id: String) -> Bool {
        guard connected, let chat = conversations[id], !chat.loading, !chat.sending, !chat.uncertain, chat.activity == nil else { return false }
        return !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || chat.photo != nil
    }

    public func send(_ id: String) async {
        guard let client = rpc, let chat = conversations[id], canSend(id) else { return }
        let text = chat.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 64_000 else { conversations[id]?.issue = "这条消息超过 64 KB。"; return }
        guard chat.access != .workspaceWrite || chat.thread.cwd.hasPrefix("/") else {
            conversations[id]?.issue = "当前会话没有可写的项目目录。"
            return
        }
        conversations[id]?.sending = true
        conversations[id]?.issue = nil
        defer { if rpc === client { conversations[id]?.sending = false } }
        do {
            if !subscriptions.contains(id) {
                _ = try await client.request("thread/resume", ["threadId": .string(id), "excludeTurns": true])
                guard rpc === client else { return }
                subscriptions.insert(id)
            }
            var input = text.isEmpty ? [] : [UploadedAttachments.textInput(text)]
            if let photo = chat.photo {
                input.append(["type": "image", "url": .string("data:image/jpeg;base64," + photo.base64EncodedString())])
            }
            conversations[id]?.activity = ""
            inFlight.insert(id)
            var parameters: [String: JSON] = [
                "threadId": .string(id), "approvalPolicy": chat.access.approvalPolicy,
                "sandboxPolicy": chat.access.turnPolicy(cwd: chat.thread.cwd), "input": .array(input),
                "clientUserMessageId": .string(UUID().uuidString)
            ]
            if let model = chat.model { parameters["model"] = .string(model) }
            if let effort = chat.effort { parameters["effort"] = .string(effort) }
            let response = try await client.request("turn/start", .object(parameters))
            guard rpc === client else { return }
            inFlight.remove(id)
            if conversations[id]?.activity == "" { conversations[id]?.activity = response["turn"]["id"].string ?? "" }
            if conversations[id]?.draft == chat.draft { conversations[id]?.draft = "" }
            if conversations[id]?.photo == chat.photo { conversations[id]?.photo = nil }
        } catch {
            guard rpc === client else { return }
            if inFlight.remove(id) != nil, (error as? ClientError)?.deliveryUncertain == true {
                conversations[id]?.uncertain = true
            }
            if conversations[id]?.activity == "" { conversations[id]?.activity = nil }
            conversations[id]?.issue = error.localizedDescription
        }
    }

    public func acknowledgeUncertainty(_ id: String) {
        conversations[id]?.uncertain = false
        conversations[id]?.issue = nil
    }

    public func interrupt(_ id: String) async {
        guard let client = rpc, let turn = conversations[id]?.activity, !turn.isEmpty else { return }
        do {
            _ = try await client.request("turn/interrupt", ["threadId": .string(id), "turnId": .string(turn)])
        } catch {
            if rpc === client { conversations[id]?.issue = error.localizedDescription }
        }
    }

    public func answer(_ approval: Approval, choice: String) async {
        guard let client = rpc, let response = approval.response(for: choice),
              approvals.contains(where: { $0.id == approval.id }) else { return }
        approvals.removeAll { $0.id == approval.id }
        do {
            try await client.reply(id: approval.requestID, result: response)
        } catch {
            if rpc === client { conversations[approval.threadID]?.issue = error.localizedDescription }
        }
    }

    private func receive(_ client: RPCClient) async {
        for await event in client.events {
            guard rpc === client, !Task.isCancelled else { return }
            switch event {
            case .notification(let method, let data): notify(method, data)
            case .request(let id, let method, let data):
                if let approval = Approval(id: id, method: method, payload: data) {
                    approvals.removeAll { $0.id == approval.id }
                    approvals.append(approval)
                } else {
                    try? await client.declineUnsupported(id: id)
                }
            case .disconnected(let detail):
                phase = .reconnecting
                issue = detail
                return
            }
        }
    }

    private func readQuota(_ client: RPCClient) async {
        guard let snapshot = try? await client.request("account/rateLimits/read"), rpc === client else { return }
        let read = AccountQuota.fromSnapshot(snapshot)
        if quotaUpdated { quota.fillMissing(from: read) } else { quota = read }
    }

    private func readModels(_ client: RPCClient) async {
        guard let snapshot = try? await client.request("model/list", ["limit": 100]), rpc === client else { return }
        models = (snapshot["data"].array ?? []).compactMap(MobileModel.init)
    }

    private func store(_ thread: ThreadSummary) {
        if let index = threads.firstIndex(where: { $0.id == thread.id }) { threads[index] = thread }
        else { threads.insert(thread, at: 0) }
        conversations[thread.id]?.thread = thread
    }

    private func notify(_ method: String, _ data: JSON) {
        switch method {
        case "account/rateLimits/updated":
            quota.merge(data["rateLimits"])
            quotaUpdated = true
            return
        case "serverRequest/resolved":
            let request = data["requestId"].display
            approvals.removeAll { $0.id == request }
            return
        default: break
        }
        guard let id = data["threadId"].string else { return }
        if method == "thread/name/updated", var thread = conversations[id]?.thread ?? threads.first(where: { $0.id == id }) {
            thread.name = data["threadName"].string
            store(thread)
        }
        guard conversations[id] != nil else { return }
        switch method {
        case "turn/started":
            activityRevision[id, default: 0] += 1
            conversations[id]?.activity = data["turn"]["id"].string ?? ""
        case "turn/completed":
            if let active = conversations[id]?.activity, !active.isEmpty,
               let finished = data["turn"]["id"].string, active != finished { return }
            activityRevision[id, default: 0] += 1
            conversations[id]?.activity = nil
            conversations[id]?.waitingForApproval = false
            approvals.removeAll { $0.threadID == id }
            if let error = data["turn"]["error"]["message"].string { conversations[id]?.issue = error }
        case "thread/status/changed":
            activityRevision[id, default: 0] += 1
            let status = data["status"]
            conversations[id]?.waitingForApproval = status["activeFlags"].array?.contains("waitingOnApproval") == true
            if status["type"] == "active", conversations[id]?.activity == nil { conversations[id]?.activity = "" }
            else if status["type"] != "active", !inFlight.contains(id), conversations[id]?.activity == "" {
                conversations[id]?.activity = nil
            }
        case "item/started", "item/completed":
            if var item = TimelineItem.notification(data, completed: method == "item/completed") {
                if let index = conversations[id]?.items.firstIndex(where: { $0.id == item.id }),
                   let prior = conversations[id]?.items[index] {
                    if item.text.isEmpty { item.text = prior.text }
                    if item.images.isEmpty { item.images = prior.images }
                    item.timestamp = TimelineTimestamp.preferred(item.timestamp, fallback: prior.timestamp)
                    conversations[id]?.items[index] = item
                } else { conversations[id]?.items.append(item) }
                if item.kind == "userMessage", var thread = conversations[id]?.thread, thread.preview?.isEmpty != false {
                    thread.preview = item.text.isEmpty ? "图片" : item.text
                    store(thread)
                }
            }
        case "item/agentMessage/delta":
            guard let item = data["itemId"].string, let delta = data["delta"].string else { return }
            if let index = conversations[id]?.items.firstIndex(where: { $0.id == item }) {
                conversations[id]?.items[index].text += delta
            } else {
                conversations[id]?.items.append(.init(id: item, kind: "agentMessage", title: "Codex", text: delta,
                                                     timestamp: .init(date: .now, approximate: true)))
            }
        case "thread/tokenUsage/updated":
            if let usage = ContextUsage(data["tokenUsage"]) { conversations[id]?.usage = usage }
        case "error":
            if data["willRetry"].bool != true, let error = data["error"]["message"].string {
                conversations[id]?.issue = error
            }
        default: break
        }
    }

    public func projectData(_ path: String, thread: String) async throws -> Data {
        guard let client = rpc, connected, let directory = conversations[thread]?.thread.cwd else {
            throw ClientError.connection("请连接 Mac mini 并打开项目对话。")
        }
        let root = try ProjectFileLink.scopedPath(directory, in: directory)
        let target = try ProjectFileLink.scopedPath(path, in: root)
        guard target != root else { throw ClientError.invalid("请选择项目内的文件。") }
        var candidate = root
        var metadata: JSON = .null
        for segment in target.dropFirst(root.count + 1).split(separator: "/") {
            candidate += "/" + segment
            metadata = try await client.request("fs/getMetadata", ["path": .string(candidate)])
            if metadata["isSymlink"].bool == true { throw ClientError.invalid("项目文件预览不跟随符号链接。") }
        }
        let limit = 8 * 1024 * 1024
        guard metadata["isFile"].bool == true, let size = metadata["sizeBytes"].integer, size <= limit else {
            throw ClientError.invalid("请选择大小不超过 8 MB 的普通文件。")
        }
        let reply = try await client.request("fs/readFile", ["path": .string(target)])
        guard rpc === client, let base64 = reply["dataBase64"].string,
              let data = Data(base64Encoded: base64), data.count <= limit else {
            throw ClientError.connection("无法读取远端文件。")
        }
        return data
    }
}
