import Foundation
import MiniChatCore

struct PendingMessage: Identifiable {
    enum Delivery: String, Codable { case queued, sending, paused, uncertain }

    var id = UUID()
    var text: String
    let attachments: [DraftAttachment]
    let access: AccessMode
    let model: String
    let effort: String
    let cwd: String
    let waitsForIdle: Bool
    var uploaded: UploadedAttachments?
    var delivery: Delivery = .queued

    var preview: String {
        if !text.isEmpty { return text }
        return attachments.map(\.name).joined(separator: "、")
    }

    func parameters(thread: String, input: [JSON], steering turn: String?) -> JSON {
        var fields: [String: JSON] = [
            "threadId": .string(thread),
            "clientUserMessageId": .string(id.uuidString),
            "input": .array(input)
        ]
        if let turn {
            fields["expectedTurnId"] = .string(turn)
        } else {
            fields["approvalPolicy"] = access.approvalPolicy
            fields["sandboxPolicy"] = access.turnPolicy(cwd: cwd)
            if !model.isEmpty { fields["model"] = .string(model) }
            if !effort.isEmpty { fields["effort"] = .string(effort) }
        }
        return .object(fields)
    }
}
