import Foundation

public struct ProjectFileLink: Identifiable, Equatable, Sendable {
    public let path: String
    public let line: Int?

    public var id: String { "\(path)#\(line ?? 0)" }
    public var name: String { path.split(separator: "/").last.map(String.init) ?? path }

    package init(path: String) {
        self.path = path
        self.line = nil
    }

    public init?(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil, components.port == nil else { return nil }
        let scheme = components.scheme?.lowercased()
        let host = components.host?.lowercased() ?? ""
        let encodedPath: String
        if scheme == nil || scheme == "file" || scheme == "sandbox" {
            guard host.isEmpty || (scheme == "file" && host == "localhost") else { return nil }
            encodedPath = components.percentEncodedPath
        } else {
            // A relative link such as README.md:15 is parsed as a URL scheme.
            guard host.isEmpty, scheme?.contains(".") == true,
                  url.absoluteString.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*\.[A-Za-z0-9]+:[0-9]+(?::[0-9]+)?$"#,
                                           options: .regularExpression) != nil else { return nil }
            encodedPath = url.absoluteString
        }
        let suffix = encodedPath.range(of: #":[0-9]+(?::[0-9]+)?$"#, options: .regularExpression)
        let fragmentLine = components.fragment.flatMap { fragment -> Int? in
            guard fragment.range(of: #"^L[0-9]+(?:-L?[0-9]+)?$"#, options: .regularExpression) != nil else { return nil }
            return Int(fragment.dropFirst().prefix(while: \.isNumber))
        }
        let suffixLine = suffix.flatMap { Int(encodedPath[$0].dropFirst().prefix(while: \.isNumber)) }
        let encodedFile = suffix.map { String(encodedPath[..<$0.lowerBound]) } ?? encodedPath
        guard let path = encodedFile.removingPercentEncoding, !path.isEmpty,
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        self.path = path
        line = (fragmentLine ?? suffixLine).flatMap { $0 > 0 ? $0 : nil }
    }

    public static func scopedPath(_ path: String, in project: String) throws -> String {
        let root = normalizedAbsolutePath(project)
        guard let root, root != "/", !path.isEmpty,
              let target = normalizedAbsolutePath(path.hasPrefix("/") ? path : root + "/" + path),
              target == root || target.hasPrefix(root + "/") else {
            throw ClientError.invalid("文件不在这条对话的项目目录内。")
        }
        return target
    }

    private static func normalizedAbsolutePath(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        var segments: [Substring] = []
        for segment in path.split(separator: "/") {
            switch segment {
            case ".": continue
            case "..":
                if !segments.isEmpty { segments.removeLast() }
            default: segments.append(segment)
            }
        }
        return "/" + segments.joined(separator: "/")
    }
}
