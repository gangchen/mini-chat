import Foundation

public enum ProjectConversations {
    public static func directory(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        return (path as NSString).standardizingPath
    }

    public static func project(for cwd: String, in projects: [String]) -> String? {
        guard let directory = directory(cwd) else { return nil }
        return projects.first { self.directory($0) == directory }
    }

    public static func listRequest(directory: String? = nil, cursor: String? = nil, limit: Int = 40) -> JSON {
        var fields: [String: JSON] = [
            "limit": .integer(limit), "sortKey": "updated_at", "modelProviders": [],
            "sourceKinds": ["cli", "vscode", "appServer", "exec", "unknown"]
        ]
        if let directory { fields["cwd"] = .string(directory) }
        if let cursor { fields["cursor"] = .string(cursor) }
        return .object(fields)
    }
}

public struct ProjectExpansion: Equatable {
    private var pinned: Set<String> = []
    private var followed: String?
    private var collapsedFollowed = false

    public init() {}

    public mutating func follow(_ project: String?) {
        followed = project
        collapsedFollowed = false
    }

    public mutating func set(_ project: String, expanded: Bool) {
        if expanded { pinned.insert(project) }
        else { pinned.remove(project) }
        if project == followed { collapsedFollowed = !expanded }
    }

    public func contains(_ project: String) -> Bool {
        pinned.contains(project) || (!collapsedFollowed && followed == project)
    }
}
