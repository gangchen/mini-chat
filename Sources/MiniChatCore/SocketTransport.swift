import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

public final class SocketTransport: Sendable {
    public let messages: AsyncThrowingStream<Data, Error>
    private let channel: Channel
    private static let eventLoops = MultiThreadedEventLoopGroup.singleton
    private static let incomingMessageLimit = 64 * 1024 * 1024
    private static let outgoingMessageLimit = 16 * 1024 * 1024

    private init(channel: Channel, messages: AsyncThrowingStream<Data, Error>) {
        self.channel = channel
        self.messages = messages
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
        let stream = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(1024))
        let loop = channel.eventLoop
        let ready = loop.makePromise(of: Void.self)
        let request = HTTPRequestHandler(ready: ready)
        let upgrader = NIOWebSocketClientUpgrader(
            maxFrameSize: incomingMessageLimit,
            automaticErrorHandling: true
        ) { channel, _ in
            let aggregator = NIOWebSocketFrameAggregator(
                minNonFinalFragmentSize: 0, maxAccumulatedFrameCount: 2048,
                maxAccumulatedFrameSize: incomingMessageLimit
            )
            do {
                try channel.pipeline.syncOperations.addHandler(aggregator)
                try channel.pipeline.syncOperations.addHandler(WebSocketFrames(stream.continuation,
                                                                               heartbeatInterval: heartbeatInterval))
                return channel.eventLoop.makeSucceededFuture(())
            } catch {
                return channel.eventLoop.makeFailedFuture(error)
            }
        }
        let upgrade: NIOHTTPClientUpgradeConfiguration = (upgraders: [upgrader], completionHandler: { context in
            let completion = context.eventLoop.makePromise(of: Void.self)
            context.pipeline.removeHandler(request, promise: completion)
            completion.futureResult.cascade(to: ready)
        })
        let alarm = loop.scheduleTask(in: .seconds(7)) { channel.close(promise: nil) }
        defer { alarm.cancel() }
        do {
            try await channel.pipeline.addHTTPClientHandlers(withClientUpgrade: upgrade).get()
            try await channel.pipeline.addHandler(request).get()
            try await ready.futureResult.get()
        }
        catch {
            channel.close(promise: nil)
            throw error
        }
        return SocketTransport(channel: channel, messages: stream.stream)
    }

    public func send(_ bytes: Data) async throws {
        guard bytes.count <= Self.outgoingMessageLimit else { throw ClientError.invalid("消息超过大小限制。") }
        let buffer = channel.allocator.buffer(bytes: bytes)
        let frame = WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: buffer)
        try await channel.writeAndFlush(frame).get()
    }

    public func close() { channel.close(promise: nil) }
}

private final class HTTPRequestHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart
    let ready: EventLoopPromise<Void>

    init(ready: EventLoopPromise<Void>) { self.ready = ready }

    func handlerAdded(context: ChannelHandlerContext) {
        guard context.channel.isActive else {
            ready.fail(ClientError.connection("Codex 连接在握手前已关闭。"))
            return
        }
        var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/")
        head.headers.add(name: "Host", value: "localhost")
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .head(let response) = unwrapInboundIn(data) {
            ready.fail(ClientError.connection("远端 Codex 拒绝 WebSocket 握手（\(response.status.code)）。"))
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        ready.fail(ClientError.connection("无法连接远端 Codex socket。请确认远端服务已启动。"))
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        ready.fail(error)
        context.close(promise: nil)
    }
}

private final class WebSocketFrames: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame
    let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let heartbeatInterval: TimeAmount
    private var heartbeat: RepeatedTask?
    private var awaitingActivity = false

    init(_ continuation: AsyncThrowingStream<Data, Error>.Continuation, heartbeatInterval: TimeAmount) {
        self.continuation = continuation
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
            continuation.finish(throwing: ClientError.connection("Codex 连接未响应，正在重新连接。"))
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
            if case .dropped = continuation.yield(Data(frame.unmaskedData.readableBytesView)) {
                continuation.finish(throwing: ClientError.connection("通知缓冲区已满，需重新同步远端会话。"))
                context.close(promise: nil)
            }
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
        continuation.finish()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        switch (error as? NIOWebSocketError, error as? NIOWebSocketFrameAggregator.Error) {
        case (.invalidFrameLength, _), (_, .accumulatedFrameSizeIsTooLarge):
            continuation.finish(throwing: ClientError.connection("Codex 返回的消息大小无效或超过接收上限。"))
        default:
            continuation.finish(throwing: error)
        }
        context.close(promise: nil)
    }
}
