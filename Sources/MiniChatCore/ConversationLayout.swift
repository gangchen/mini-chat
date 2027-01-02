public struct ConversationLayout: Equatable {
    public enum Divider: String, Codable { case rows, top, bottom }

    public struct Snapshot: Codable {
        fileprivate let threads: [String?]
        fileprivate let focusedIndex: Int?
        fileprivate let fractions: [Divider: Double]
    }

    public struct Pane: Identifiable, Equatable {
        public let id: Int
        public fileprivate(set) var threadID: String?
    }

    public private(set) var panes: [Pane] = []
    public private(set) var focusedPaneID: Pane.ID?
    private var nextID = 0
    private var fractions: [Divider: Double] = [:]
    private static let paneLimit = 4

    public init() {}

    public init(snapshot: Snapshot) {
        var seen: Set<String> = []
        for thread in snapshot.threads.prefix(Self.paneLimit) {
            let unique = thread.flatMap { !$0.isEmpty && seen.insert($0).inserted ? $0 : nil }
            appendPane(threadID: unique)
        }
        if let index = snapshot.focusedIndex, panes.indices.contains(index) { focus(panes[index].id) }
        else if let first = panes.first { focus(first.id) }
        for (divider, fraction) in snapshot.fractions { resize(divider, to: fraction) }
    }

    public var snapshot: Snapshot {
        Snapshot(threads: panes.map(\.threadID), focusedIndex: panes.firstIndex { $0.id == focusedPaneID },
                 fractions: fractions)
    }

    public func fraction(for divider: Divider) -> Double { fractions[divider] ?? 0.5 }

    public mutating func resize(_ divider: Divider, to fraction: Double) {
        guard fraction.isFinite else { return }
        let clamped = Self.clamped(fraction)
        fractions[divider] = clamped == 0.5 ? nil : clamped
    }

    public static func clamped(_ fraction: Double) -> Double { min(0.85, max(0.15, fraction)) }

    public var canOpenSplit: Bool {
        panes.count < Self.paneLimit || panes.contains { $0.threadID == nil }
    }

    public var openThreadIDs: [String] { panes.compactMap(\.threadID) }

    public var focusedThreadID: String? {
        panes.first { $0.id == focusedPaneID }?.threadID
    }

    public func pane(for thread: String) -> Pane? {
        panes.first { $0.threadID == thread }
    }

    public mutating func focus(_ id: Pane.ID) {
        if panes.contains(where: { $0.id == id }) { focusedPaneID = id }
    }

    public mutating func open(_ thread: String, inSplit: Bool = false) {
        if let existing = pane(for: thread) {
            if inSplit {
                if let empty = panes.first(where: { $0.threadID == nil }) { focus(empty.id) }
                else if canOpenSplit { appendPane(threadID: nil) }
                else { focus(existing.id) }
            } else {
                focus(existing.id)
            }
            return
        }

        if let empty = panes.firstIndex(where: { $0.threadID == nil }) {
            panes[empty].threadID = thread
            focus(panes[empty].id)
        } else if panes.isEmpty {
            appendPane(threadID: thread)
            if inSplit { appendPane(threadID: nil) }
        } else if inSplit {
            if canOpenSplit { appendPane(threadID: thread) }
        } else if let focused = panes.firstIndex(where: { $0.id == focusedPaneID }) {
            panes[focused].threadID = thread
        }
    }

    public mutating func place(_ thread: String, in paneID: Pane.ID) {
        guard let destination = panes.firstIndex(where: { $0.id == paneID }) else { return }
        if let source = panes.firstIndex(where: { $0.threadID == thread }), source != destination {
            panes.swapAt(source, destination)
            focus(panes[destination].id)
        } else {
            panes[destination].threadID = thread
            focus(paneID)
        }
    }

    package mutating func restorePanes(from original: Self) {
        let next = nextID
        self = original
        nextID = max(next, original.nextID)
    }

    public mutating func close(_ id: Pane.ID) {
        guard let index = panes.firstIndex(where: { $0.id == id }) else { return }
        panes.remove(at: index)
        if focusedPaneID == id {
            focusedPaneID = panes.isEmpty ? nil : panes[min(index, panes.count - 1)].id
        }
    }

    private mutating func appendPane(threadID: String?) {
        let pane = Pane(id: nextID, threadID: threadID)
        nextID += 1
        panes.append(pane)
        focusedPaneID = pane.id
    }
}
