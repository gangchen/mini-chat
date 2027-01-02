import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct ConversationImage: Equatable, Sendable {
    public enum Source: Hashable, Sendable {
        case remote(path: String)
        case web(URL)
        case embedded(base64: String)
        case unavailable
    }

    public struct Original: Sendable {
        public let data: Data
        public let contentType: UTType

        fileprivate init(_ data: Data) throws {
            let image = try Self.imageSource(data)
            guard let identifier = CGImageSourceGetType(image) as String?,
                  let type = UTType(identifier), type.conforms(to: .image) else {
                throw ClientError.invalid("无法识别图片格式。")
            }
            self.data = data
            contentType = type
        }

        public func render(maximumPixelSize: Int? = nil) throws -> CGImage {
            let image = try Self.imageSource(data)
            let size: Int
            if let maximumPixelSize { size = maximumPixelSize }
            else {
                guard let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
                      let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else {
                    throw ClientError.invalid("无法读取原图尺寸。")
                }
                size = max(width, height)
            }
            guard let bitmap = CGImageSourceCreateThumbnailAtIndex(image, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: size,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary) else {
                throw ClientError.invalid("图片文件无法解码。")
            }
            return bitmap
        }

        public func fileName(suggested name: String) -> String {
            let leaf = (name as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleaned = leaf.components(separatedBy: .controlCharacters).joined()
            let base = cleaned.isEmpty || cleaned == "." || cleaned == ".." || cleaned == "/" ? "图片" : cleaned
            guard let suffix = contentType.preferredFilenameExtension else { return base }
            let current = (base as NSString).pathExtension
            if let currentType = UTType(filenameExtension: current), currentType.conforms(to: .image) {
                if currentType == contentType { return base }
                return (base as NSString).deletingPathExtension + "." + suffix
            }
            return base + "." + suffix
        }

        private static func imageSource(_ data: Data) throws -> CGImageSource {
            guard let image = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                throw ClientError.invalid("图片文件无法解码。")
            }
            return image
        }
    }

    public let name: String
    public let source: Source

    public init(name: String, source: Source) {
        self.name = name
        self.source = source
    }

    public init(url: URL, alt: String = "") {
        let name = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = url.lastPathComponent
        switch url.scheme?.lowercased() {
        case "https", "http":
            self.init(name: name.isEmpty ? (fallback.isEmpty ? "网页图片" : fallback) : name, source: .web(url))
        case "data":
            let parts = url.absoluteString.dropFirst(5).split(separator: ",", maxSplits: 1)
            let source: Source
            if parts.count == 2, parts[0].lowercased().hasPrefix("image/"), parts[0].lowercased().hasSuffix(";base64") {
                source = .embedded(base64: String(parts[1]))
            } else {
                source = .unavailable
            }
            self.init(name: name.isEmpty ? "图片" : name, source: source)
        case nil, "file", "sandbox":
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               components.host?.isEmpty != false, !components.path.isEmpty {
                self.init(name: name.isEmpty ? (fallback.isEmpty ? "图片" : fallback) : name,
                          source: .remote(path: components.path))
            } else {
                self.init(name: name.isEmpty ? "图片" : name, source: .unavailable)
            }
        default:
            self.init(name: name.isEmpty ? "图片" : name, source: .unavailable)
        }
    }

    public static func isRemoteImageLink(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case nil, "file", "sandbox":
            guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
            return type.conforms(to: .image)
        default:
            return false
        }
    }

    public static func thumbnail(_ data: Data) throws -> CGImage {
        try Original(data).render(maximumPixelSize: 1200)
    }

    public func load(using host: HostProfile, project: String) async throws -> CGImage {
        try await loadPreview(using: host, project: project).thumbnail
    }

    public func loadPreview(using host: HostProfile, project: String) async throws -> (original: Original, thumbnail: CGImage) {
        let original = try await loadOriginal(using: host, project: project)
        return (original, try original.render(maximumPixelSize: 1200))
    }

    public func loadOriginal(using host: HostProfile, project: String) async throws -> Original {
        let data: Data
        switch source {
        case .remote(let path):
            #if os(macOS)
            data = try await host.fetchConversationImage(path: path, project: project)
            #else
            throw ClientError.invalid("请通过对话连接读取远端图片。")
            #endif
        case .embedded(let base64):
            guard base64.utf8.count <= 12 * 1024 * 1024, let decoded = Data(base64Encoded: base64) else {
                throw ClientError.invalid("内嵌图片无法读取。")
            }
            data = decoded
        case .web(let url):
            data = try await Self.fetchWebImage(url)
        case .unavailable:
            throw ClientError.invalid("此记录没有可预览的图片文件。")
        }
        try Task.checkCancellation()
        return try Original(data)
    }

    private static func fetchWebImage(_ url: URL) async throws -> Data {
        guard url.user == nil, url.password == nil else { throw ClientError.invalid("图片地址包含登录信息。") }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        let limit = 12 * 1024 * 1024
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              response.expectedContentLength <= limit else {
            throw ClientError.invalid("网页图片不可用，或超过 12 MB。")
        }
        var result = Data()
        if response.expectedContentLength > 0 { result.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in bytes {
            guard result.count < limit else { throw ClientError.invalid("网页图片超过 12 MB。") }
            result.append(byte)
        }
        return result
    }
}
