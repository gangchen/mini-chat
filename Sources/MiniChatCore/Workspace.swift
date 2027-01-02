import Foundation

public struct ThreadSummary: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public var name: String?
    public var preview: String?
    public var configuredModel: String?
    public var configuredEffort: String?
    public let cwd: String
    public let status: String
    public let waiting: Bool
    package let updatedAt: Date?
    package let waitingForInput: Bool?
    public var title: String {
        if let name, !name.isEmpty { return name }
        let words = preview?.prefix(500).split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
        guard !words.isEmpty else { return "新对话" }
        return words.count > 48 ? String(words.prefix(48)) + "…" : words
    }

    public init?(_ object: JSON) {
        guard let id = object["id"].string else { return nil }
        self.id = id
        name = object["name"].string
        preview = object["preview"].string
        configuredModel = object["model"].string
        configuredEffort = object["reasoningEffort"].string
        cwd = object["cwd"].string ?? ""
        status = object["status"]["type"].string ?? "unknown"
        waiting = object["status"]["activeFlags"].array?.contains("waitingOnApproval") == true
        updatedAt = TimelineTimestamp.date(object["updatedAt"])
        waitingForInput = object["status"]["activeFlags"].array?.contains("waitingOnUserInput")
    }
}

public struct ContextUsage: Equatable {
    public let used: Int
    public let capacity: Int?

    public init?(_ usage: JSON) {
        guard let used = usage["last"]["totalTokens"].integer, used >= 0 else { return nil }
        self.used = used
        capacity = usage["modelContextWindow"].integer.flatMap { $0 > 0 ? $0 : nil }
    }

    public var remaining: Int? { capacity.map { max(0, $0 - used) } }
    public var remainingPercent: Int? {
        guard let capacity, let remaining else { return nil }
        return Int((100 * Double(remaining) / Double(capacity)).rounded(.down))
    }
}

public struct AccountQuota: Equatable {
    public struct Window: Equatable {
        public let remainingPercent: Int
        public let durationMinutes: Int?
        public let resetTime: Date?

        fileprivate init?(_ json: JSON, previous: Self?) {
            guard let used = json["usedPercent"].integer else { return nil }
            remainingPercent = 100 - min(100, max(0, used))
            durationMinutes = json["windowDurationMins"].integer ?? previous?.durationMinutes
            resetTime = json["resetsAt"].integer.map { Date(timeIntervalSince1970: TimeInterval($0)) }
                ?? previous?.resetTime
        }
    }

    public private(set) var primary: Window?
    public private(set) var secondary: Window?

    public static func fromSnapshot(_ response: JSON) -> Self {
        var quota = Self()
        quota.merge(response["rateLimitsByLimitId"]["codex"].object != nil
            ? response["rateLimitsByLimitId"]["codex"] : response["rateLimits"])
        return quota
    }

    public mutating func merge(_ update: JSON) {
        if let id = update["limitId"].string, id != "codex" { return }
        primary = Window(update["primary"], previous: primary) ?? primary
        secondary = Window(update["secondary"], previous: secondary) ?? secondary
    }

    public mutating func fillMissing(from snapshot: Self) {
        primary = primary ?? snapshot.primary
        secondary = secondary ?? snapshot.secondary
    }
}

public enum AccessMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case readOnly, workspaceWrite, fullAccess
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .readOnly: return "只读"
        case .workspaceWrite: return "工作区写入"
        case .fullAccess: return "完全权限"
        }
    }
    public var sandbox: JSON {
        switch self {
        case .readOnly: return "read-only"
        case .workspaceWrite: return "workspace-write"
        case .fullAccess: return "danger-full-access"
        }
    }
    public var approvalPolicy: JSON { self == .workspaceWrite ? "on-request" : "never" }
    public func turnPolicy(cwd: String) -> JSON {
        switch self {
        case .readOnly:
            return ["type": "readOnly", "networkAccess": false]
        case .workspaceWrite:
            return [
                "type": "workspaceWrite", "networkAccess": false, "excludeSlashTmp": true,
                "excludeTmpdirEnvVar": true, "writableRoots": [.string(cwd)]
            ]
        case .fullAccess:
            return ["type": "dangerFullAccess"]
        }
    }
}

public struct TimelineTimestamp: Equatable, Sendable {
    public let date: Date
    public let approximate: Bool

    public init(date: Date, approximate: Bool = false) {
        self.date = date
        self.approximate = approximate
    }

    public static func preferred(_ primary: Self?, fallback: Self?) -> Self? {
        if primary?.approximate != false, fallback?.approximate == false { return fallback }
        return primary ?? fallback
    }

    package static func date(_ value: JSON, milliseconds: Bool = false) -> Date? {
        guard let time = value.integer, time > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(time) / (milliseconds ? 1000 : 1))
    }
}

public struct TimelineItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: String
    public var title: String
    public var text: String
    public var status: String?
    public var images: [ConversationImage]
    public var timestamp: TimelineTimestamp?
    package var turnID: String?
    package var commandActivity: String?
    package var clientMessageID: String?
    package var fileOutputs: [String] = []
    package var streaming: Bool?

    public init(id: String, kind: String, title: String, text: String, status: String? = nil,
                images: [ConversationImage] = [], timestamp: TimelineTimestamp? = nil) {
        self.id = id; self.kind = kind; self.title = title; self.text = text; self.status = status; self.images = images
        self.timestamp = timestamp
    }

    public init?(_ item: JSON) {
        guard let id = item["id"].string, let kind = item["type"].string else { return nil }
        let status = item["status"].string
        switch kind {
        case "userMessage":
            let content = item["content"].array ?? []
            let text = content.compactMap { $0["text"].string }.joined(separator: "\n")
            let images = content.compactMap { entry -> ConversationImage? in
                switch entry["type"].string {
                case "localImage":
                    guard let path = entry["path"].string, !path.isEmpty else { return nil }
                    return .init(name: (path as NSString).lastPathComponent, source: .remote(path: path))
                case "image":
                    if let value = entry["url"].string, let url = URL(string: value) { return .init(url: url) }
                    return .init(name: "图片", source: .unavailable)
                default: return nil
                }
            }
            self.init(id: id, kind: kind, title: "你", text: text, status: status, images: images)
            clientMessageID = item["clientUserMessageId"].string
        case "agentMessage":
            self.init(id: id, kind: kind, title: "Codex", text: item["text"].string ?? "", status: status)
        case "imageGeneration":
            let title = "生成图片"
            let images: [ConversationImage]
            if let result = item["result"].string, !result.isEmpty {
                let source: ConversationImage.Source = .embedded(base64: result)
                if result.hasPrefix("data:"), let url = URL(string: result) { images = [.init(url: url)] }
                else { images = [.init(name: title, source: source)] }
            } else if let path = item["savedPath"].string, !path.isEmpty {
                images = [.init(name: (path as NSString).lastPathComponent, source: .remote(path: path))]
            } else if status == "completed" {
                images = [.init(name: title, source: .unavailable)]
            } else {
                images = []
            }
            let text = item["failure"]["message"].string ?? (status == "failed" ? "图片生成失败。" : "")
            self.init(id: id, kind: kind, title: title, text: text, status: status, images: images)
        case "plan":
            self.init(id: id, kind: kind, title: "计划", text: item["text"].string ?? "", status: status)
        case "reasoning":
            let summaries = (item["summary"].array ?? []).compactMap(\.string)
            guard !summaries.isEmpty else { return nil }
            self.init(id: id, kind: kind, title: "进度摘要", text: summaries.joined(separator: "\n"))
        case "commandExecution":
            self.init(id: id, kind: kind, title: item["command"].string ?? "执行命令",
                      text: item["aggregatedOutput"].string ?? "", status: status)
            commandActivity = (item["commandActions"].array ?? []).lazy.compactMap(ConversationProgress.commandActivity).first
        case "fileChange":
            let paths = (item["changes"].array ?? []).compactMap { $0["path"].string }
            self.init(id: id, kind: kind, title: "文件改动", text: paths.joined(separator: "\n"), status: status)
            fileOutputs = (item["changes"].array ?? []).compactMap { change in
                guard change["kind"]["type"].string != "delete", change["kind"].string != "delete" else { return nil }
                return change["kind"]["movePath"].string ?? change["path"].string
            }
        case "contextCompaction":
            self.init(id: id, kind: kind, title: "压缩上下文", text: "", status: status)
        case "mcpToolCall", "dynamicToolCall":
            let provider = item["server"].string ?? item["namespace"].string
            let tool = item["tool"].string ?? "工具"
            let title = provider == "search_service" && tool == "web_run" ? "search_service.web_run" : tool
            self.init(id: id, kind: kind, title: title, text: Self.toolDetails(item, provider: provider), status: status)
        case "collabAgentToolCall":
            self.init(id: id, kind: kind, title: item["tool"].string ?? "工具",
                      text: item["prompt"].string ?? "", status: status)
        case "webSearch":
            let query = item["query"].string ?? ""
            let action = item["action"]
            let alternatives = action["queries"].array?.compactMap(\.string).joined(separator: "\n")
            let detail = query.isEmpty ? alternatives ?? action["query"].string ?? action["url"].string ?? "" : query
            self.init(id: id, kind: kind, title: "搜索", text: detail, status: status)
        default:
            return nil
        }
        let start = TimelineTimestamp.date(item["startedAtMs"], milliseconds: true)
        let end = TimelineTimestamp.date(item["completedAtMs"], milliseconds: true)
        timestamp = (kind == "userMessage" ? start ?? end : end ?? start).map { TimelineTimestamp(date: $0) }
    }

    public static func history(_ item: JSON, turn: JSON) -> Self? {
        guard var message = Self(item) else { return nil }
        message.turnID = turn["id"].string
        if message.kind == "agentMessage" { message.streaming = turn["status"] == "inProgress" && item["status"] == "inProgress" }
        if message.kind == "webSearch", message.status == nil, turn["status"].string == "completed" {
            message.status = "completed"
        }
        if message.timestamp == nil {
            let start = TimelineTimestamp.date(turn["startedAt"])
            let end = TimelineTimestamp.date(turn["completedAt"])
            let nearby = message.kind == "userMessage" ? start ?? end : end ?? start
            message.timestamp = nearby.map { TimelineTimestamp(date: $0, approximate: true) }
        }
        return message
    }

    public static func notification(_ event: JSON, completed: Bool, receivedAt: Date = .now) -> Self? {
        let item = event["item"]
        guard var message = Self(item) else { return nil }
        message.turnID = event["turnId"].string
        if message.kind == "agentMessage" { message.streaming = !completed }
        if message.kind == "webSearch", message.status == nil { message.status = completed ? "completed" : "inProgress" }
        let lifecycleDate = TimelineTimestamp.date(event[completed ? "completedAtMs" : "startedAtMs"], milliseconds: true)
        if completed, message.kind != "userMessage", let lifecycleDate,
           TimelineTimestamp.date(item["completedAtMs"], milliseconds: true) == nil {
            message.timestamp = TimelineTimestamp(date: lifecycleDate)
        } else if message.timestamp == nil {
            message.timestamp = lifecycleDate.map { TimelineTimestamp(date: $0) }
                ?? TimelineTimestamp(date: receivedAt, approximate: true)
        }
        return message
    }

    private static func toolDetails(_ item: JSON, provider: String?) -> String {
        var sections: [String] = []
        if let provider, !provider.isEmpty { sections.append(provider) }
        if item["arguments"] != .null { sections.append("调用参数\n" + excerpt(item["arguments"].display)) }
        if let error = item["error"]["message"].string { sections.append("错误\n" + excerpt(error)) }
        let output = item["result"]["content"].array ?? item["contentItems"].array ?? []
        let text = output.lazy.compactMap { $0["text"].string }.prefix(4).map { excerpt($0) }.joined(separator: "\n")
        if !text.isEmpty { sections.append("返回内容\n" + text) }
        return sections.joined(separator: "\n\n")
    }

    private static func excerpt(_ text: String) -> String {
        let end = text.index(text.startIndex, offsetBy: 4_000, limitedBy: text.endIndex) ?? text.endIndex
        return String(text[..<end]) + (end == text.endIndex ? "" : "\n…")
    }
}

public struct Approval: Identifiable, Sendable {
    public let requestID: JSON
    public let method: String
    public let payload: JSON
    public let threadID: String

    public var id: String { requestID.display }

    public init?(id: JSON, method: String, payload: JSON) {
        guard Self.methods.contains(method), let threadID = payload["threadId"].string else { return nil }
        requestID = id; self.method = method; self.payload = payload; self.threadID = threadID
    }

    private static let methods: Set<String> = [
        "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/permissions/requestApproval"
    ]

    public var title: String {
        if payload["networkApprovalContext"].object != nil { return "网络访问请求" }
        if method == "item/fileChange/requestApproval" { return "文件修改请求" }
        if method == "item/permissions/requestApproval" { return "额外权限请求" }
        return "命令执行请求"
    }

    public var location: String? { payload["cwd"].string ?? payload["grantRoot"].string }
    public var detail: String {
        if let network = payload["networkApprovalContext"].object {
            let protocolName = network["protocol"]?.string ?? ""
            let host = network["host"]?.string ?? ""
            return [protocolName, host].filter { !$0.isEmpty }.joined(separator: " ")
        }
        if method == "item/permissions/requestApproval" { return payload["permissions"].display }
        return payload["command"].string ?? ""
    }

    public var choices: [String] {
        let supported: [String]
        if method == "item/permissions/requestApproval" {
            supported = payload["permissions"].object == nil ? ["decline"] : ["accept", "acceptForSession", "decline"]
        } else if method == "item/commandExecution/requestApproval", (payload["kind"].string ?? "command") != "command" {
            supported = ["accept", "decline", "cancel"]
        } else {
            supported = ["accept", "acceptForSession", "decline", "cancel"]
        }
        guard let advertised = payload["availableDecisions"].array else { return supported }
        return supported.filter { advertised.contains(.string($0)) }
    }

    public func response(for choice: String) -> JSON? {
        guard choices.contains(choice) else { return nil }
        if method == "item/permissions/requestApproval" {
            let granted = choice == "decline" ? [:] : payload["permissions"]
            return ["permissions": granted, "scope": choice == "acceptForSession" ? "session" : "turn"]
        }
        return ["decision": .string(choice)]
    }
}
