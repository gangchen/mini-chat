import AppKit
import SwiftUI
import UserNotifications

struct TaskInboxEntry: Identifiable {
    enum Kind: Int {
        case approval, question, failed, completed, running, offline

        var title: String {
            switch self {
            case .approval: return "待审批"
            case .question: return "待回答"
            case .failed: return "失败"
            case .completed: return "完成未读"
            case .running: return "运行中"
            case .offline: return "连接中断"
            }
        }

        var icon: String {
            switch self {
            case .approval: return "hand.raised"
            case .question: return "questionmark.bubble"
            case .failed: return "exclamationmark.circle"
            case .completed: return "checkmark.circle"
            case .running: return "circle.dotted"
            case .offline: return "network.slash"
            }
        }

        var needsAttention: Bool { self != .running && self != .offline }
    }

    let id: String
    let title: String
    let kind: Kind
    let detail: String?
    let date: Date?
}

@MainActor
struct TaskInbox: View {
    @ObservedObject var model: WorkspaceModel
    var showWindow: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let entries = model.inbox
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("任务中心").font(.headline)
                Spacer()
                Toggle("系统通知", isOn: Binding(get: { model.notificationEnabled }, set: { model.setTaskNotifications($0) }))
                    .controlSize(.small)
            }
            Divider()
            if entries.isEmpty {
                Text(model.online ? "暂无运行中或待处理的任务" : "等待连接 Mac mini")
                    .foregroundStyle(.secondary).padding(.vertical, 16)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(entries) { entry in
                            Button {
                                showWindow()
                                model.openTask(entry.id)
                                dismiss()
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: entry.kind.icon)
                                        .foregroundStyle(entry.kind.needsAttention ? Color.orange : .secondary)
                                        .frame(width: 17)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(entry.title).lineLimit(1)
                                        Text(entry.detail ?? entry.kind.title)
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    Spacer(minLength: 0)
                                    if let date = entry.date {
                                        Text(date, style: .relative).font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(6).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!model.online)
                            .contextMenu {
                                if entry.kind == .completed || entry.kind == .failed {
                                    Button("标为已查看") { model.markRead(entry.id) }
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 370)
            }
        }
        .padding(12).frame(width: 345)
    }
}

@MainActor
final class WorkspaceNotifications: NSObject, UNUserNotificationCenterDelegate {
    var open: ((String) -> Void)?
    var bringForward: (() -> Void)?
    var windowIsActive: Bool { NSApp.isActive && NSApp.keyWindow != nil }
    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        return center
    }

    func enable() async -> Bool {
        (try? await center?.requestAuthorization(options: [.alert, .sound])) == true
    }

    func post(thread: String, title: String, reason: String, event: String?) {
        guard let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = reason
        content.userInfo = ["thread": thread]
        content.sound = .default
        let key = [thread, event ?? reason].joined(separator: ":")
        center.add(UNNotificationRequest(identifier: key, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let thread = response.notification.request.content.userInfo["thread"] as? String else { return }
        await MainActor.run {
            bringForward?()
            open?(thread)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                           willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
