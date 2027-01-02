package enum ConversationTimelineEntry: Identifiable {
    case item(TimelineItem)
    case activity(TimelineActivity)

    package var id: String {
        switch self {
        case .item(let item): return item.id
        case .activity(let activity): return activity.id
        }
    }

    package static func grouping(_ items: [TimelineItem]) -> [Self] {
        var entries: [Self] = []
        var start = items.startIndex
        while start < items.endIndex {
            let item = items[start]
            guard item.activityKind != nil else {
                entries.append(.item(item))
                start += 1
                continue
            }
            var end = start + 1
            while end < items.endIndex, items[end].turnID == item.turnID, items[end].activityKind != nil {
                end += 1
            }
            if end - start == 1 { entries.append(.item(item)) }
            else { entries.append(.activity(TimelineActivity(first: item, items: items[start..<end]))) }
            start = end
        }
        return entries
    }
}

package struct TimelineActivity: Identifiable {
    package let id: String
    package let items: ArraySlice<TimelineItem>
    package let title: String
    package let running: Int
    package let failed: Int
    package let stopped: Int
    package let completed: Bool

    fileprivate init(first: TimelineItem, items: ArraySlice<TimelineItem>) {
        id = first.id
        self.items = items
        let kind = first.activityKind
        if items.allSatisfy({ $0.activityKind == kind }) {
            switch kind {
            case .search: title = "搜索 \(items.count) 次"
            case .command: title = "执行命令 \(items.count) 次"
            case .fileChange: title = "文件改动 \(items.count) 项"
            default: title = "工具调用 \(items.count) 次"
            }
        } else {
            title = "执行记录 \(items.count) 项"
        }
        running = items.count { $0.status == "inProgress" }
        failed = items.count { $0.status == "failed" }
        stopped = items.count { $0.status == "declined" || $0.status == "interrupted" }
        completed = items.allSatisfy { $0.status == "completed" }
    }
}

private enum TimelineActivityKind {
    case search, command, fileChange, tool
}

private extension TimelineItem {
    var activityKind: TimelineActivityKind? {
        switch kind {
        case "commandExecution": return .command
        case "fileChange": return .fileChange
        case "webSearch": return .search
        case "mcpToolCall", "dynamicToolCall":
            return title == "search_service.web_run" || title == "web_search" ? .search : .tool
        case "collabAgentToolCall": return .tool
        default: return nil
        }
    }
}
