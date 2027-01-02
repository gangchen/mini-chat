import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum AttachmentSource: Sendable {
    case file(URL)
    case image(Data)

    public var name: String {
        switch self {
        case .file(let url): return url.lastPathComponent
        case .image: return "粘贴的图片.png"
        }
    }
}

public final class DraftAttachment: Identifiable, Sendable {
    public static let fileLimit = 50 * 1024 * 1024
    public static let messageLimit = 100 * 1024 * 1024
    public static let countLimit = 10

    public let id: UUID
    public let name: String
    public let byteCount: Int
    public let thumbnail: Data?
    public let isImage: Bool
    let file: URL
    private let storage: URL

    public init(_ source: AttachmentSource) throws {
        self.id = UUID()
        let storage = try makeAttachmentScratch()
        do {
            var name = Self.safeName(source.name)
            var destination = storage.appendingPathComponent(name)
            let previewSource: CGImageSource?
            let isImage: Bool
            switch source {
            case .image(let bytes):
                guard bytes.count <= Self.messageLimit,
                      let image = CGImageSourceCreateWithData(bytes as CFData, nil),
                      let png = Self.renderPNG(image, maximum: 4096) else {
                    throw ClientError.invalid("无法读取剪贴板图片，或剪贴板数据超过 100 MB。")
                }
                guard png.count <= Self.fileLimit else {
                    throw ClientError.invalid("剪贴板图片超过 50 MB。")
                }
                try png.write(to: destination)
                previewSource = CGImageSourceCreateWithData(png as CFData, nil)
                isImage = true
            case .file(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else {
                    throw ClientError.invalid("请选择普通文件。")
                }
                guard let size = values.fileSize, size <= Self.fileLimit else {
                    throw ClientError.invalid("单个附件不能超过 50 MB。")
                }
                try Self.snapshot(url, to: destination)
                let image = CGImageSourceCreateWithURL(destination as CFURL, nil)
                let type = image.flatMap { CGImageSourceGetType($0) as String? }
                let supported = [UTType.png.identifier, UTType.jpeg.identifier, UTType.gif.identifier, UTType.webP.identifier]
                if let type, supported.contains(type) {
                    isImage = true
                    previewSource = image
                } else if let type, UTType(type)?.conforms(to: .image) == true, let image,
                          let png = Self.renderPNG(image, maximum: 4096), png.count <= Self.fileLimit {
                    let converted = Self.safeName((name as NSString).deletingPathExtension + ".png")
                    let pngPath = storage.appendingPathComponent(converted)
                    if pngPath != destination { try FileManager.default.removeItem(at: destination) }
                    try png.write(to: pngPath)
                    name = converted
                    destination = pngPath
                    isImage = true
                    previewSource = CGImageSourceCreateWithData(png as CFData, nil)
                } else {
                    isImage = false
                    previewSource = nil
                }
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            let size = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            self.storage = storage
            self.file = destination
            self.name = name
            self.byteCount = size
            self.isImage = isImage
            self.thumbnail = previewSource.flatMap { Self.renderPNG($0, maximum: 320) }
        } catch {
            try? FileManager.default.removeItem(at: storage)
            throw error
        }
    }

    package init(restoring folder: URL, id: UUID, name: String, isImage: Bool) throws {
        guard Self.safeName(name) == name else { throw ClientError.invalid("附件名称无效。") }
        let url = folder.appendingPathComponent(name)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= Self.fileLimit else {
            throw ClientError.invalid("无法恢复附件。")
        }
        let scratch = try makeAttachmentScratch()
        let file = scratch.appendingPathComponent(name)
        do { try Self.snapshot(url, to: file) }
        catch {
            try? FileManager.default.removeItem(at: scratch)
            throw error
        }
        self.id = id
        self.name = name
        self.isImage = isImage
        self.byteCount = size
        self.file = file
        self.storage = scratch
        self.thumbnail = isImage ? CGImageSourceCreateWithURL(file as CFURL, nil)
            .flatMap { Self.renderPNG($0, maximum: 320) } : nil
    }

    package func persist(in folder: URL) throws {
        let destination = folder.appendingPathComponent(name)
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path) { return }
        try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let staged = folder.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: staged) }
        try Self.snapshot(file, to: staged)
        try manager.moveItem(at: staged, to: destination)
    }

    deinit { try? FileManager.default.removeItem(at: storage) }

    private static func snapshot(_ url: URL, to destination: URL) throws {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw ClientError.invalid("无法创建附件草稿。")
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var copied = 0
        while let bytes = try input.read(upToCount: 256 * 1024), !bytes.isEmpty {
            copied += bytes.count
            guard copied <= fileLimit else { throw ClientError.invalid("单个附件不能超过 50 MB。") }
            try output.write(contentsOf: bytes)
        }
    }

    private static func safeName(_ proposed: String) -> String {
        var name = proposed.components(separatedBy: .controlCharacters).joined(separator: "_")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "." || name == ".." { name = "附件" }
        guard name.utf8.count > 180 else { return name }
        let ext = (name as NSString).pathExtension
        let suffix = ext.utf8.count <= 16 && !ext.isEmpty ? "." + ext : ""
        var base = (name as NSString).deletingPathExtension
        while base.utf8.count > 180 - suffix.utf8.count { base.removeLast() }
        return base + suffix
    }

    private static func renderPNG(_ source: CGImageSource, maximum: Int) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximum
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return encoded as Data
    }
}

func makeAttachmentScratch() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("mini-chat-attachment-" + UUID().uuidString,
                                                                                  isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return directory
}
