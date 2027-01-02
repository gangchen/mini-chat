import Foundation
import MiniChatCore

struct WorkspaceActivity: Codable, Equatable {
    let date: Date
    let status: String
    let turn: String?
}

struct WorkspacePersistence {
    struct Attachment: Codable, Equatable {
        let id: UUID
        let name: String
        let isImage: Bool
    }

    struct Message: Codable, Equatable {
        let id: UUID
        let text: String
        let attachments: [Attachment]
        let access: AccessMode
        let model: String
        let effort: String
        let cwd: String
        let delivery: PendingMessage.Delivery
    }

    struct Record: Codable, Equatable {
        var summary: ThreadSummary?
        var draft = ""
        var attachments: [Attachment] = []
        var outbox: [Message] = []
        var reading: String?
        var unread: WorkspaceActivity?
        var artifacts: [ThreadArtifact] = []

        var isEmpty: Bool {
            draft.isEmpty && attachments.isEmpty && outbox.isEmpty && reading == nil && unread == nil && artifacts.isEmpty
        }
    }

    let root: URL

    init(id: UUID) {
        root = URL.applicationSupportDirectory.appending(path: "Mini Chat", directoryHint: .isDirectory)
            .appending(path: "Workspaces", directoryHint: .isDirectory)
            .appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private var index: URL { root.appendingPathComponent("workspace.json") }

    func load() throws -> [String: Record] {
        guard FileManager.default.fileExists(atPath: index.path) else { return [:] }
        return try JSONDecoder().decode([String: Record].self, from: Data(contentsOf: index))
    }

    func write(_ records: [String: Record]) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(records).write(to: index, options: .atomic)
    }

    private func attachmentFolder(_ id: UUID) -> URL {
        root.appendingPathComponent("Attachments", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func save(_ attachments: [DraftAttachment]) throws -> [Attachment] {
        try attachments.map {
            try $0.persist(in: attachmentFolder($0.id))
            return Attachment(id: $0.id, name: $0.name, isImage: $0.isImage)
        }
    }

    func restore(_ attachments: [Attachment]) throws -> [DraftAttachment] {
        try attachments.map {
            try DraftAttachment(restoring: attachmentFolder($0.id), id: $0.id, name: $0.name, isImage: $0.isImage)
        }
    }

    func save(_ message: PendingMessage) throws -> Message {
        Message(id: message.id, text: message.text, attachments: try save(message.attachments),
                access: message.access, model: message.model, effort: message.effort, cwd: message.cwd,
                delivery: message.delivery)
    }

    func restore(_ message: Message) throws -> PendingMessage {
        PendingMessage(id: message.id, text: message.text, attachments: try restore(message.attachments),
                       access: message.access, model: message.model, effort: message.effort, cwd: message.cwd,
                       waitsForIdle: true,
                       delivery: message.delivery == .sending ? .uncertain : message.delivery)
    }

    func discard(_ ids: Set<UUID>) {
        for id in ids { try? FileManager.default.removeItem(at: attachmentFolder(id)) }
    }
}
