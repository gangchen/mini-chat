import Foundation

public enum RPCEvent: Sendable {
    case notification(String, JSON)
    case request(JSON, String, JSON)
    case disconnected(String)
}

public actor RPCClient {
    public nonisolated let events: AsyncStream<RPCEvent>
    private let writer: AsyncStream<RPCEvent>.Continuation
    private let transport: SocketTransport
    private var reader: Task<Void, Never>?
    private var nextID = 0
    private var stopped = false
    private var pending: [Int: Pending] = [:]
    private var output: Output?
    private var outputTimer: Task<Void, Never>?
    private struct Pending {
        let reply: CheckedContinuation<JSON, Error>
        let timeout: Task<Void, Never>
    }

    private struct Output {
        let method: String
        let fields: [String: JSON]
        var text: String

        var event: RPCEvent {
            var params = fields
            params["delta"] = .string(text)
            return .notification(method, .object(params))
        }
    }

    public init(transport: SocketTransport) {
        self.transport = transport
        let bus = AsyncStream<RPCEvent>.makeStream(bufferingPolicy: .bufferingOldest(2048))
        events = bus.stream
        writer = bus.continuation
    }

    public var isOpen: Bool { !stopped }

    public func initialize() async throws {
        reader = Task { [weak self, transport] in
            do {
                try await transport.readMessages { [weak self] bytes in
                    try await self?.receive(bytes)
                }
                await self?.stop("Codex 连接已关闭。")
            } catch {
                await self?.stop(error.localizedDescription)
            }
        }
        _ = try await request("initialize", ["clientInfo": [
            "name": "mini_chat", "title": "Mini Chat", "version": "0.4"
        ]])
        try await write(["method": "initialized", "params": [:]])
    }

    public func request(_ method: String, _ params: JSON = [:], timeout: Duration = .seconds(20)) async throws -> JSON {
        guard !stopped else { throw ClientError.connection("Codex 连接已关闭。") }
        nextID += 1
        let id = nextID
        let message: JSON = ["id": .integer(id), "method": .string(method), "params": params]
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                if Task.isCancelled { reply.resume(throwing: CancellationError()); return }
                let deadline = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.fail(id, ClientError.timeout(method))
                }
                pending[id] = Pending(reply: reply, timeout: deadline)
                Task { [weak self] in
                    guard let self else { return }
                    do { try await self.write(message) }
                    catch { await self.fail(id, error) }
                }
            }
        } onCancel: {
            Task { await self.fail(id, CancellationError()) }
        }
    }

    public func requestSnapshot(_ method: String, _ params: JSON = [:],
                                timeout: Duration = .seconds(20)) async throws -> JSON {
        do {
            return try await request(method, params, timeout: timeout)
        } catch let error as ClientError {
            guard case .timeout = error, !stopped, !Task.isCancelled else { throw error }
            // Snapshot requests only read server state, so a late response is safe to ignore.
            return try await request(method, params, timeout: timeout)
        }
    }

    public func reply(id: JSON, result: JSON) async throws {
        try await write(["id": id, "result": result])
    }

    public func declineUnsupported(id: JSON) async throws {
        try await write(["id": id, "error": ["code": -32601, "message": "Unsupported client request"]])
    }

    public func close() { stop("连接已关闭。") }

    private func write(_ value: JSON) async throws {
        guard !stopped else { throw ClientError.connection("Codex 连接已关闭。") }
        let bytes = try JSONEncoder().encode(value)
        do { try await transport.send(bytes) }
        catch let error as ClientError { throw error }
        catch { throw ClientError.connection(error.localizedDescription) }
    }

    private func receive(_ bytes: Data) throws {
        let message = try JSONDecoder().decode(JSON.self, from: bytes)
        if let method = message["method"].string {
            let id = message["id"]
            let params = message["params"]
            if id == .null, method == "item/agentMessage/delta" || method == "item/commandExecution/outputDelta",
               var fields = params.object, let delta = fields.removeValue(forKey: "delta")?.string,
               fields["threadId"]?.string != nil, fields["itemId"]?.string != nil {
                collectOutput(method, fields: fields, delta: delta)
                return
            }
            flushOutput()
            guard !stopped else { return }
            let event: RPCEvent = id == .null
                ? .notification(method, params)
                : .request(id, method, params)
            publish(event)
        } else if let id = message["id"].integer {
            if let error = message["error"].object {
                fail(id, ClientError.remote(error["code"]?.integer ?? -1, error["message"]?.string ?? "Codex 请求失败。"))
            } else if let request = pending.removeValue(forKey: id) {
                request.timeout.cancel()
                request.reply.resume(returning: message["result"])
            }
        }
    }

    private func collectOutput(_ method: String, fields: [String: JSON], delta: String) {
        if output?.method != method || output?.fields != fields {
            flushOutput()
            guard !stopped else { return }
            output = Output(method: method, fields: fields, text: "")
            outputTimer = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                guard !Task.isCancelled else { return }
                await self?.flushOutput()
            }
        }
        output?.text += delta
        if (output?.text.utf8.count ?? 0) >= 64 * 1024 { flushOutput() }
    }

    private func flushOutput() {
        outputTimer?.cancel()
        outputTimer = nil
        guard let buffered = output else { return }
        output = nil
        publish(buffered.event)
    }

    private func publish(_ event: RPCEvent) {
        if case .dropped = writer.yield(event) {
            stop("Codex 事件队列已满，正在重新同步。")
        }
    }

    private func fail(_ id: Int, _ error: Error) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timeout.cancel()
        request.reply.resume(throwing: error)
    }

    private func stop(_ reason: String) {
        guard !stopped else { return }
        stopped = true
        flushOutput()
        reader?.cancel()
        reader = nil
        transport.close()
        for id in Array(pending.keys) { fail(id, ClientError.connection(reason)) }
        writer.yield(.disconnected(reason))
        writer.finish()
    }
}
