import Foundation

public struct HostProfile: Codable, Hashable, Sendable {
    public var address = ""
    public var user = ""
    public var port = 22
    public var identityPath = ""
    public var codexPath = ""
    public var socketPath = ""
    public init() {}

    public var isConfigured: Bool {
        let addressOK = address.range(of: #"^[A-Za-z0-9][A-Za-z0-9.:-]*$"#, options: .regularExpression) != nil
        let userOK = user.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil
        return addressOK && userOK && (1...65535).contains(port)
            && socketPath.hasPrefix("/") && socketPath.isPrintablePath && !socketPath.contains(":")
            && codexPath.hasPrefix("/") && codexPath.isPrintablePath
    }

    #if os(macOS)
    private var ssh: [String] {
        var arguments = [
            "-F", "/dev/null", "-T", "-a", "-x", "-p", String(port),
            "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "ConnectTimeout=6", "-o", "ServerAliveInterval=8", "-o", "ServerAliveCountMax=2"
        ]
        if !identityPath.isEmpty { arguments += ["-i", identityPath, "-o", "IdentitiesOnly=yes"] }
        return arguments + ["-l", user]
    }

    func arguments(beforeHost extra: [String], command: String? = nil) throws -> [String] {
        guard isConfigured else {
            throw ClientError.invalid("请检查主机地址、SSH 用户、端口和远端绝对路径。")
        }
        return ssh + extra + ["--", address] + (command.map { [$0] } ?? [])
    }

    public func startDaemon() async throws {
        let args = try arguments(beforeHost: [], command: codexPath.shellQuoted + " app-server daemon start")
        let process = try SSHProcess(arguments: args)
        defer { process.stop() }
        for _ in 0..<160 {
            if !process.process.isRunning {
                if process.process.terminationStatus == 0 { return }
                throw ClientError.connection(process.failure(or: "Mac mini 上的 Codex 服务启动失败。"))
            }
            try await Task.sleep(for: .milliseconds(125))
        }
        throw ClientError.timeout("启动远端 daemon")
    }

    private static let standaloneConversationsFolder = "Library/Application Support/Mini Chat/Standalone Chats"

    package static let standaloneConversationScript = #"""
        set -eu
        case "$HOME" in
            /?*) ;;
            *) exit 1 ;;
        esac
        umask 077
        root="$HOME/\#(standaloneConversationsFolder)"
        /bin/mkdir -p "$root"
        stamp=$(/bin/date +%Y-%m-%d)
        exec /usr/bin/mktemp -d "$root/$stamp-XXXXXXXX"
        """#

    package static func isStandaloneConversationDirectory(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.isPrintablePath else { return false }
        let directory = path as NSString
        return directory.deletingLastPathComponent.hasSuffix("/" + standaloneConversationsFolder)
            && directory.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2}-[A-Za-z0-9]{8}$"#,
                                                   options: .regularExpression) != nil
    }

    package func createStandaloneConversationDirectory() async throws -> String {
        let args = try arguments(beforeHost: [], command: "/bin/sh -c " + Self.standaloneConversationScript.shellQuoted)
        let process = try SSHProcess(arguments: args, captureOutput: true)
        defer { process.stop() }
        for _ in 0..<120 {
            if !process.process.isRunning {
                guard process.process.terminationStatus == 0 else {
                    throw ClientError.connection(process.failure(or: "无法在 Mac mini 上创建对话工作目录。"))
                }
                if let path = try process.output().split(whereSeparator: \.isNewline).last.map(String.init),
                   Self.isStandaloneConversationDirectory(path) {
                    return path
                }
                throw ClientError.connection("Mac mini 未返回有效的对话工作目录。")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ClientError.timeout("创建对话工作目录")
    }

    public func uploadAttachments(_ draft: [DraftAttachment]) async throws -> UploadedAttachments {
        try await AttachmentTransfer.upload(draft) { archive in
            let command = "/bin/sh -c " + AttachmentTransfer.receiverScript.shellQuoted +
                #" mini-chat "$HOME/Library/Application Support/Mini Chat Attachments""#
            let args = try arguments(beforeHost: [], command: command)
            let process = try SSHProcess(arguments: args, input: archive, captureOutput: true)
            defer { process.stop() }
            for _ in 0..<1800 {
                if !process.process.isRunning {
                    guard process.process.terminationStatus == 0 else {
                        throw ClientError.connection(process.failure(or: "上传附件失败。"))
                    }
                    guard let path = try process.output().split(whereSeparator: \.isNewline).last,
                          path.contains("/Library/Application Support/Mini Chat Attachments/") else {
                        throw ClientError.connection("Mac mini 未返回附件保存位置。")
                    }
                    return String(path)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw ClientError.timeout("上传附件")
        }
    }

    package func fetchConversationImage(path: String, project: String) async throws -> Data {
        guard !path.isEmpty, path.isPrintablePath, project.isPrintablePath else {
            throw ClientError.invalid("图片路径无效。")
        }
        let limit = DraftAttachment.fileLimit
        let command = ["/usr/bin/perl", "-e", Self.imageReader.shellQuoted, "--",
                       path.shellQuoted, project.shellQuoted, String(limit)].joined(separator: " ")
        let arguments = try arguments(beforeHost: [], command: command)
        let process = try SSHProcess(arguments: arguments, captureOutput: true)
        defer { process.stop() }
        for _ in 0..<600 {
            if !process.process.isRunning {
                guard process.process.terminationStatus == 0 else {
                    throw ClientError.connection(process.failure(or: "无法从 Mac mini 读取图片。"))
                }
                return try process.outputBytes(limit: limit)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ClientError.timeout("读取图片")
    }

    package static let imageReader = #"""
        use strict;
        use warnings;
        use Cwd qw(abs_path);
        use Fcntl qw(O_RDONLY O_NOFOLLOW O_NONBLOCK);
        my ($path, $project, $limit) = @ARGV;
        my $home = $ENV{HOME};
        my $codex = $ENV{CODEX_HOME} || "$home/.codex";
        my $project_ok = $project =~ m{^/} && $project ne "/";
        if ($path !~ m{^/}) {
            die "相对图片路径需要对话的项目目录。\n" unless $project_ok;
            $path = "$project/$path";
        }
        my $target = abs_path($path);
        die "Mac mini 上找不到图片。\n" unless defined $target && -f $target;
        my @roots = ("$home/Library/Application Support/Mini Chat Attachments", "$codex/generated_images");
        push @roots, $project if $project_ok;
        die "图片文件不在项目或附件目录内。\n" unless grep {
            my $root = abs_path($_);
            defined $root && $root ne "/" && index($target, "$root/") == 0
        } @roots;
        sysopen(my $file, $target, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            or die "无法打开图片文件。\n";
        die "只支持普通图片文件。\n" unless -f $file;
        die "图片超过预览大小限制。\n" if -s $file > $limit;
        binmode($file);
        binmode(STDOUT);
        while (1) {
            my $count = read($file, my $chunk, 65536);
            die "无法读取图片文件。\n" unless defined $count;
            last if $count == 0;
            $limit -= $count;
            die "图片超过预览大小限制。\n" if $limit < 0;
            print $chunk or die "无法传输图片。\n";
        }
        """#
    #endif
}

private extension String {
    var isPrintablePath: Bool { rangeOfCharacter(from: .controlCharacters) == nil }
    var shellQuoted: String { "'" + replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

#if os(macOS)
private final class SSHProcess {
    let directory: URL
    let process = Process()
    private let log: URL
    private let stdout: URL?

    init(arguments: [String], directory: URL = URL(fileURLWithPath: "/tmp/mc-" + UUID().uuidString.prefix(16)),
         input: URL? = nil, captureOutput: Bool = false) throws {
        self.directory = directory
        self.log = directory.appendingPathComponent("ssh.log")
        self.stdout = captureOutput ? directory.appendingPathComponent("ssh.out") : nil
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw ClientError.connection("无法创建 SSH 诊断文件。")
            }
            let errorLog = try FileHandle(forWritingTo: log)
            defer { try? errorLog.close() }
            let source = try input.map { try FileHandle(forReadingFrom: $0) }
            defer { try? source?.close() }
            let destination = try stdout.map { url in
                guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw ClientError.connection("无法创建 SSH 输出文件。")
                }
                return try FileHandle(forWritingTo: url)
            }
            defer { try? destination?.close() }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = arguments
            process.standardInput = source ?? FileHandle.nullDevice
            process.standardOutput = destination ?? FileHandle.nullDevice
            process.standardError = errorLog
            try process.run()
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func output() throws -> String {
        guard let stdout else { return "" }
        let reader = try FileHandle(forReadingFrom: stdout)
        defer { try? reader.close() }
        return String(decoding: try reader.read(upToCount: 16 * 1024) ?? Data(), as: UTF8.self)
    }

    func outputBytes(limit: Int) throws -> Data {
        guard let stdout else { throw ClientError.connection("没有收到图片数据。") }
        let reader = try FileHandle(forReadingFrom: stdout)
        defer { try? reader.close() }
        guard let data = try reader.read(upToCount: limit + 1), !data.isEmpty, data.count <= limit else {
            throw ClientError.invalid("图片为空或超过预览大小限制。")
        }
        return data
    }

    func failure(or fallback: String) -> String {
        guard let reader = try? FileHandle(forReadingFrom: log) else { return fallback }
        defer { try? reader.close() }
        let tail = (try? reader.seekToEnd()) ?? 0
        try? reader.seek(toOffset: tail > 2048 ? tail - 2048 : 0)
        let contents = (try? reader.read(upToCount: 2048)) ?? Data()
        let error = String(decoding: contents, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return error.isEmpty ? fallback : error
    }

    func stop() {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: directory)
    }

    deinit { stop() }
}

public final class HostConnection {
    public let transport: SocketTransport
    private let ssh: SSHProcess
    private let metricsArguments: [String]

    private init(transport: SocketTransport, ssh: SSHProcess, metricsArguments: [String]) {
        self.transport = transport
        self.ssh = ssh
        self.metricsArguments = metricsArguments
    }

    public static func open(_ profile: HostProfile) async throws -> HostConnection {
        let directory = URL(fileURLWithPath: "/tmp/mc-" + UUID().uuidString.prefix(16))
        let socket = directory.appendingPathComponent("rpc.sock").path
        let control = directory.appendingPathComponent("control.sock").path
        let arguments = try profile.arguments(beforeHost: [
            "-N", "-M", "-S", control, "-o", "ExitOnForwardFailure=yes", "-o", "StreamLocalBindMask=0177",
            "-L", socket + ":" + profile.socketPath
        ])
        let metricsArguments = try profile.arguments(
            beforeHost: ["-S", control, "-o", "ControlMaster=no", "-o", "ProxyCommand=/usr/bin/false"],
            command: "/bin/sh -c " + HostMetrics.sampleScript.shellQuoted)
        let ssh = try SSHProcess(arguments: arguments, directory: directory)
        do {
            for _ in 0..<64 {
                guard ssh.process.isRunning else {
                    throw ClientError.connection(ssh.failure(or: "SSH 连接已关闭。"))
                }
                if FileManager.default.fileExists(atPath: socket) {
                    do {
                        return HostConnection(transport: try await SocketTransport.connect(path: socket), ssh: ssh,
                                              metricsArguments: metricsArguments)
                    } catch {
                        throw ClientError.connection(ssh.failure(or: error.localizedDescription))
                    }
                }
                try await Task.sleep(for: .milliseconds(125))
            }
            throw ClientError.connection(ssh.failure(or: "等待 SSH Unix socket 转发超时。"))
        } catch {
            ssh.stop()
            throw error
        }
    }

    package func readMetrics() async throws -> HostMetrics {
        try Task.checkCancellation()
        let sampler = try SSHProcess(arguments: metricsArguments, captureOutput: true)
        defer { sampler.stop() }
        for _ in 0..<60 {
            if !sampler.process.isRunning {
                guard sampler.process.terminationStatus == 0, let sample = try HostMetrics(output: sampler.output()) else {
                    throw ClientError.connection("远程主机状态暂时不可用。")
                }
                return sample
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ClientError.timeout("读取主机状态")
    }

    public func close() {
        transport.close()
        ssh.stop()
    }

    deinit { close() }
}
#endif
