import ImageIO
import MiniChatCore
import MiniChatMobile
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class ConversationUI: ObservableObject {
    @Published var photo: PhotosPickerItem?
    @Published var loadingPhoto = false
    @Published var file: ProjectFileLink?
    @Published var localError: String?
    @Published var atBottom = true
}

struct PhoneConversationView: View {
    @ObservedObject var workspace: MobileWorkspace
    let id: String
    @StateObject private var ui = ConversationUI()

    private var detail: MobileConversation? { workspace.conversations[id] }

    var body: some View {
        VStack(spacing: 0) {
            if !workspace.connected {
                HStack {
                    Label(workspace.phase.rawValue, systemImage: "network.slash").font(.caption)
                    Spacer()
                    if workspace.phase == .offline { Button("连接") { workspace.connect() }.font(.caption) }
                }
                .padding(.horizontal, 14).padding(.vertical, 8).background(.bar)
            }
            if let detail {
                if let problem = detail.issue ?? ui.localError {
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: "exclamationmark.circle")
                        Text(problem).font(.caption).textSelection(.enabled)
                        Spacer()
                        if !detail.uncertain { Button("刷新") { Task { await workspace.reload(id) } }.font(.caption) }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(Color.orange.opacity(0.10)).foregroundStyle(.primary)
                }
                timeline(detail)
                ForEach(workspace.approvals.filter { $0.threadID == id }) { approval in
                    approvalCard(approval)
                }
                if detail.waitingForApproval && !workspace.approvals.contains(where: { $0.threadID == id }) {
                    Label("等待已连接的 Codex 客户端处理审批", systemImage: "hand.raised")
                        .font(.caption).padding(8)
                }
                composer(detail)
            } else {
                ContentUnavailableView("正在准备对话", systemImage: "bubble.left")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(detail?.thread.title ?? "对话")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if let detail {
                    Menu {
                        ForEach(AccessMode.allCases) { access in
                            Button {
                                workspace.setAccess(id, access)
                            } label: {
                                if detail.access == access { Label(access.title, systemImage: "checkmark") }
                                else { Text(access.title) }
                            }
                        }
                    } label: { Image(systemName: "shield") }
                    .accessibilityLabel("权限，\(detail.access.title)")
                }
            }
        }
        .task(id: id) { await workspace.open(id) }
        .task(id: ui.photo) {
            guard let selected = ui.photo else { return }
            defer {
                if ui.photo == selected {
                    ui.loadingPhoto = false
                    ui.photo = nil
                }
            }
            do {
                guard let data = try await selected.loadTransferable(type: Data.self) else {
                    throw ClientError.invalid("无法读取这张照片。")
                }
                let jpeg = try PhonePhoto.jpeg(data)
                try Task.checkCancellation()
                workspace.updatePhoto(id, jpeg)
                ui.localError = nil
            } catch is CancellationError {
                return
            } catch {
                ui.localError = error.localizedDescription
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            if ["http", "https"].contains(url.scheme?.lowercased() ?? "") { return .systemAction }
            guard let file = ProjectFileLink(url) else { return .discarded }
            ui.file = file
            return .handled
        })
        .sheet(item: $ui.file) { file in
            PhoneFilePreview(link: file) { try await workspace.projectData(file.path, thread: id) }
        }
    }

    private func timeline(_ detail: MobileConversation) -> some View {
        GeometryReader { canvas in
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 15) {
                        if detail.nextCursor != nil {
                            Button("加载更早消息") { Task { await workspace.reload(id, older: true) } }
                                .disabled(detail.loading)
                        }
                        ForEach(detail.items) { item in
                            PhoneMessage(item: item, read: { try await workspace.projectData($0, thread: id) })
                        }
                        if detail.loading { ProgressView().frame(maxWidth: .infinity) }
                        if detail.items.isEmpty, !detail.loading {
                            Text("发送一条消息来开始对话。").foregroundStyle(.secondary).padding(.vertical, 25)
                        }
                        if detail.activity != nil {
                            Label("Codex 正在工作", systemImage: "circle.dotted")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Color.clear.frame(height: 1).id("latest")
                            .background {
                                GeometryReader { marker in
                                    Color.clear.preference(key: PhoneBottom.self,
                                        value: marker.frame(in: .named("phone-chat")).maxY)
                                }
                            }
                    }
                    .padding(14)
                }
                .coordinateSpace(name: "phone-chat")
                .defaultScrollAnchor(.bottom)
                .onPreferenceChange(PhoneBottom.self) { bottom in ui.atBottom = bottom <= canvas.size.height + 36 }
                .onChange(of: detail.items.last?.id) { _, _ in
                    if ui.atBottom { scroll.scrollTo("latest", anchor: .bottom) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !ui.atBottom, !detail.items.isEmpty {
                        Button { scroll.scrollTo("latest", anchor: .bottom) } label: {
                            Image(systemName: "arrow.down")
                                .padding(10).background(.regularMaterial, in: Circle())
                        }.accessibilityLabel("跳到最新").padding(10)
                    }
                }
            }
        }
    }

    private func composer(_ detail: MobileConversation) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider()
            if detail.uncertain {
                HStack {
                    Text("请先核对上一条消息的发送状态。").font(.caption)
                    Spacer()
                    Button("刷新历史") { Task { await workspace.reload(id) } }.font(.caption)
                    Button("已核对") { workspace.acknowledgeUncertainty(id) }.font(.caption)
                }.padding(.horizontal, 12)
            }
            if detail.photo != nil {
                HStack {
                    Label("已添加照片", systemImage: "photo").font(.caption)
                    Button("移除") { workspace.updatePhoto(id, nil) }.font(.caption)
                }.padding(.horizontal, 12)
            }
            TextField("发送给 Codex", text: Binding(
                get: { workspace.conversations[id]?.draft ?? "" },
                set: { workspace.updateDraft(id, $0) }
            ), axis: .vertical)
                .lineLimit(1...5).padding(.horizontal, 12).padding(.vertical, 9)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 12)
            modelControls(detail)
                .padding(.horizontal, 12)
            HStack(spacing: 12) {
                if let percent = detail.usage?.remainingPercent {
                    Text("上下文剩余 \(percent)%").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let active = detail.activity, !active.isEmpty {
                    Button { Task { await workspace.interrupt(id) } } label: {
                        Label("停止", systemImage: "stop.fill")
                    }.disabled(!workspace.connected)
                }
                PhotosPicker(selection: Binding(get: { ui.photo }, set: { selection in
                    ui.loadingPhoto = selection != nil
                    ui.photo = selection
                }), matching: .images) {
                    if ui.loadingPhoto { ProgressView().controlSize(.small).accessibilityLabel("正在读取照片") }
                    else { Image(systemName: "photo").accessibilityLabel("添加照片") }
                }.disabled(detail.sending || ui.loadingPhoto)
                Button { Task { await workspace.send(id) } } label: {
                    if detail.sending { ProgressView().controlSize(.small) }
                    else { Label("发送", systemImage: "arrow.up") }
                }
                .buttonStyle(.borderedProminent).disabled(ui.loadingPhoto || !workspace.canSend(id))
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
        }
        .background(.bar)
    }

    private func modelControls(_ detail: MobileConversation) -> some View {
        let selection = detail.model ?? detail.thread.configuredModel
        let model = selection.flatMap { id in workspace.models.first { $0.id == id } }
            ?? (selection == nil ? workspace.models.first(where: \.isDefault) : nil)
        let title = model?.name ?? selection ?? "默认模型"
        let effort = detail.effort ?? (detail.model == nil ? detail.thread.configuredEffort : nil)
        return HStack(spacing: 12) {
            Menu {
                option("沿用会话模型", selected: detail.model == nil) { workspace.selectModel(id, nil) }
                ForEach(workspace.models) { model in
                    option(model.name, selected: detail.model == model.id) { workspace.selectModel(id, model.id) }
                }
            } label: { Text(title).lineLimit(1) }
            .accessibilityLabel("模型，\(title)")

            Menu {
                option("沿用会话强度", selected: detail.effort == nil) { workspace.selectEffort(id, nil) }
                ForEach(model?.efforts ?? [], id: \.self) { effort in
                    option(effortTitle(effort), selected: detail.effort == effort) {
                        workspace.selectEffort(id, effort)
                    }
                }
            } label: { Text(effort.map(effortTitle) ?? "默认强度").lineLimit(1) }
            .accessibilityLabel("推理强度，\(effort.map(effortTitle) ?? "默认")")
            .disabled(model?.efforts.isEmpty != false && detail.effort == nil)
            Spacer(minLength: 0)
        }
        .font(.caption)
    }

    private func option(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }

    private func effortTitle(_ effort: String) -> String {
        switch effort {
        case "minimal": "极低"
        case "low": "低"
        case "medium": "中"
        case "high": "高"
        case "xhigh": "极高"
        default: effort
        }
    }

    private func approvalCard(_ approval: Approval) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(approval.title, systemImage: "hand.raised").font(.subheadline.weight(.semibold))
            if !approval.detail.isEmpty {
                Text(approval.detail).font(.caption.monospaced()).lineLimit(5).textSelection(.enabled)
            }
            if !approval.choices.isEmpty {
                HStack {
                    ForEach(approval.choices, id: \.self) { choice in
                        Button(approvalTitle(choice)) {
                            Task { await workspace.answer(approval, choice: choice) }
                        }
                        .buttonStyle(.bordered).font(.caption)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10)).padding(8)
    }

    private func approvalTitle(_ choice: String) -> String {
        switch choice {
        case "accept": return "允许一次"
        case "acceptForSession": return "会话内允许"
        case "decline": return "拒绝"
        default: return "取消任务"
        }
    }
}

private struct PhoneBottom: PreferenceKey {
    static let defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = min(value, nextValue()) }
}

private enum PhonePhoto {
    static func jpeg(_ data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary) else { throw ClientError.invalid("照片格式无法读取。") }
        let jpeg = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ClientError.invalid("无法处理照片。")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination), jpeg.length <= 5 * 1024 * 1024 else {
            throw ClientError.invalid("照片过大，无法发送。")
        }
        return jpeg as Data
    }
}
