import AppKit
import MiniChatCore
import SwiftUI

struct DraftAttachmentChip: View {
    let attachment: DraftAttachment
    let sending: Bool
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if let data = attachment.thumbnail, let preview = NSImage(data: data) {
                Image(nsImage: preview)
                    .resizable().scaledToFill()
                    .frame(width: 36, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "doc").foregroundStyle(.secondary).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.name).font(.caption).lineLimit(1)
                    .truncationMode(.middle)
                Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.byteCount), countStyle: .file))
                    .font(.caption2).foregroundStyle(.secondary)
            }.frame(maxWidth: 110, alignment: .leading)
            Button(action: remove) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless).disabled(sending)
                .help("移除附件").accessibilityLabel("移除 \(attachment.name)")
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
        .help(attachment.name)
    }
}
