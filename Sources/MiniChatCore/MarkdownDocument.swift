import Foundation

public struct MarkdownDocument: Sendable {
    public enum InlineContent {
        case text(AttributedString)
        case image(ConversationImage)
        case fileLink(AttributedString, URL)
    }

    private enum InlineDestination: Equatable {
        case image(URL)
        case file(URL)
    }

    public struct Block: Sendable {
        public enum Content: Sendable {
            case paragraph(AttributedString)
            case heading(Int, AttributedString)
            case code(String?, String)
            case divider
            case table(Table)
        }

        public var content: Content
        public let quoteDepth: Int
        public let listDepth: Int
        public let marker: String?
    }

    public struct Table: Sendable {
        public let columns: [PresentationIntent.TableColumn]
        public var rows: [[AttributedString]]
    }

    public let blocks: [Block]

    public init(_ source: String) {
        guard let parsed = try? AttributedString(markdown: source, options: .init(interpretedSyntax: .full)),
              !parsed.characters.isEmpty else {
            blocks = source.isEmpty ? [] : [.init(content: .paragraph(AttributedString(source)), quoteDepth: 0, listDepth: 0, marker: nil)]
            return
        }
        var blocks: [Block] = []
        var groups: [(components: [PresentationIntent.IntentType], text: AttributedString)] = []
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            var text = AttributedString(parsed[run.range])
            text.presentationIntent = nil
            if case .tableCell = components.first?.kind, run.inlinePresentationIntent?.contains(.inlineHTML) == true {
                let original = String(text.characters)
                let lines = original.replacingOccurrences(of: #"<br[ \t]*/?>"#, with: "\n",
                                                          options: [.regularExpression, .caseInsensitive])
                if lines != original {
                    var attributes = run.attributes
                    attributes.presentationIntent = nil
                    attributes.inlinePresentationIntent?.remove(.inlineHTML)
                    text = AttributedString(lines, attributes: attributes)
                }
            }
            if groups.last?.components.first?.identity == components.first?.identity, !groups.isEmpty {
                groups[groups.count - 1].text.append(text)
            } else {
                groups.append((components, text))
            }
        }
        var listItems: Set<Int> = []
        var tableIndices: [Int: Int] = [:]
        for group in groups {
            let components = group.components
            let text = group.text
            var quoteDepth = 0
            var listDepth = 0
            var marker: String?
            for (index, component) in components.enumerated() {
                switch component.kind {
                case .blockQuote: quoteDepth += 1
                case .orderedList, .unorderedList: listDepth += 1
                case .listItem(let ordinal) where marker == nil:
                    if listItems.insert(component.identity).inserted {
                        if let parent = components.dropFirst(index + 1).first, case .orderedList = parent.kind {
                            marker = "\(ordinal)."
                        } else {
                            marker = "•"
                        }
                    }
                default: break
                }
            }
            let content: Block.Content
            switch components.first?.kind {
            case .header(let level): content = .heading(level, text)
            case .codeBlock(let language):
                var code = String(text.characters)
                if code.last == "\n" { code.removeLast() }
                content = .code(language, code)
            case .thematicBreak: content = .divider
            case .tableCell(let column):
                guard components.count >= 3,
                      case .table(let columns) = components[2].kind, columns.indices.contains(column) else { continue }
                let row: Int
                switch components[1].kind {
                case .tableHeaderRow: row = 0
                case .tableRow(let index): row = index
                default: continue
                }
                let tableID = components[2].identity
                let blockIndex = tableIndices[tableID] ?? blocks.count
                if blockIndex == blocks.count {
                    let table = Table(columns: columns, rows: [])
                    blocks.append(.init(content: .table(table), quoteDepth: quoteDepth, listDepth: listDepth, marker: marker))
                    tableIndices[tableID] = blockIndex
                }
                guard case .table(var table) = blocks[blockIndex].content else { continue }
                while table.rows.count <= row {
                    table.rows.append(Array(repeating: AttributedString(), count: columns.count))
                }
                table.rows[row][column] = text
                blocks[blockIndex].content = .table(table)
                continue
            default: content = .paragraph(text)
            }
            blocks.append(.init(content: content, quoteDepth: quoteDepth, listDepth: listDepth, marker: marker))
        }
        self.blocks = blocks
    }

    public static func inlineContent(_ text: AttributedString) -> [InlineContent] {
        var segments: [(destination: InlineDestination?, text: AttributedString)] = []
        for run in text.runs {
            let destination: InlineDestination?
            if let imageURL = run.imageURL ?? run.link.flatMap({ ConversationImage.isRemoteImageLink($0) ? $0 : nil }) {
                destination = .image(imageURL)
            } else if let fileURL = run.link, ProjectFileLink(fileURL) != nil {
                destination = .file(fileURL)
            } else {
                destination = nil
            }
            let slice = AttributedString(text[run.range])
            if let index = segments.indices.last, segments[index].destination == destination {
                segments[index].text.append(slice)
            } else {
                segments.append((destination, slice))
            }
        }
        return segments.compactMap { segment in
            let label = String(segment.text.characters)
            switch segment.destination {
            case .image(let url):
                return .image(ConversationImage(url: url, alt: label == "\u{FFFC}" ? "" : label))
            case .file(let url):
                var title = segment.text
                title.link = nil
                return .fileLink(title, url)
            case nil:
                return label.allSatisfy(\.isWhitespace) ? nil : .text(segment.text)
            }
        }
    }
}
