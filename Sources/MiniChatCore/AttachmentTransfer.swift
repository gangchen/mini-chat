import Foundation

public struct UploadedAttachments: Sendable {
    fileprivate struct Entry: Sendable {
        let id: UUID
        let name: String
        let relativePath: String
        let isImage: Bool
    }

    private let directory: String
    private let entries: [Entry]

    fileprivate init(directory: String, entries: [Entry]) {
        self.directory = directory
        self.entries = entries
    }

    public func matches(_ draft: [DraftAttachment]) -> Bool { entries.map(\.id) == draft.map(\.id) }

    public func turnInput(text: String) -> [JSON] {
        var input: [JSON] = text.isEmpty ? [] : [Self.textInput(text)]
        var files: [String] = []
        for entry in entries {
            let path = directory + "/" + entry.relativePath
            if entry.isImage {
                input.append(["type": "localImage", "path": .string(path)])
            } else {
                files.append("- \(JSON.string(entry.name).display): \(JSON.string(path).display)")
            }
        }
        if !files.isEmpty {
            input.append(Self.textInput("附件文件（Mac mini 上的绝对路径）\n" + files.joined(separator: "\n")))
        }
        return input
    }

    public static func textInput(_ text: String) -> JSON {
        ["type": "text", "text": .string(text), "text_elements": []]
    }
}

#if os(macOS)
package enum AttachmentTransfer {
    package static let receiverScript = """
        set -eu
        umask 077
        base=$1
        /bin/mkdir -p "$base"
        if [ -L "$base" ] || [ "$(/usr/bin/stat -f '%u:%Lp' "$base")" != "$(/usr/bin/id -u):700" ]; then
            echo 'Mini Chat attachment directory must be private and owned by the SSH user.' >&2
            exit 1
        fi
        dest=$(/usr/bin/mktemp -d "$base/turn.XXXXXXXXXX")
        trap '/bin/rm -rf -- "$dest"' EXIT
        trap 'exit 1' HUP INT TERM
        /usr/bin/tar -xf - -C "$dest"
        printf '%s\\n' "$dest"
        trap - EXIT
        """

    package static func upload(
        _ attachments: [DraftAttachment],
        using send: (URL) async throws -> String
    ) async throws -> UploadedAttachments {
        guard !attachments.isEmpty, attachments.count <= DraftAttachment.countLimit,
              attachments.reduce(0, { $0 + $1.byteCount }) <= DraftAttachment.messageLimit else {
            throw ClientError.invalid("每条消息最多可发送 10 个附件，总大小不能超过 100 MB。")
        }
        let scratch = try makeAttachmentScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let files = scratch.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        var entries: [UploadedAttachments.Entry] = []
        for attachment in attachments {
            let subdirectory = files.appendingPathComponent(attachment.id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: false)
            // Link the private snapshot, never the user's original file.
            try FileManager.default.linkItem(at: attachment.file, to: subdirectory.appendingPathComponent(attachment.name))
            entries.append(.init(id: attachment.id, name: attachment.name,
                                 relativePath: attachment.id.uuidString + "/" + attachment.name, isImage: attachment.isImage))
        }
        let archive = scratch.appendingPathComponent("upload.tar")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cf", archive.path, "-C", files.path, "--"] + entries.map { $0.id.uuidString }
        tar.standardInput = FileHandle.nullDevice
        tar.standardOutput = FileHandle.nullDevice
        tar.standardError = FileHandle.nullDevice
        try tar.run()
        defer { if tar.isRunning { tar.terminate() } }
        for _ in 0..<200 {
            if !tar.isRunning {
                guard tar.terminationStatus == 0 else { throw ClientError.invalid("无法准备附件。") }
                let directory = try await send(archive)
                guard directory.hasPrefix("/"), !directory.contains("\0"), !directory.contains("\n"),
                      (directory as NSString).lastPathComponent.range(of: #"^turn\.[a-zA-Z0-9]{10}$"#,
                                                                      options: .regularExpression) != nil else {
                    throw ClientError.connection("Mac mini 返回的附件目录无效。")
                }
                return UploadedAttachments(directory: directory, entries: entries)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ClientError.timeout("准备附件")
    }
}
#endif
