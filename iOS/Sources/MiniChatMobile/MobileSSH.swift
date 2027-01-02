import CryptoKit
import Foundation
import MiniChatCore
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH
import Security

public struct MobileHost: Codable, Equatable, Sendable {
    public var address = ""
    public var port = 22
    public var user = ""
    public var socketPath = ""
    public var fingerprint = ""

    public init() {}

    public var isConfigured: Bool {
        address.range(of: #"^[A-Za-z0-9][A-Za-z0-9.:-]*$"#, options: .regularExpression) != nil
            && user.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_.-]*$"#, options: .regularExpression) != nil
            && (1...65535).contains(port)
            && socketPath.hasPrefix("/") && socketPath.rangeOfCharacter(from: .controlCharacters) == nil
            && fingerprint.range(of: #"^SHA256:[A-Za-z0-9+/]{43}$"#, options: .regularExpression) != nil
    }

    var socketCommand: String {
        "exec /usr/bin/nc -U '" + socketPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public func trimmed() -> Self {
        var host = self
        host.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        host.user = user.trimmingCharacters(in: .whitespacesAndNewlines)
        host.socketPath = socketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        host.fingerprint = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        return host
    }
}

public struct PhoneIdentity: Sendable {
    let key: NIOSSHPrivateKey

    public var publicKey: String { String(openSSHPublicKey: key.publicKey) + " mini-chat-iphone" }

    public init(rawRepresentation: Data) throws {
        key = NIOSSHPrivateKey(ed25519Key: try Curve25519.Signing.PrivateKey(rawRepresentation: rawRepresentation))
    }

    public static func loadOrCreate() throws -> Self {
        let locator: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.gangchen.minichat.ios",
            kSecAttrAccount as String: "ssh-ed25519"
        ]
        var query = locator
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data { return try Self(rawRepresentation: data) }
        guard status == errSecItemNotFound else { throw keychainError(status) }
        let key = Curve25519.Signing.PrivateKey()
        var item = locator
        item[kSecValueData as String] = key.rawRepresentation
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(item as CFDictionary, nil)
        if added == errSecDuplicateItem { return try loadOrCreate() }
        guard added == errSecSuccess else { throw keychainError(added) }
        return try Self(rawRepresentation: key.rawRepresentation)
    }

    private static func keychainError(_ status: OSStatus) -> ClientError {
        .connection("无法访问本机钥匙串（\(status)）。")
    }
}

public final class MobileSSHConnection: Sendable {
    public let transport: SocketTransport
    private let parent: Channel
    private static let group = MultiThreadedEventLoopGroup.singleton

    private init(transport: SocketTransport, parent: Channel) {
        self.transport = transport
        self.parent = parent
    }

    public static func open(host: MobileHost, identity: PhoneIdentity) async throws -> MobileSSHConnection {
        guard host.isConfigured else { throw ClientError.invalid("请填写 SSH 地址、用户、主机指纹和远端 socket。") }
        let failure = NIOLockedValueBox<String?>(nil)
        let parent = try await ClientBootstrap(group: group)
            .connectTimeout(.seconds(6))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let ssh = NIOSSHHandler(role: .client(.init(
                        userAuthDelegate: KeyAuthentication(user: host.user, identity: identity),
                        serverAuthDelegate: HostPin(fingerprint: host.fingerprint)
                    )), allocator: channel.allocator, inboundChildChannelInitializer: nil)
                    try channel.pipeline.syncOperations.addHandlers(ssh, SSHFailureHandler(failure))
                }
            }
            .connect(host: host.address, port: host.port).get()
        let deadline = parent.eventLoop.scheduleTask(in: .seconds(12)) { parent.close(promise: nil) }
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            do {
                let channel = try await parent.eventLoop.flatSubmit {
                    do {
                        let ssh = try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                        let ready = parent.eventLoop.makePromise(of: Channel.self)
                        let created = parent.eventLoop.makePromise(of: Channel.self)
                        created.futureResult.whenFailure { ready.fail($0) }
                        ssh.createChannel(created, channelType: .session) { child, _ in
                            child.eventLoop.makeCompletedFuture {
                                try child.pipeline.syncOperations.addHandler(SocketExec(command: host.socketCommand, ready: ready))
                            }
                        }
                        return ready.futureResult
                    } catch {
                        return parent.eventLoop.makeFailedFuture(error)
                    }
                }.get()
                let transport = try await SocketTransport.upgrade(on: channel)
                try Task.checkCancellation()
                return MobileSSHConnection(transport: transport, parent: parent)
            } catch {
                parent.close(promise: nil)
                if let detail = failure.withLockedValue({ $0 }) { throw ClientError.connection(detail) }
                throw error
            }
        } onCancel: {
            parent.close(promise: nil)
        }
    }

    public func close() {
        transport.close()
        parent.close(promise: nil)
    }

    deinit { close() }
}

private final class KeyAuthentication: NIOSSHClientUserAuthenticationDelegate {
    let user: String
    let identity: PhoneIdentity
    var offered = false

    init(user: String, identity: PhoneIdentity) {
        self.user = user
        self.identity = identity
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard availableMethods.contains(.publicKey), !offered else {
            nextChallengePromise.fail(ClientError.connection("Mac mini 未接受此设备的 SSH 公钥。"))
            return
        }
        offered = true
        nextChallengePromise.succeed(.init(username: user, serviceName: "ssh-connection",
                                           offer: .privateKey(.init(privateKey: identity.key))))
    }
}

public enum SSHHostFingerprint {
    public static func value(for key: NIOSSHPublicKey) -> String? {
        let fields = String(openSSHPublicKey: key).split(separator: " ")
        guard fields.count >= 2, let bytes = Data(base64Encoded: String(fields[1])) else { return nil }
        return "SHA256:" + Data(SHA256.hash(data: bytes)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
}

private struct HostPin: NIOSSHClientServerAuthenticationDelegate {
    let fingerprint: String

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        guard SSHHostFingerprint.value(for: hostKey) == fingerprint else {
            validationCompletePromise.fail(ClientError.connection("Mac mini 的 SSH 主机指纹不匹配。"))
            return
        }
        validationCompletePromise.succeed(())
    }
}

private final class SSHFailureHandler: ChannelInboundHandler {
    typealias InboundIn = NIOAny
    let detail: NIOLockedValueBox<String?>
    init(_ detail: NIOLockedValueBox<String?>) { self.detail = detail }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        detail.withLockedValue { $0 = (error as? ClientError)?.localizedDescription ?? "Mac mini 的 SSH 连接失败。" }
        context.close(promise: nil)
    }
}

private final class SocketExec: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    private let command: String
    private var ready: EventLoopPromise<Channel>?

    init(command: String, ready: EventLoopPromise<Channel>) {
        self.command = command
        self.ready = ready
    }

    func channelActive(context: ChannelHandlerContext) {
        let request = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
        context.triggerUserOutboundEvent(request, promise: nil)
        context.fireChannelActive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            ready?.succeed(context.channel)
            ready = nil
        case is ChannelFailureEvent, is SSHChannelRequestEvent.ExitStatus:
            let error = ClientError.connection("无法访问 Mac mini 的 Codex socket，请检查路径和服务状态。")
            ready?.fail(error)
            ready = nil
            context.fireErrorCaught(error)
            context.close(promise: nil)
        default: context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        ready?.fail(ClientError.connection("SSH 通道提前关闭。"))
        ready = nil
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let input = unwrapInboundIn(data)
        if input.type == .channel, case .byteBuffer(let bytes) = input.data {
            context.fireChannelRead(wrapInboundOut(bytes))
        }
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(unwrapOutboundIn(data)))),
                      promise: promise)
    }
}
