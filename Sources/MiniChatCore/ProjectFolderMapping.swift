import Foundation

public struct ProjectFolderMapping: Codable, Equatable, Sendable {
    public let localRoot: URL
    public let remoteRoot: String

    public init?(localRoot: URL, remoteRoot: String) {
        guard localRoot.isFileURL, remoteRoot.hasPrefix("/"),
              remoteRoot.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        self.localRoot = localRoot.standardizedFileURL.resolvingSymlinksInPath()
        self.remoteRoot = (remoteRoot as NSString).standardizingPath
    }

    public func remotePath(for localFolder: URL) -> String? {
        guard localFolder.isFileURL else { return nil }
        let path = localFolder.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let root = localRoot.pathComponents
        guard path.starts(with: root) else { return nil }
        return path.dropFirst(root.count).reduce(remoteRoot) { ($0 as NSString).appendingPathComponent($1) }
    }

    public func localFolder(for remotePath: String) -> URL? {
        let path = ((remotePath as NSString).standardizingPath as NSString).pathComponents
        let root = (remoteRoot as NSString).pathComponents
        guard path.starts(with: root) else { return nil }
        return path.dropFirst(root.count).reduce(localRoot) { $0.appendingPathComponent($1, isDirectory: true) }
    }
}
