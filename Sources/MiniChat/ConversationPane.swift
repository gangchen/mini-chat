import AppKit
import MiniChatCore
import SwiftUI

@MainActor
struct ConversationPane: View {
    @ObservedObject var state: WorkspaceModel
    let thread: String
    let compact: Bool
    @StateObject private var scroll = TimelinePosition()

    private var focused: Bool { state.focusedID == thread }
    private var running: Bool { state.activity[thread] != nil }
    private var approvals: [Approval] { state.approvals.filter { $0.threadID == thread } }

    var body: some View {
        if let conversation = state.conversations[thread] {
            VStack(spacing: 0) {
                header(conversation)
                Divider()
                if let issue = conversation.issue {
                    WorkspaceBanner(message: issue, icon: "exclamationmark.circle", color: .orange)
                }
                if state.uncertain.contains(thread) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("发送状态待确认。核对历史后再决定是否重发。", systemImage: "arrow.trianglehead.clockwise")
                            .font(.callout)
                        Button("已核对，解锁发送") { state.clearUncertainty(thread) }
                            .disabled(!state.online || state.busyThreads.contains(thread))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                timeline(conversation)
                if conversation.waitingForApproval && approvals.isEmpty {
                    WorkspaceBanner(message: "远端正在等待审批，当前连接还未收到审批请求。",
                                    icon: "hand.raised", color: .orange)
                }
                if !approvals.isEmpty {
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach(approvals) { approval in
                                ApprovalCard(approval: approval, responding: state.responding.contains(approval.id)) {
                                    state.focus(thread)
                                    state.answer(approval, decision: $0)
                                }
                            }
                        }.padding(8)
                    }
                    .frame(maxHeight: compact ? 115 : 190)
                    .background(Color.orange.opacity(0.07))
                }
                composer(conversation)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private func header(_ conversation: ConversationState) -> some View {
        HStack(spacing: 6) {
            Button {
                state.focus(thread)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(conversation.thread.title).font((compact ? Font.subheadline : .title3).weight(.semibold))
                        .lineLimit(1)
                    if !conversation.thread.cwd.isEmpty {
                        Text(conversation.thread.cwd)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("选择此对话")
            if !approvals.isEmpty || conversation.waitingForApproval {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange).help("等待审批")
            } else if running {
                Image(systemName: state.online ? "circle.dotted" : "network.slash")
                    .foregroundStyle(.secondary).help(state.online ? "运行中" : "状态待确认")
            }
            if compact, let pane = state.layout.pane(for: thread) {
                Button { state.closePane(pane.id) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("关闭分屏")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(focused && compact ? Color.accentColor.opacity(0.12) : Color.clear)
    }

    private func timeline(_ conversation: ConversationState) -> some View {
        GeometryReader { viewport in
          ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: compact ? 12 : 20) {
                    if conversation.nextHistory != nil {
                        Button("加载更早消息") { state.loadEarlier(thread) }
                            .disabled(!state.online || state.busyThreads.contains(thread))
                    }
                    ForEach(conversation.items) { item in
                        TimelineRow(item: item, images: ConversationImageContext(host: state.profile,
                                    project: conversation.thread.cwd, messageID: item.id, online: state.online))
                    }
                    Color.clear.frame(height: 1).id("bottom")
                        .background {
                            GeometryReader { marker in
                                Color.clear.preference(key: TimelineBottom.self,
                                                       value: marker.frame(in: .named("timeline")).maxY)
                            }
                        }
                }
                .padding(.horizontal, compact ? 12 : 24).padding(.vertical, 12)
                .frame(maxWidth: 1000)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .coordinateSpace(name: "timeline")
            .defaultScrollAnchor(.bottom)
            .onChange(of: conversation.items.last) { _, _ in
                if scroll.atBottom { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onPreferenceChange(TimelineBottom.self) { position in
                let atBottom = position <= viewport.size.height + 24
                if scroll.atBottom != atBottom { scroll.atBottom = atBottom }
            }
            .overlay(alignment: .bottomTrailing) {
                if !scroll.atBottom && !conversation.items.isEmpty {
                    Button { proxy.scrollTo("bottom", anchor: .bottom) } label: {
                        Label("跳到最新", systemImage: "arrow.down")
                    }
                    .padding(8)
                }
            }
          }
        }
        .frame(maxHeight: .infinity)
    }

    private func composer(_ conversation: ConversationState) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider()
            if !conversation.outbox.isEmpty {
                if conversation.outbox.count == 1, let message = conversation.outbox.first {
                    pendingRow(message)
                } else {
                    ScrollView {
                        VStack(spacing: 4) { ForEach(conversation.outbox) { pendingRow($0) } }
                    }
                    .frame(maxHeight: compact ? 76 : 112)
                }
            }
            if !conversation.attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(conversation.attachments) { attachment in
                            DraftAttachmentChip(attachment: attachment, sending: conversation.isSendingAttachments) {
                                state.removeAttachment(attachment.id, from: thread)
                            }
                        }
                    }.padding(.vertical, 2)
                }
                .scrollIndicators(.hidden)
            }
            if let issue = conversation.attachmentIssue {
                Text(issue).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            ComposerEditor(text: state.binding(thread, \.draft, default: ""),
                           onFocus: { state.focus(thread) },
                           onSend: { state.focus(thread); state.send(thread) },
                           onAttachments: { state.focus(thread); state.addAttachments($0, to: thread) })
                .frame(height: compact ? 52 : 72)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            composerControls(conversation)
        }
        .padding([.horizontal, .bottom], compact ? 8 : 14)
    }

    private func composerControls(_ conversation: ConversationState) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                leftControls(conversation).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                sendControls(conversation).fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 5) {
                leftControls(conversation)
                HStack {
                    Spacer(minLength: 0)
                    sendControls(conversation)
                }
            }
        }
        .controlSize(compact ? .small : .regular)
    }

    private func leftControls(_ conversation: ConversationState) -> some View {
        HStack(spacing: compact ? 4 : 7) {
            modelControls(conversation)
            permissionMenu(conversation)
            ContextUsageControl(usage: conversation.usage, compact: compact,
                                compressing: state.compacting.contains(thread),
                                unavailable: state.compactionUnavailable(thread)) {
                state.focus(thread)
                state.compactContext(thread)
            }
        }
    }

    private func sendControls(_ conversation: ConversationState) -> some View {
        let queued = running || !state.online || !conversation.outbox.isEmpty || state.busyThreads.contains(thread)
        return HStack(spacing: 6) {
            if conversation.isSendingAttachments || conversation.attachmentImports > 0 {
                ProgressView().controlSize(.small)
                    .accessibilityLabel(conversation.isSendingAttachments ? "正在发送附件" : "正在读取附件")
            }
            if running {
                Button { state.interrupt(thread) } label: { Image(systemName: "stop.fill") }
                    .help("停止当前任务").accessibilityLabel("停止当前任务")
                    .keyboardShortcut(focused ? KeyboardShortcut(".", modifiers: .command) : nil)
                    .disabled(!state.online || state.activity[thread]?.isEmpty != false)
            }
            Button(action: chooseAttachments) { Image(systemName: "paperclip") }
                .help("添加图片或文件").accessibilityLabel("添加附件")
            Button { state.focus(thread); state.send(thread) } label: {
                Label(queued ? "排队" : "发送", systemImage: queued ? "clock" : "arrow.up")
            }
            .buttonStyle(.borderedProminent)
            .help(queued ? "待当前任务结束后发送" : "发送")
            .keyboardShortcut(focused ? KeyboardShortcut(.return, modifiers: .command) : nil)
            .disabled(!state.canSend(thread))
        }
    }

    private func pendingRow(_ message: PendingMessage) -> some View {
        HStack(spacing: 7) {
            VStack(alignment: .leading, spacing: 2) {
                Text(message.preview)
                    .font(.callout).lineLimit(1)
                Text(queueLabel(message.delivery)).font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(message.preview)
            if message.delivery == .queued || message.delivery == .paused {
                Button("撤回") { state.withdraw(message.id, thread: thread) }
                    .help("从队列移除。输入框为空时返回草稿。")
                if message.delivery == .paused {
                    Button("重试") { state.retry(message.id, thread: thread) }
                } else if state.canSteer(thread) {
                    Button("立即插话") { state.steer(message, thread: thread) }
                        .help("把这条消息交给当前任务，沿用该任务的模型和权限。")
                }
            }
        }
        .controlSize(.small)
        .padding(6)
        .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
    }

    private func queueLabel(_ delivery: PendingMessage.Delivery) -> String {
        switch delivery {
        case .queued: return state.online ? "在本机排队" : "等待重新连接"
        case .sending: return "正在发送"
        case .paused: return "发送已暂停"
        case .uncertain: return "发送状态待核对"
        }
    }

    private func chooseAttachments() {
        state.focus(thread)
        let panel = NSOpenPanel()
        panel.title = "添加附件"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK { state.addAttachments(panel.urls.map(AttachmentSource.file), to: thread) }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: finish) }
        else { panel.begin(completionHandler: finish) }
    }

    private func modelControls(_ conversation: ConversationState) -> some View {
        let catalog = state.models.filter { !$0.modelID.isEmpty }
        let inheritedModel = conversation.thread.configuredModel
        let selected = conversation.model.isEmpty ? inheritedModel : conversation.model
        let model = selected.flatMap { id in catalog.first { $0.modelID == id || $0["id"].string == id } }
            ?? (selected == nil ? catalog.first { $0["isDefault"].bool == true } : nil)
        let modelTitle = model.flatMap { $0["displayName"].string ?? $0.modelID } ?? selected ?? "默认模型"
        let inheritedEffort = conversation.model.isEmpty || conversation.model == inheritedModel
            ? conversation.thread.configuredEffort : nil
        let effortTitle = effortName(conversation.effort.isEmpty ? inheritedEffort ?? "" : conversation.effort)
        let efforts = model?["supportedReasoningEfforts"].array?.compactMap { $0["reasoningEffort"].string } ?? []

        return HStack(spacing: compact ? 4 : 7) {
            Menu {
                option("沿用会话模型", checked: conversation.model.isEmpty) {
                    state.focus(thread)
                    state.chooseModel("", for: thread)
                }
                ForEach(catalog, id: \.modelID) { candidate in
                    option(candidate["displayName"].string ?? candidate.modelID,
                           checked: conversation.model == candidate.modelID) {
                        state.focus(thread)
                        state.chooseModel(candidate.modelID, for: thread)
                    }
                }
            } label: {
                Text(modelTitle).lineLimit(1).truncationMode(.tail)
            }
            .accessibilityLabel("模型，\(modelTitle)")
            .help("用于新一轮发送的模型为 \(modelTitle)。")
            .layoutPriority(-1)

            Menu {
                option("沿用会话强度", checked: conversation.effort.isEmpty) {
                    state.focus(thread)
                    state.binding(thread, \.effort, default: "").wrappedValue = ""
                }
                ForEach(efforts, id: \.self) { effort in
                    option(effortName(effort), checked: effort == conversation.effort) {
                        state.focus(thread)
                        state.binding(thread, \.effort, default: "").wrappedValue = effort
                    }
                }
            } label: {
                Text(effortTitle).lineLimit(1)
            }
            .accessibilityLabel("推理强度，\(effortTitle)")
            .help("当前推理强度为 \(effortTitle)。可选值取决于所选模型。")
            .disabled(efforts.isEmpty && conversation.effort.isEmpty)
            .fixedSize()
        }
    }

    private func option(_ title: String, checked: Bool, select: @escaping () -> Void) -> some View {
        Button(action: select) {
            if checked { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }

    private func effortName(_ effort: String) -> String {
        switch effort {
        case "": return "默认"
        case "none": return "关闭"
        case "minimal": return "最少"
        case "low": return "低"
        case "medium": return "中"
        case "high": return "高"
        case "xhigh": return "极高"
        case "max": return "最高"
        default: return effort
        }
    }

    private func permissionMenu(_ conversation: ConversationState) -> some View {
        Menu {
            ForEach(AccessMode.allCases) { access in
                option(access.title, checked: conversation.access == access) {
                    state.focus(thread)
                    state.binding(thread, \.access, default: .readOnly).wrappedValue = access
                }
            }
        } label: {
            Text(conversation.access.title)
        }
        .accessibilityLabel("权限，\(conversation.access.title)")
        .help(conversation.access == .fullAccess ? "完全权限 · 使用 Mac mini 上 Codex 账户的文件和网络权限"
                                                 : "选择项目权限")
        .fixedSize()
    }
}

private struct TimelineBottom: PreferenceKey {
    static let defaultValue = CGFloat.infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = min(value, nextValue())
    }
}

@MainActor
private final class TimelinePosition: ObservableObject {
    @Published var atBottom = true
}

extension JSON {
    var modelID: String { self["model"].string ?? self["id"].string ?? "" }
}

struct WorkspaceBanner: View {
    let message: String
    let icon: String
    let color: Color

    var body: some View {
        Label(message, systemImage: icon)
            .font(.callout).foregroundStyle(color).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
    }
}
