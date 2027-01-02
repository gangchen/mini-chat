import MiniChatCore
import SwiftUI

@MainActor
final class HostMonitor: ObservableObject {
    @Published private(set) var sample: HostMetrics?
    @Published private(set) var isLive = false
    @Published private(set) var isUnavailable = false
    @Published private(set) var loadIsHigh = false

    private var connection: HostConnection?
    private var polling: Task<Void, Never>?
    private var isActive = false
    private var highSamples = 0

    func setConnection(_ connection: HostConnection?) {
        guard self.connection !== connection else { return }
        self.connection = connection
        restart()
    }

    func setActive(_ isActive: Bool) {
        guard self.isActive != isActive else { return }
        self.isActive = isActive
        restart()
    }

    func clearSample() {
        sample = nil
    }

    private func restart() {
        polling?.cancel()
        polling = nil
        isLive = false
        isUnavailable = false
        loadIsHigh = false
        highSamples = 0
        guard isActive, let connection else { return }

        polling = Task { [weak self] in
            while !Task.isCancelled {
                let next = ContinuousClock.now + .seconds(15)
                let sample = try? await connection.readMetrics()
                guard !Task.isCancelled, let self else { return }
                self.accept(sample)
                try? await Task.sleep(until: next, clock: .continuous)
            }
        }
    }

    private func accept(_ sample: HostMetrics?) {
        if let sample { self.sample = sample }
        isLive = sample != nil
        isUnavailable = sample == nil
        highSamples = sample?.hasHighLoad == true ? min(highSamples + 1, 3) : 0
        loadIsHigh = highSamples == 3
    }
}

struct HostStatus: View {
    @ObservedObject var monitor: HostMonitor
    let online: Bool
    let connectionStatus: String
    @Binding var showsDetails: Bool
    let editHost: () -> Void

    private var liveSample: HostMetrics? { online && monitor.isLive ? monitor.sample : nil }
    private var warning: String? {
        guard let liveSample else { return nil }
        switch liveSample.memoryPressure {
        case .critical: return "内存紧张"
        case .warning: return "内存偏高"
        default: return monitor.loadIsHigh ? "负载偏高" : nil
        }
    }
    private var dotColor: Color {
        if !online { return .secondary }
        if liveSample?.memoryPressure == .critical { return .red }
        return warning == nil ? .green : .orange
    }
    private var usage: String? {
        if let percent = liveSample?.cpuPercent { return "CPU \(percent)%" }
        if let load = liveSample?.load { return "负载 \(formatted(load.oneMinute))" }
        return nil
    }

    var body: some View {
        Button { showsDetails.toggle() } label: {
            HStack(spacing: 5) {
                Circle().fill(dotColor).frame(width: 7, height: 7)
                Text(online ? "Mac mini" : connectionStatus)
                if let usage { Text(usage).foregroundStyle(.secondary).monospacedDigit() }
                if let warning { Text(warning).foregroundStyle(dotColor) }
            }
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
        }
        .accessibilityLabel(["Mac mini", connectionStatus, usage, warning].compactMap { $0 }.joined(separator: "，"))
        .help("查看远程主机状态和连接设置")
        .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
            details
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Mac mini 状态").font(.headline)
                Spacer()
                Text(connectionStatus).font(.caption).foregroundStyle(.secondary)
            }
            if let sample = monitor.sample {
                metricRows(sample)
                Text("\(liveSample == nil ? "上次采样" : "采样时间") \(sample.sampledAt.formatted(date: .abbreviated, time: .standard))")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            } else if online && !monitor.isUnavailable {
                Text("正在读取主机状态…").foregroundStyle(.secondary)
            } else if !online {
                Text("连接 Mac mini 后显示主机状态。").foregroundStyle(.secondary)
            }
            if online && monitor.isUnavailable {
                Text("暂时无法读取主机状态，稍后会重试。")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }
            Divider()
            Button("连接设置…") {
                showsDetails = false
                editHost()
            }
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
    }

    private func metricRows(_ sample: HostMetrics) -> some View {
        VStack(spacing: 7) {
            LabeledContent("CPU 使用率", value: sample.cpuPercent.map { "\($0)%" } ?? "—")
            LabeledContent("平均负载 1 / 5 / 15 分钟", value: sample.load.map {
                [formatted($0.oneMinute), formatted($0.fiveMinutes), formatted($0.fifteenMinutes)].joined(separator: " / ")
            } ?? "—")
            LabeledContent("逻辑核心数", value: sample.logicalCPUs.map { $0.formatted() } ?? "—")
            LabeledContent("内存压力") {
                switch sample.memoryPressure {
                case .normal: Text("正常").foregroundStyle(.green)
                case .warning: Text("偏高").foregroundStyle(.orange)
                case .critical: Text("紧张").foregroundStyle(.red)
                case nil: Text("—").foregroundStyle(.secondary)
                }
            }
            LabeledContent("用户目录磁盘可用", value: sample.availableDiskBytes.map {
                ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
            } ?? "—")
        }
        .monospacedDigit()
    }

    private func formatted(_ load: Double) -> String {
        load.formatted(.number.precision(.fractionLength(2)))
    }
}
