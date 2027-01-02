import AppKit
import MiniChatCore
import SwiftUI

struct MessageContent: View, Equatable {
    let source: String
    let images: ConversationImageContext
    @Environment(\.openURL) private var openURL
    @StateObject private var rendered = Rendering()

    private final class Rendering: ObservableObject {
        @Published var document: MarkdownDocument?
        var source: String?
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.source == rhs.source && lhs.images == rhs.images }

    @ViewBuilder var body: some View {
        if source.utf8.count <= 8_192 {
            let blocks = MarkdownDocument(source).blocks
            VStack(alignment: .leading, spacing: 8) {
                ForEach(blocks.indices, id: \.self) { index in block(blocks[index]) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Group {
                if let document = rendered.document, rendered.source == source {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(document.blocks.indices, id: \.self) { index in block(document.blocks[index]) }
                    }
                } else {
                    ProgressView("正在整理长消息…").controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .task(id: source) {
                let text = source
                guard rendered.source != text else { return }
                let parser = Task.detached(priority: .userInitiated) { MarkdownDocument(text) }
                let document = await parser.value
                guard !Task.isCancelled else { return }
                rendered.source = text
                rendered.document = document
            }
        }
    }

    private func block(_ block: MarkdownDocument.Block) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            if let marker = block.marker {
                Text(verbatim: marker).foregroundStyle(.secondary).fixedSize()
            }
            content(block.content)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(block.listDepth) * 15)
        .padding(.leading, CGFloat(block.quoteDepth) * 10)
        .overlay(alignment: .leading) {
            if block.quoteDepth > 0 {
                Rectangle().fill(Color.secondary.opacity(0.35)).frame(width: 2)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private func content(_ content: MarkdownDocument.Block.Content) -> some View {
        switch content {
        case .paragraph(let text):
            richText(text).font(.body)
        case .heading(let level, let text):
            richText(text).font(level == 1 ? .title2 : level == 2 ? .title3 : .headline)
                .fontWeight(.semibold).accessibilityAddTraits(.isHeader)
        case .code(let language, let code):
            codeBlock(language: language, code: code)
        case .divider:
            Divider().accessibilityHidden(true)
        case .table(let table):
            tableView(table)
        }
    }

    @ViewBuilder
    private func richText(_ text: AttributedString) -> some View {
        let parts = MarkdownDocument.inlineContent(text)
        if parts.isEmpty { Text(text).textSelection(.enabled) }
        else if parts.count == 1, case .text(let contents) = parts[0] {
            Text(contents).textSelection(.enabled)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(parts.indices, id: \.self) { index in
                    switch parts[index] {
                    case .text(let contents): Text(contents).textSelection(.enabled)
                    case .image(let image): images.preview(image)
                    case .fileLink(let title, let url):
                        Button { openURL(url) } label: { Text(title) }
                            .buttonStyle(.link)
                            .accessibilityAddTraits(.isLink)
                    }
                }
            }
        }
    }

    private func tableView(_ table: MarkdownDocument.Table) -> some View {
        ScrollView(.horizontal) {
            MarkdownTableLayout(columns: table.columns.count) {
                ForEach(table.rows.indices, id: \.self) { row in
                    ForEach(table.columns.indices, id: \.self) { column in
                        let horizontal = columnAlignment(table.columns[column].alignment)
                        richText(table.rows[row][column])
                            .font(row == 0 ? .subheadline.weight(.semibold) : .callout)
                            .multilineTextAlignment(horizontal == .trailing ? .trailing
                                                    : horizontal == .center ? .center : .leading)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity,
                                   alignment: Alignment(horizontal: horizontal, vertical: .top))
                            .background(row == 0 ? Color(nsColor: .controlBackgroundColor)
                                                 : Color(nsColor: .textBackgroundColor))
                            .accessibilityAddTraits(row == 0 ? [.isHeader] : [])
                    }
                }
            }
            .padding(1)
            .background(Color.secondary.opacity(0.22))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .background(ConversationScrollBehavior())
        }
        .accessibilityLabel("表格")
    }

    private func columnAlignment(_ alignment: PresentationIntent.TableColumn.Alignment) -> HorizontalAlignment {
        switch alignment {
        case .center: return .center
        case .right: return .trailing
        default: return .leading
        }
    }

    private func codeBlock(language: String?, code: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if let language, !language.isEmpty {
                    Text(verbatim: language).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("复制") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                }.buttonStyle(.plain).font(.caption)
            }
            .padding(7)
            Divider()
            ScrollView(.horizontal) {
                Text(verbatim: code).font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(9)
                    .background(ConversationScrollBehavior())
            }
        }
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.18)) }
    }
}

private struct MarkdownTableLayout: Layout {
    let columns: Int
    private let spacing: CGFloat = 1

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (widths, heights) = measurements(subviews)
        return CGSize(width: extent(widths), height: extent(heights))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (widths, heights) = measurements(subviews)
        var y = bounds.minY
        for (row, height) in heights.enumerated() {
            var x = bounds.minX
            for (column, width) in widths.enumerated() {
                let index = row * columns + column
                guard subviews.indices.contains(index) else { break }
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                                      proposal: ProposedViewSize(width: width, height: height))
                x += width + spacing
            }
            y += height + spacing
        }
    }

    private func measurements(_ subviews: Subviews) -> (widths: [CGFloat], heights: [CGFloat]) {
        guard columns > 0, !subviews.isEmpty else { return ([], []) }
        var widths = Array(repeating: CGFloat(66), count: columns)
        for (index, subview) in subviews.enumerated() {
            let column = index % columns
            let idealWidth = subview.sizeThatFits(.unspecified).width
            widths[column] = min(300, max(widths[column], idealWidth))
        }
        // Measure wrapping at the final column widths before choosing each row's height.
        var heights = Array(repeating: CGFloat.zero, count: (subviews.count + columns - 1) / columns)
        for (index, subview) in subviews.enumerated() {
            let row = index / columns
            let width = widths[index % columns]
            let wrappedHeight = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
            heights[row] = max(heights[row], wrappedHeight)
        }
        return (widths, heights)
    }

    private func extent(_ lengths: [CGFloat]) -> CGFloat {
        lengths.reduce(0, +) + CGFloat(max(0, lengths.count - 1)) * spacing
    }
}
