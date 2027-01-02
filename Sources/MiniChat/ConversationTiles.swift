import CoreTransferable
import MiniChatCore
import UniformTypeIdentifiers
import SwiftUI

struct ConversationTiles<Content: View>: View {
    let layout: ConversationLayout
    let resize: (ConversationLayout.Divider, Double) -> Void
    let primaryLayout: Bool
    let expanded: Bool
    let drop: (String, ConversationLayout.Pane.ID) -> Bool
    @ViewBuilder let content: (ConversationLayout.Pane) -> Content
    @GestureState private var dragging: DraggedDivider?
    @StateObject private var hover = DividerHover()

    private struct DraggedDivider {
        let divider: ConversationLayout.Divider
        let fraction: CGFloat
    }

    var body: some View {
        GeometryReader { space in
            let panes = layout.panes
            let primary = panes.firstIndex { $0.id == layout.focusedPaneID } ?? 0
            let geometry = TileGeometry(count: panes.count, size: space.size, primary: primaryLayout ? primary : nil,
                                        fraction: fraction)
            ZStack(alignment: .topLeading) {
                ForEach(Array(zip(panes, geometry.cells)), id: \.0.id) { pane, cell in
                    let active = pane.id == layout.focusedPaneID
                    let frame = expanded && active ? CGRect(origin: .zero, size: space.size) : cell
                    content(pane)
                        .frame(width: frame.width, height: frame.height)
                        .clipped()
                        .opacity(expanded && !active ? 0 : 1)
                        .accessibilityHidden(expanded && !active)
                        .allowsHitTesting(!expanded || active)
                        .offset(x: frame.minX, y: frame.minY)
                        .zIndex(expanded && active ? 1 : 0)
                        .dropDestination(for: PaneDrag.self) { values, _ in
                            guard let value = values.first else { return false }
                            return drop(value.thread, pane.id)
                        }
                }
                if !expanded {
                    ForEach(geometry.dividers) { divider in
                        handle(divider, size: space.size)
                    }
                }
            }
            .frame(width: space.size.width, height: space.size.height, alignment: .topLeading)
            .coordinateSpace(name: "conversation-tiles")
            .clipped()
        }
    }

    private func fraction(_ divider: ConversationLayout.Divider) -> CGFloat {
        if let dragging, dragging.divider == divider { return dragging.fraction }
        return CGFloat(layout.fraction(for: divider))
    }

    private func handle(_ divider: TileGeometry.Handle, size: CGSize) -> some View {
        let frame = divider.frame
        let vertical = divider.id != .rows
        let highlighted = hover.divider == divider.id || dragging?.divider == divider.id
        let hitWidth: CGFloat = 12
        let available = vertical ? size.width : size.height
        let gap = vertical ? frame.width : frame.height
        let percent = Int((fraction(divider.id) * 100).rounded())
        func fractionAt(_ location: CGPoint) -> Double {
            let offset = vertical ? location.x : location.y
            return ConversationLayout.clamped(Double((offset - gap / 2) / max(1, available - gap)))
        }
        let dividerView = ZStack {
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: vertical ? 1 : frame.width, height: vertical ? frame.height : 1)
            Capsule()
                .fill(Color(nsColor: .secondaryLabelColor))
                .frame(width: vertical ? 3 : 24, height: vertical ? 24 : 3)
                .opacity(highlighted ? 1 : 0)
        }
            .frame(width: vertical ? hitWidth : frame.width, height: vertical ? frame.height : hitWidth)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { hover.divider = divider.id }
                else if hover.divider == divider.id { hover.divider = nil }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("conversation-tiles"))
                .updating($dragging) { value, active, _ in
                    active = DraggedDivider(divider: divider.id, fraction: CGFloat(fractionAt(value.location)))
                }
                .onEnded { value in
                    resize(divider.id, fractionAt(value.location))
                })
            .onTapGesture(count: 2) { resize(divider.id, 0.5) }
            .help("拖动调整大小，双击恢复等分")
            .accessibilityLabel(vertical ? "调整分屏宽度" : "调整分屏高度")
            .accessibilityValue("\(percent)%")
            .accessibilityAdjustableAction { direction in
                let current = layout.fraction(for: divider.id)
                switch direction {
                case .increment: resize(divider.id, current + 0.05)
                case .decrement: resize(divider.id, current - 0.05)
                @unknown default: break
                }
            }
            .offset(x: vertical ? frame.midX - hitWidth / 2 : frame.minX,
                    y: vertical ? frame.minY : frame.midY - hitWidth / 2)
        return resizePointer(dividerView, vertical: vertical)
    }

    @ViewBuilder
    private func resizePointer<Handle: View>(_ view: Handle, vertical: Bool) -> some View {
        if #available(macOS 15, *) { view.pointerStyle(vertical ? .columnResize : .rowResize) }
        else { view }
    }
}

private final class DividerHover: ObservableObject {
    @Published var divider: ConversationLayout.Divider?
}

private struct TileGeometry {
    typealias Divider = ConversationLayout.Divider
    struct Handle: Identifiable {
        let id: Divider
        let frame: CGRect
    }

    let cells: [CGRect]
    let dividers: [Handle]

    init(count: Int, size: CGSize, primary: Int?, fraction: (Divider) -> CGFloat) {
        if let primary, count > 1 {
            let gap = min(4, size.width)
            let mainWidth = (size.width - gap) * 0.7
            let sideHeight = max(0, (size.height - CGFloat(count - 2) * 4) / CGFloat(count - 1))
            var row = 0
            cells = (0..<count).map { index in
                if index == primary {
                    return CGRect(x: 0, y: 0, width: mainWidth, height: size.height)
                }
                defer { row += 1 }
                return CGRect(x: mainWidth + gap, y: CGFloat(row) * (sideHeight + 4),
                              width: size.width - mainWidth - gap, height: sideHeight)
            }
            dividers = []
            return
        }
        let twoRows = count > 2 || (count == 2 && size.width < 475)
        let gapX = min(4, size.width)
        let gapY = min(4, size.height)
        var cells: [CGRect] = []
        var dividers: [Handle] = []
        let topHeight = twoRows ? Self.split(size.height - gapY, at: fraction(.rows), minimum: 178) : size.height

        func addRow(count: Int, y: CGFloat, height: CGFloat, divider: Divider) {
            guard count > 0 else { return }
            if count == 1 {
                cells.append(CGRect(x: 0, y: y, width: size.width, height: height))
                return
            }
            let left = Self.split(size.width - gapX, at: fraction(divider), minimum: 225)
            cells.append(CGRect(x: 0, y: y, width: left, height: height))
            cells.append(CGRect(x: left + gapX, y: y, width: size.width - left - gapX, height: height))
            dividers.append(Handle(id: divider, frame: CGRect(x: left, y: y, width: gapX, height: height)))
        }

        let topCount = twoRows && count == 2 ? 1 : min(2, count)
        addRow(count: topCount, y: 0, height: topHeight, divider: .top)
        if twoRows {
            let bottomY = topHeight + gapY
            dividers.append(Handle(id: .rows, frame: CGRect(x: 0, y: topHeight, width: size.width, height: gapY)))
            addRow(count: count - topCount, y: bottomY, height: size.height - bottomY, divider: .bottom)
        }
        self.cells = cells
        self.dividers = dividers
    }

    private static func split(_ available: CGFloat, at fraction: CGFloat, minimum: CGFloat) -> CGFloat {
        let lower = min(minimum, available / 2)
        return min(available - lower, max(lower, available * fraction))
    }
}

struct PaneDrag: Codable, Transferable {
    let thread: String

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "local.minichat.conversation"))
    }
}
