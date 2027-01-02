import Foundation

package enum ConversationProgress {
    static func commandActivity(_ action: JSON) -> String? {
        let path = action["path"].string.flatMap { line($0) }
        switch action["type"].string {
        case "read": return (line(action["name"].string ?? "") ?? path).map { "读取 \($0)" }
        case "listFiles": return path.map { "查看目录 \($0)" } ?? "查看文件列表"
        case "search": return line(action["query"].string ?? "").map { "搜索 \($0)" } ?? "搜索文件"
        default: return nil
        }
    }

    package static func latest(in items: [TimelineItem], activeTurn: String?, liveItemID: String?) -> String? {
        if let activeTurn {
            guard !activeTurn.isEmpty else { return nil }
            if let liveItemID, let item = items.last(where: { $0.id == liveItemID && $0.turnID == activeTurn }),
               let text = summary(of: item) {
                return text
            }
            return items.reversed().lazy.filter { $0.turnID == activeTurn }.compactMap(summary).first
        }
        return items.reversed().lazy.compactMap(summary).first
    }

    private static func summary(of item: TimelineItem) -> String? {
        switch item.kind {
        case "userMessage", "reasoning": return nil
        case "agentMessage", "plan":
            let lines = item.text.prefix(1024).split(whereSeparator: \.isNewline)
            for raw in lines {
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("#"), !trimmed.hasPrefix("```"),
                      let content = line(trimmed) else { continue }
                let plain = try? AttributedString(markdown: content, options: .init(interpretedSyntax: .inlineOnly))
                return plain.flatMap { line(String($0.characters)) } ?? content
            }
            return nil
        case "commandExecution":
            let title = item.commandActivity ?? line(item.title) ?? "执行命令"
            let action = item.status == "failed" ? "命令失败 · \(title)" : title
            if let output = item.text.suffix(1024).split(whereSeparator: \.isNewline).reversed().lazy
                .compactMap({ line(String($0)) }).first, output != action {
                return "\(action) · \(output)"
            }
            return action
        case "fileChange", "webSearch":
            return item.text.split(maxSplits: 1, whereSeparator: \.isNewline).first
                .flatMap { line(String($0)) }.map { "\(item.title) · \($0)" } ?? item.title
        case "imageGeneration":
            return item.status == "failed" ? "图片生成失败" : item.title
        default:
            return line(item.title)
        }
    }

    package static func line(_ text: String) -> String? {
        let clean = String(text.prefix(512))
            .replacingOccurrences(of: #"\x1B\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .components(separatedBy: .controlCharacters).joined()
        return clean.isEmpty ? nil : clean
    }

    package static func idleLabel(at now: Date, completedAt: Date?, lastActivity: Date?) -> String {
        guard let date = completedAt ?? lastActivity else { return "空闲" }
        let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
        if minutes == 0 { return completedAt == nil ? "刚有活动" : "空闲不到 1 分钟" }
        let duration: String
        switch minutes {
        case ..<60: duration = "\(minutes) 分钟"
        case ..<1440: duration = "\(minutes / 60) 小时"
        default: duration = "\(minutes / 1440) 天"
        }
        return completedAt == nil ? "上次活动 \(duration)前" : "空闲 \(duration)"
    }
}
