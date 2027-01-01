import MiniChatCore
import SwiftUI

struct QuotaPopover: View {
    let quota: AccountQuota

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Codex 账户额度").font(.headline)
            if let primary = quota.primary { window(primary, fallback: "主要限额") }
            if let secondary = quota.secondary { window(secondary, fallback: "次要限额") }
            if quota.primary == nil, quota.secondary == nil {
                Text("当前连接暂无账户额度数据。").foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 255, alignment: .leading)
    }

    private func window(_ window: AccountQuota.Window, fallback: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(duration(window.durationMinutes) ?? fallback)
                Spacer()
                Text("剩余 \(window.remainingPercent)%").monospacedDigit()
            }
            ProgressView(value: Double(window.remainingPercent), total: 100)
                .accessibilityLabel("额度剩余 \(window.remainingPercent)%")
            if let date = window.resetTime {
                Text("重置于 \(date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func duration(_ minutes: Int?) -> String? {
        guard let minutes, minutes > 0 else { return nil }
        if minutes.isMultiple(of: 1440) { return "\(minutes / 1440) 天" }
        if minutes.isMultiple(of: 60) { return "\(minutes / 60) 小时" }
        return "\(minutes) 分钟"
    }
}
