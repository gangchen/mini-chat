import MiniChatCore
import SwiftUI

@MainActor
struct ContextUsageControl: View {
    let usage: ContextUsage?
    let compact: Bool
    let compressing: Bool
    let unavailable: String?
    let compress: () -> Void

    @StateObject private var popover = ContextPopoverState()

    var body: some View {
        let value = usage?.remainingPercent.map { "\($0)%" } ?? "—"
        Button { popover.togglePin() } label: {
            Text(compact ? value : "上下文 \(value)").monospacedDigit()
        }
        .buttonStyle(.bordered)
        .fixedSize()
        .accessibilityLabel(usage?.remainingPercent.map { "上下文剩余 \($0)%" } ?? "上下文用量")
        .accessibilityHint("显示详细用量和压缩操作")
        .onHover { popover.hover($0, overButton: true) }
        .popover(isPresented: $popover.presented, arrowEdge: .top) {
            details
                .onHover { popover.hover($0, overButton: false) }
        }
        .onChange(of: popover.presented) { _, visible in
            if !visible { popover.reset() }
        }
        .onDisappear { popover.reset() }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("上下文用量").font(.headline)
            if let usage {
                VStack(spacing: 5) {
                    LabeledContent("已用 token", value: usage.used.formatted())
                    LabeledContent("剩余 token", value: usage.remaining?.formatted() ?? "—")
                    LabeledContent("窗口上限", value: usage.capacity?.formatted() ?? "—")
                }
                .monospacedDigit()
            } else {
                Text("等待 Codex 回报上下文用量。").font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Button("压缩上下文") {
                    popover.pin()
                    compress()
                }
                .disabled(unavailable != nil)
                if compressing { ProgressView().controlSize(.small) }
            }
            if let unavailable {
                Text(unavailable).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(15)
        .frame(width: 260, alignment: .leading)
    }
}

@MainActor
private final class ContextPopoverState: ObservableObject {
    @Published var presented = false
    private var pinned = false
    private var overButton = false
    private var overContents = false
    private var timer: Task<Void, Never>?

    func hover(_ inside: Bool, overButton: Bool) {
        if overButton { self.overButton = inside }
        else { overContents = inside }
        timer?.cancel()
        if inside, overButton, !presented {
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                if self?.overButton == true { self?.presented = true }
            }
        } else if !inside, presented, !pinned, !self.overButton, !overContents {
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(320)) } catch { return }
                guard let self, !pinned, !self.overButton, !overContents else { return }
                presented = false
            }
        }
    }

    func togglePin() {
        if pinned {
            presented = false
            reset()
        } else {
            pin()
        }
    }

    func pin() {
        timer?.cancel()
        pinned = true
        presented = true
    }

    func reset() {
        timer?.cancel()
        pinned = false
        overButton = false
        overContents = false
    }
}
