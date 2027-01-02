import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

public final class SocketTransport: Sendable {
    private let inbound: NIOAsyncChannel<Data, Never>
    private static let eventLoops = MultiThreadedEventLoopGroup.singleton
    private static let incomingMessageLimit = 64 * 1024 * 1024
    private static let outgoingMessageLimit = 16 * 1024 * 1024

    private init(inbound: NIOAsyncChannel<Data, Never>) {
        self.inbound = inbound
    }

    public static func connect(path: String) async throws -> SocketTransport {
        try await connect(path: path, heartbeatInterval: .seconds(30))
    }

    package static func connect(path: String, heartbeatInterval: TimeAmount) async throws -> SocketTransport {
        let channel = try await ClientBootstrap(group: eventLoops)
            .connectTimeout(.seconds(5)).connect(unixDomainSocketPath: path).get()
        return try await upgrade(on: channel, heartbeatInterval: heartbeatInterval)
    }

    /// The channel must carry a byte stream to an App Server WebSocket listener.
    public static func upgrade(on channel: Channel) async throws -> SocketTransport {
        try await upgrade(on: channel, heartbeatInterval: .seconds(30))
    }

    private static func upgrade(on channel: Channel, heartbeatInterval: TimeAmount) async throws -> SocketTransport {
        let upgrader = NIOTypedWebSocketClientUpgrader<NIOAsyncChannel<Data, Never>>(
            maxFrameSize: incomingMessageLimit
        ) { channel, _ in
            let aggregator = NIOWebSocketFrameAggregator(
                minNonFinalFragmentSize: 0, maxAccumulatedFrameCount: 2048,
                maxAccumulatedFrameSize: incomingMessageLimit
            )
            return channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(aggregator)
                try channel.pipeline.syncOperations.addHandler(WebSocketFrames(heartbeatInterval: heartbeatInterval))
                // Let NIO pause reads when the RPC consumer falls behind.
                return try NIOAsyncChannel(wrappingChannelSynchronously: channel)
            }
        }
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/", headers: ["Host": "localhost"])
        let upgrade = NIOTypedHTTPClientUpgradeConfiguration(upgradeRequestHead: head, upgraders: [upgrader]) {
            $0.eventLoop.makeFailedFuture(ClientError.connection("远端 Codex 拒绝 WebSocket 握手。"))
        }
        let alarm = channel.eventLoop.scheduleTask(in: .seconds(7)) { channel.close(promise: nil) }
        defer { alarm.cancel() }
        do {
            let ready = try await channel.pipeline.configureUpgradableHTTPClientPipeline(
                configuration: .init(upgradeConfiguration: upgrade)
            ).get()
            return SocketTransport(inbound: try await ready.get())
        } catch {
            channel.close(promise: nil)
            throw error
        }
    }

    package func readMessages(_ handle: @escaping @Sendable (Data) async throws -> Void) async throws {
        try await inbound.executeThenClose { messages, _ in
            for try await bytes in messages {
                try await handle(bytes)
            }
        }
    }

    public func send(_ bytes: Data) async throws {
        guard bytes.count <= Self.outgoingMessageLimit else { throw ClientError.invalid("消息超过大小限制。") }
        let channel = inbound.channel
        let buffer = channel.allocator.buffer(bytes: bytes)
        let frame = WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: buffer)
        try await channel.writeAndFlush(frame).get()
    }

    public func close() { inbound.channel.close(promise: nil) }
}

private final class WebSocketFrames: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias InboundOut = Data
    typealias OutboundOut = WebSocketFrame
    private let heartbeatInterval: TimeAmount
    private var heartbeat: RepeatedTask?
    private var awaitingActivity = false

    init(heartbeatInterval: TimeAmount) {
        self.heartbeatInterval = heartbeatInterval
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let bound = context.loopBound
        heartbeat = context.eventLoop.scheduleRepeatedTask(initialDelay: heartbeatInterval, delay: heartbeatInterval) { [weak self] _ in
            self?.checkLiveness(context: bound.value)
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        heartbeat?.cancel()
    }

    private func checkLiveness(context: ChannelHandlerContext) {
        if awaitingActivity {
            heartbeat?.cancel()
            context.fireErrorCaught(ClientError.connection("Codex 连接未响应，正在重新连接。"))
            context.close(promise: nil)
            return
        }
        awaitingActivity = true
        let ping = WebSocketFrame(fin: true, opcode: .ping, maskKey: .random(),
                                  data: context.channel.allocator.buffer(capacity: 0))
        context.writeAndFlush(wrapOutboundOut(ping), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        awaitingActivity = false
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text:
            context.fireChannelRead(wrapInboundOut(Data(frame.unmaskedData.readableBytesView)))
        case .ping:
            let pong = WebSocketFrame(fin: true, opcode: .pong, maskKey: .random(), data: frame.unmaskedData)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
        case .connectionClose:
            let close = WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: .random(), data: frame.unmaskedData)
            let reply = context.writeAndFlush(wrapOutboundOut(close))
            reply.whenComplete { _ in context.close(promise: nil) }
        default:
            break
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        heartbeat?.cancel()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        switch (error as? NIOWebSocketError, error as? NIOWebSocketFrameAggregator.Error) {
        case (.invalidFrameLength, _), (_, .accumulatedFrameSizeIsTooLarge):
            context.fireErrorCaught(ClientError.connection("Codex 返回的消息大小无效或超过接收上限。"))
        default:
            context.fireErrorCaught(error)
        }
        context.close(promise: nil)
    }
}
