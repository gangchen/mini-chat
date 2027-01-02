import Foundation
import MiniChatCore

@main
struct ProtocolProbe {
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--check-policy"] {
            try checkPolicy()
            return
        }
        if arguments == ["--check-client"] {
            try checkClientPresentation()
            try checkConversationProgress()
            try checkTimelineActivityGrouping()
            try checkHostMetrics()
            return
        }
        if arguments == ["--check-layout"] {
            try checkConversationLayout()
            return
        }
        guard let socket = arguments.first else {
            throw ClientError.invalid("Usage: ProtocolProbe <local-unix-socket> [fixture-project]")
        }
        let initial = try await client(at: socket)
        let rows = try await initial.request("thread/list", ["limit": 1])
        guard rows["data"].array != nil else { throw ClientError.invalid("Thread listing has no data array") }
        guard arguments.count > 1 else {
            print("WebSocket handshake and thread list passed")
            await initial.close()
            return
        }
        let thread = try await startTurn(initial, cwd: arguments[1], prompt: "Use the test fixture only")
        let second = try await startTurn(initial, cwd: arguments[1], prompt: "Second live thread")
        let fixture = URL(fileURLWithPath: arguments[1])
        let started = ["started", "started-second"].map { fixture.appendingPathComponent($0).path }
        for _ in 0..<160 {
            if started.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard started.allSatisfy({ FileManager.default.fileExists(atPath: $0) }) else {
            throw ClientError.invalid("Fixture did not receive both concurrent model requests")
        }
        await initial.close()

        let later = try await client(at: socket)
        for id in [thread, second] {
            let state = try await later.request("thread/read", ["threadId": .string(id)])
            guard state["thread"]["status"]["type"] == "active" else {
                throw ClientError.invalid("Turn did not remain active: " + state["thread"]["status"].display)
            }
            _ = try await later.request("thread/resume", ["threadId": .string(id), "excludeTurns": true])
        }
        try Data().write(to: fixture.appendingPathComponent("release"), options: .atomic)
        let expected = [thread: "Response after client disconnect", second: "Second response after client disconnect"]
        var completed: Set<String> = []
        var usage: Set<String> = []
        for await event in later.events {
            switch event {
            case .notification("thread/tokenUsage/updated", let data):
                if let id = data["threadId"].string, ContextUsage(data["tokenUsage"]) != nil { usage.insert(id) }
            case .notification("turn/completed", let data):
                guard let id = data["threadId"].string, expected[id] != nil else { continue }
                guard data["turn"]["status"] == "completed" else {
                    throw ClientError.invalid(data["turn"]["error"]["message"].string ?? "Fixture did not complete")
                }
                completed.insert(id)
            default: break
            }
            if completed.count == expected.count, usage.isSuperset(of: expected.keys) { break }
        }
        guard completed.count == expected.count, usage.isSuperset(of: expected.keys) else {
            throw ClientError.invalid("Missing completion or usage events after reconnecting")
        }
        for (id, reply) in expected {
            let history = try await later.request("thread/turns/list", ["threadId": .string(id), "itemsView": "full"])
            let answers = history["data"].array?.flatMap { $0["items"].array ?? [] }
                .filter { $0["type"] == "agentMessage" }.compactMap { $0["text"].string }
            guard answers == [reply] else { throw ClientError.invalid("Missing or interleaved history") }
        }
        print("Two live threads, reconnect, per-thread usage and independent history passed")

        _ = try await later.request("thread/name/set", ["threadId": .string(second), "name": "分屏测试"])
        let named = try await later.request("thread/read", ["threadId": .string(second), "includeTurns": false])
        guard ThreadSummary(named["thread"])?.title == "分屏测试" else {
            throw ClientError.invalid("Thread title was not stored")
        }

        let commandTurn = try await later.request("turn/start", [
            "threadId": .string(thread), "approvalPolicy": "on-request",
            "sandboxPolicy": AccessMode.workspaceWrite.turnPolicy(cwd: arguments[1]),
            "input": [["type": "text", "text": "Fixture approval test", "text_elements": []]]
        ])
        guard let commandTurnID = commandTurn["turn"]["id"].string else {
            throw ClientError.invalid("No approval-test turn ID")
        }
        var sawApproval = false
        var resolvedApproval = false
        var nameUpdated = false
        for await event in later.events {
            switch event {
            case .request(let id, let method, let params):
                guard let approval = Approval(id: id, method: method, payload: params),
                      let response = approval.response(for: "accept") else {
                    throw ClientError.invalid("Unexpected test request \(method): " + params.display)
                }
                sawApproval = true
                try await later.reply(id: id, result: response)
            case .notification("serverRequest/resolved", _):
                resolvedApproval = true
            case .notification("thread/name/updated", let data) where data["threadId"].string == second:
                nameUpdated = data["threadName"] == "分屏测试"
            case .notification("turn/completed", let params)
                where params["turn"]["id"].string == commandTurnID:
                guard sawApproval, resolvedApproval, nameUpdated, params["turn"]["status"] == "completed" else {
                    throw ClientError.invalid("Approval request, resolution or title update was not observed")
                }
                let grant = fixture.appendingPathComponent("approved-once.txt")
                guard try String(contentsOf: grant, encoding: .utf8) == "approved\n" else {
                    throw ClientError.invalid("One-time approval did not run the command")
                }
                print("Title update, one-time command approval and confirmation passed")

                let project = fixture.appendingPathComponent("project")
                try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
                let start = try await later.request("thread/start", [
                    "cwd": .string(project.path), "approvalPolicy": AccessMode.readOnly.approvalPolicy,
                    "sandbox": AccessMode.readOnly.sandbox
                ])
                guard let isolatedThread = start["thread"]["id"].string else {
                    throw ClientError.invalid("Missing full-access test thread")
                }
                try await exercisePermissionGrant(later, thread: isolatedThread, cwd: project.path)
                try await expectSilentTurn(later, thread: isolatedThread, mode: .workspaceWrite,
                                           cwd: project.path, prompt: "Fixture reuse permission test")
                let session = fixture.appendingPathComponent("session-granted.txt")
                guard try String(contentsOf: session, encoding: .utf8) == "session access\n" else {
                    throw ClientError.invalid("Session-granted permission was not reused")
                }
                print("Session permission request, server confirmation and reuse on the next turn passed")

                try await expectSilentTurn(later, thread: isolatedThread, mode: .fullAccess,
                                           cwd: project.path, prompt: "Fixture full access test")
                let outside = fixture.appendingPathComponent("full-access-grant.txt")
                guard try String(contentsOf: outside, encoding: .utf8) == "full access\n" else {
                    throw ClientError.invalid("Full-access turn did not write the isolated fixture outside its project")
                }
                print("Full-access override and isolated out-of-workspace write without approval passed")
                try await checkAttachments(later, fixture: fixture)
                try await checkSteering(later, fixture: fixture)
                try await checkProjectPages(later, directory: project.path, original: isolatedThread)
                let folder = fixture.appendingPathComponent("新建项目").path
                _ = try await later.request("fs/createDirectory", ["path": .string(folder), "recursive": false])
                let check = try await later.request("fs/getMetadata", ["path": .string(folder)])
                guard check["isDirectory"].bool == true else { throw ClientError.invalid("Project folder was not created") }
                print("Remote project folder creation passed")
                try await checkStandaloneConversations(later, fixture: fixture)
                try await checkParallelStreaming(later, fixture: fixture)
                try await checkStructuredAnswer(later, fixture: fixture)
                await later.close()
                return
            default: break
            }
        }
        throw ClientError.invalid("No approval-test completion event")
    }

    private static func client(at path: String) async throws -> RPCClient {
        let transport = try await SocketTransport.connect(path: path)
        let rpc = RPCClient(transport: transport)
        try await rpc.initialize()
        return rpc
    }

    private static func checkStructuredAnswer(_ client: RPCClient, fixture: URL) async throws {
        let thread = try await startTurn(client, cwd: fixture.path, prompt: "Fixture structured question")
        var answered: String?
        var resolved = false
        var finalText = ""
        for await event in client.events {
            switch event {
            case .request(let id, let method, let params):
                guard let question = ConversationQuestion(id: id, method: method, payload: params),
                      question.threadID == thread, question.prompts.first?.options.count == 2,
                      let response = question.response(["choice": "Confirmed"]) else {
                    throw ClientError.invalid("The structured question could not be validated (\(method)): \(params.display)")
                }
                answered = question.id
                try await client.reply(id: id, result: response)
            case .notification("serverRequest/resolved", let params) where params["requestId"].display == answered:
                resolved = true
            case .notification("item/agentMessage/delta", let params) where params["threadId"].string == thread:
                finalText += params["delta"].string ?? ""
            case .notification("turn/completed", let params) where params["threadId"].string == thread:
                guard answered != nil, resolved, params["turn"]["status"] == "completed",
                      finalText == "Structured answer received" else {
                    throw ClientError.invalid("The structured answer did not resume and complete the turn")
                }
                print("Structured question, answer validation, server acknowledgement, and resumed turn passed")
                return
            case .disconnected(let reason):
                throw ClientError.connection(reason)
            default: break
            }
        }
        throw ClientError.invalid("Structured answer stream closed before completion")
    }

    private static func checkParallelStreaming(_ client: RPCClient, fixture: URL) async throws {
        let streaming = try await startTurn(client, cwd: fixture.path, prompt: "Fixture streaming burst")
        let marker = fixture.appendingPathComponent("burst-written").path
        for _ in 0..<160 {
            if FileManager.default.fileExists(atPath: marker) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard FileManager.default.fileExists(atPath: marker) else {
            throw ClientError.invalid("Fixture did not send the streaming burst")
        }
        let parallel = try await startTurn(client, cwd: fixture.path, prompt: "Fixture reply during burst")
        var output = [streaming: "", parallel: ""]
        var parallelFinished = false
        for await event in client.events {
            switch event {
            case .notification("item/agentMessage/delta", let data):
                guard let id = data["threadId"].string, let delta = data["delta"].string else { continue }
                output[id]? += delta
            case .notification("turn/completed", let data):
                let id = data["threadId"].string
                if id == parallel {
                    guard data["turn"]["status"] == "completed",
                          output[parallel] == "Reply while the other turn is streaming" else {
                        throw ClientError.invalid("The parallel reply was incomplete")
                    }
                    parallelFinished = true
                    try Data().write(to: fixture.appendingPathComponent("release-burst"), options: .atomic)
                } else if id == streaming {
                    guard parallelFinished, data["turn"]["status"] == "completed",
                          output[streaming] == String(repeating: "a", count: 5000) else {
                        throw ClientError.invalid("Streaming text was lost or the parallel turn was blocked")
                    }
                    print("Parallel turn completed during a 5,000-delta stream without dropping output")
                    return
                }
            case .disconnected(let reason):
                throw ClientError.connection(reason)
            default: break
            }
        }
        throw ClientError.invalid("The concurrent stream ended before both turns completed")
    }

    private static func checkStandaloneConversations(_ client: RPCClient, fixture: URL) async throws {
        let home = fixture.appendingPathComponent("测试 Home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        var directories: Set<String> = []
        for _ in 0..<2 {
            let output = Pipe()
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", HostProfile.standaloneConversationScript]
            shell.environment = ["HOME": home.path]
            shell.standardOutput = output
            try shell.run()
            shell.waitUntilExit()
            let path = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .newlines)
            guard shell.terminationStatus == 0, path.hasPrefix(home.path + "/"),
                  HostProfile.isStandaloneConversationDirectory(path), directories.insert(path).inserted else {
                throw ClientError.invalid("Standalone conversation did not get a unique workspace")
            }
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            guard attributes[.posixPermissions] as? Int == 0o700 else {
                throw ClientError.invalid("Standalone workspace is not private")
            }
            let start = try await client.request("thread/start", [
                "cwd": .string(path), "approvalPolicy": "never", "sandbox": "read-only"
            ])
            guard let thread = ThreadSummary(start["thread"]),
                  ProjectConversations.directory(thread.cwd) == ProjectConversations.directory(path),
                  ProjectConversations.project(for: thread.cwd, in: [fixture.path]) == nil else {
                throw ClientError.invalid("Codex did not use the standalone workspace")
            }
        }
        print("Two standalone chats used distinct private workspaces outside the project")
    }

    private static func checkSteering(_ client: RPCClient, fixture: URL) async throws {
        let start = try await client.request("thread/start", [
            "cwd": .string(fixture.path), "approvalPolicy": "never", "sandbox": "read-only"
        ])
        guard let thread = start["thread"]["id"].string else { throw ClientError.invalid("Missing steering thread") }
        let running = try await client.request("turn/start", [
            "threadId": .string(thread), "input": [UploadedAttachments.textInput("Fixture steering test")]
        ])
        guard let turn = running["turn"]["id"].string else { throw ClientError.invalid("Missing active turn for steering") }
        let started = fixture.appendingPathComponent("started-steer").path
        for _ in 0..<160 {
            if FileManager.default.fileExists(atPath: started) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard FileManager.default.fileExists(atPath: started) else { throw ClientError.invalid("Steering fixture did not start") }
        let supplied = "Fixture immediate follow-up"
        let steered = try await client.request("turn/steer", [
            "threadId": .string(thread), "expectedTurnId": .string(turn),
            "clientUserMessageId": .string(UUID().uuidString), "input": [UploadedAttachments.textInput(supplied)]
        ])
        guard steered["turnId"].string == turn else { throw ClientError.invalid("Steering did not use the active turn") }
        try Data().write(to: fixture.appendingPathComponent("release-steer"), options: .atomic)
        for await event in client.events {
            if case .notification("turn/completed", let data) = event, data["turn"]["id"].string == turn {
                guard data["turn"]["status"] == "completed" else { throw ClientError.invalid("Steered turn did not finish") }
                let history = try await client.request("thread/turns/list", ["threadId": .string(thread), "itemsView": "full"])
                let stored = history["data"].array ?? []
                let items = (stored.first?["items"].array ?? []).compactMap(TimelineItem.init)
                guard stored.count == 1,
                      items.contains(where: { $0.kind == "userMessage" && $0.text == supplied }) else {
                    throw ClientError.invalid("Steering message was not stored in the original turn")
                }
                print("Immediate follow-up reached the existing turn without interrupting it")
                try await verifyCompaction(client, thread: thread)
                return
            }
        }
        throw ClientError.invalid("Steered turn did not complete")
    }

    private static func verifyCompaction(_ client: RPCClient, thread: String) async throws {
        _ = try await client.request("thread/compact/start", ["threadId": .string(thread)])
        var sawItem = false
        for await event in client.events {
            switch event {
            case .notification("item/completed", let data)
                where data["threadId"].string == thread && data["item"]["type"] == "contextCompaction":
                sawItem = true
            case .notification("turn/completed", let data) where data["threadId"].string == thread:
                guard data["turn"]["status"] == "completed", sawItem else {
                    throw ClientError.invalid("Manual compaction did not complete: \(data["turn"]["error"].display)")
                }
                print("Manual compaction produced a context compaction item and completed")
                return
            default: break
            }
        }
        throw ClientError.invalid("Missing manual compaction completion event")
    }

    private static func checkProjectPages(_ client: RPCClient, directory: String, original: String) async throws {
        let second = try await startTurn(client, cwd: directory, prompt: "Second conversation in the fixture project")
        for await event in client.events {
            if case .notification("turn/completed", let data) = event, data["threadId"].string == second { break }
        }
        let first = try await client.request("thread/list", ProjectConversations.listRequest(directory: directory, limit: 1))
        guard let cursor = first["nextCursor"].string,
              let item = first["data"].array?.first.flatMap(ThreadSummary.init), item.cwd == directory else {
            throw ClientError.invalid("Project did not load a filtered first page")
        }
        let next = try await client.request("thread/list",
                                            ProjectConversations.listRequest(directory: directory, cursor: cursor, limit: 1))
        guard let older = next["data"].array?.first.flatMap(ThreadSummary.init), older.cwd == directory,
              Set([item.id, older.id]) == Set([original, second]) else {
            throw ClientError.invalid("Older project conversation was missing or a different folder leaked into the results")
        }
        print("Project folder filter and older conversation pagination passed")
    }

    private static func checkAttachments(_ client: RPCClient, fixture: URL) async throws {
        let note = fixture.appendingPathComponent("notes with spaces %.txt")
        try Data("mini-chat file payload".utf8).write(to: note)
        let png = try Data(contentsOf: fixture.appendingPathComponent("fixture-image.png"))
        let pictured = try DraftAttachment(.image(png))
        let file = try DraftAttachment(.file(note))
        try Data("changed after attaching".utf8).write(to: note)
        guard pictured.isImage, pictured.thumbnail != nil, !file.isImage, file.name == "notes with spaces %.txt" else {
            throw ClientError.invalid("Unexpected draft attachment metadata")
        }

        let archiveRoot = fixture.appendingPathComponent("Library/Application Support/Mini Chat Attachments")
        let upload = try await AttachmentTransfer.upload([pictured, file]) { archive in
            try receiveFixtureArchive(archive, base: archiveRoot)
        }
        guard upload.matches([pictured, file]), !upload.matches([file, pictured]) else {
            throw ClientError.invalid("Attachment order or draft identity was lost")
        }
        let mixed = upload.turnInput(text: "Fixture attachments test")
        guard mixed.count == 3, mixed[1]["type"] == "localImage", let imagePath = mixed[1]["path"].string,
              FileManager.default.fileExists(atPath: imagePath),
              mixed[2]["text"].string?.contains("notes with spaces %.txt") == true else {
            throw ClientError.invalid("Images and files were not encoded as expected")
        }
        try await verifyAttachmentTurn(client, cwd: fixture.path, input: mixed,
                                       expected: "Attachment image and file reached Codex")
        let onlyImage = try await AttachmentTransfer.upload([pictured]) { archive in
            try receiveFixtureArchive(archive, base: archiveRoot)
        }
        try await verifyAttachmentTurn(client, cwd: fixture.path, input: onlyImage.turnInput(text: ""),
                                       expected: "Image-only attachment reached Codex")
        print("Private attachment archive, mixed message, file snapshot and image-only message passed")
        try await checkImagePreview(fixture: fixture, attachmentPath: imagePath, png: png)
    }

    private static func checkImagePreview(fixture: URL, attachmentPath: String, png: Data) async throws {
        let project = fixture.appendingPathComponent("preview project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let filename = "词图 ' a.png"
        try png.write(to: project.appendingPathComponent(filename))
        let outside = fixture.appendingPathComponent("outside.png")
        try png.write(to: outside)
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("outside.png"),
                                                   withDestinationURL: outside)
        func read(_ path: String, project root: String, limit: Int = 4096) throws -> Data? {
            let reader = Process()
            let output = Pipe()
            reader.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            reader.arguments = ["-e", HostProfile.imageReader, "--", path, root, String(limit)]
            reader.environment = ["HOME": fixture.path]
            reader.standardOutput = output
            reader.standardError = FileHandle.nullDevice
            try reader.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            reader.waitUntilExit()
            return reader.terminationStatus == 0 ? data : nil
        }
        guard let attachment = try read(attachmentPath, project: ""),
              try read(filename, project: project.path) == png,
              try read("outside.png", project: project.path) == nil,
              try read(filename, project: project.path, limit: 4) == nil else {
            throw ClientError.invalid("Image preview reader lost a project image or exceeded its scope or size limit")
        }
        _ = try ConversationImage.thumbnail(attachment)
        let inline = ConversationImage(name: "fixture", source: .embedded(base64: png.base64EncodedString()))
        let image = try await inline.loadPreview(using: HostProfile(), project: project.path)
        let fullSize = try image.original.render()
        guard image.original.data == png, image.original.fileName(suggested: "原图.jpg") == "原图.png",
              image.thumbnail.width == fullSize.width, image.thumbnail.height == fullSize.height else {
            throw ClientError.invalid("Previewing an attachment lost the original image data or format")
        }
        print("Archived and project image preview, embedded decoding, and file limits passed")
    }

    private static func receiveFixtureArchive(_ archive: URL, base: URL) throws -> String {
        let process = Process()
        let output = Pipe()
        let input = try FileHandle(forReadingFrom: archive)
        defer { try? input.close() }
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", AttachmentTransfer.receiverScript, "mini-chat", base.path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ClientError.invalid("Fixture attachment receiver failed") }
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func verifyAttachmentTurn(_ client: RPCClient, cwd: String, input: [JSON],
                                             expected: String) async throws {
        let start = try await client.request("thread/start", [
            "cwd": .string(cwd), "approvalPolicy": AccessMode.readOnly.approvalPolicy,
            "sandbox": AccessMode.readOnly.sandbox
        ])
        guard let thread = start["thread"]["id"].string else { throw ClientError.invalid("Missing attachment thread") }
        let turn = try await client.request("turn/start", [
            "threadId": .string(thread), "approvalPolicy": AccessMode.readOnly.approvalPolicy,
            "sandboxPolicy": AccessMode.readOnly.turnPolicy(cwd: cwd), "input": .array(input)
        ])
        guard let turnID = turn["turn"]["id"].string else { throw ClientError.invalid("Missing attachment turn") }
        for await event in client.events {
            switch event {
            case .request(_, let method, _): throw ClientError.invalid("Unexpected attachment approval: \(method)")
            case .notification("turn/completed", let data) where data["turn"]["id"].string == turnID:
                guard data["turn"]["status"] == "completed" else {
                    throw ClientError.invalid(data["turn"]["error"]["message"].string ?? "Attachment turn failed")
                }
                let history = try await client.request("thread/turns/list", ["threadId": .string(thread), "itemsView": "full"])
                let items = (history["data"].array ?? []).flatMap { ($0["items"].array ?? []).compactMap(TimelineItem.init) }
                let expectedImages = input.filter { $0["type"] == "localImage" }.compactMap { $0["path"].string }
                    .map { ConversationImage(name: ($0 as NSString).lastPathComponent, source: .remote(path: $0)) }
                guard items.contains(where: { $0.kind == "agentMessage" && $0.text == expected }),
                      items.contains(where: { $0.kind == "userMessage" && $0.images == expectedImages }) else {
                    throw ClientError.invalid("Codex did not return the expected attachment history")
                }
                return
            default: break
            }
        }
        throw ClientError.invalid("Missing attachment completion event")
    }

    private static func expectSilentTurn(_ client: RPCClient, thread: String, mode: AccessMode,
                                         cwd: String, prompt: String) async throws {
        let response = try await client.request("turn/start", [
            "threadId": .string(thread), "approvalPolicy": mode.approvalPolicy,
            "sandboxPolicy": mode.turnPolicy(cwd: cwd),
            "input": [["type": "text", "text": .string(prompt), "text_elements": []]]
        ])
        guard let turnID = response["turn"]["id"].string else { throw ClientError.invalid("Missing test turn") }
        for await event in client.events {
            switch event {
            case .request(_, let method, _):
                throw ClientError.invalid("Unexpected approval in \(mode.rawValue): \(method)")
            case .notification("turn/completed", let data) where data["turn"]["id"].string == turnID:
                guard data["turn"]["status"] == "completed" else {
                    throw ClientError.invalid(data["turn"]["error"]["message"].string ?? "Test turn failed")
                }
                return
            default: break
            }
        }
        throw ClientError.invalid("Missing completion for \(mode.rawValue) test")
    }

    private static func exercisePermissionGrant(_ client: RPCClient, thread: String, cwd: String) async throws {
        let response = try await client.request("turn/start", [
            "threadId": .string(thread), "approvalPolicy": AccessMode.workspaceWrite.approvalPolicy,
            "sandboxPolicy": AccessMode.workspaceWrite.turnPolicy(cwd: cwd),
            "input": [["type": "text", "text": "Fixture request permission test", "text_elements": []]]
        ])
        guard let turnID = response["turn"]["id"].string else { throw ClientError.invalid("Missing permission test turn") }
        var requestID: JSON?
        var confirmed = false
        for await event in client.events {
            switch event {
            case .request(let id, let method, let params):
                guard method == "item/permissions/requestApproval",
                      let approval = Approval(id: id, method: method, payload: params),
                      let grant = approval.response(for: "acceptForSession"), grant["scope"] == "session" else {
                    throw ClientError.invalid("Unexpected permission request: \(method)")
                }
                requestID = id
                try await client.reply(id: id, result: grant)
            case .notification("serverRequest/resolved", let params) where requestID == params["requestId"]:
                confirmed = true
            case .notification("turn/completed", let params) where params["turn"]["id"].string == turnID:
                guard requestID != nil, confirmed, params["turn"]["status"] == "completed" else {
                    let history = try await client.request("thread/turns/list", ["threadId": .string(thread), "itemsView": "full"])
                    throw ClientError.invalid("Missing confirmed session grant. \(history.display.suffix(2200))")
                }
                return
            default: break
            }
        }
        throw ClientError.invalid("Missing permission-test completion")
    }

    private static func startTurn(_ client: RPCClient, cwd: String, prompt: String) async throws -> String {
        let start = try await client.request("thread/start", [
            "cwd": .string(cwd), "approvalPolicy": "never", "sandbox": "read-only"
        ])
        guard let thread = start["thread"]["id"].string else { throw ClientError.invalid("No thread ID") }
        let turn = try await client.request("turn/start", [
            "threadId": .string(thread), "approvalPolicy": "never",
            "sandboxPolicy": ["type": "readOnly", "networkAccess": false],
            "input": [["type": "text", "text": .string(prompt), "text_elements": []]]
        ])
        guard turn["turn"]["id"].string != nil else { throw ClientError.invalid("No turn ID") }
        return thread
    }

    private static func checkClientPresentation() throws {
        let project = "/Users/fixture/Project"
        let relative = URL(string: "./docs/%E6%8A%A5%E5%91%8A%20a.md#L12-L15").flatMap(ProjectFileLink.init)
        let file = URL(string: "file:///Users/fixture/Project/main.swift:21:3").flatMap(ProjectFileLink.init)
        let bare = URL(string: "README.md:7").flatMap(ProjectFileLink.init)
        let encoded = URL(string: "/Users/fixture/Project/name%3A4").flatMap(ProjectFileLink.init)
        guard relative?.line == 12, file?.path == project + "/main.swift", file?.line == 21,
              bare?.path == "README.md", bare?.line == 7, encoded?.path == project + "/name:4", encoded?.line == nil,
              try ProjectFileLink.scopedPath(relative?.path ?? "", in: project) == project + "/docs/报告 a.md",
              URL(string: "https://example.com/report.pdf").flatMap(ProjectFileLink.init) == nil,
              URL(string: "file://example.com/report.pdf").flatMap(ProjectFileLink.init) == nil,
              (try? ProjectFileLink.scopedPath("../ProjectOther/file.txt", in: project)) == nil else {
            throw ClientError.invalid("Project links lost their path, line number, or directory boundary")
        }
        let markdownLink = MarkdownDocument("[查看报告](./docs/report.md#L12)")
        guard case .paragraph(let content)? = markdownLink.blocks.first?.content,
              case .fileLink(let linkTitle, let destination)? = MarkdownDocument.inlineContent(content).first,
              String(linkTitle.characters) == "查看报告", ProjectFileLink(destination)?.line == 12 else {
            throw ClientError.invalid("Markdown project links must render as clickable file links")
        }
        var host = HostProfile()
        guard !host.isConfigured, host.address.isEmpty, host.user.isEmpty,
              host.codexPath.isEmpty, host.socketPath.isEmpty else {
            throw ClientError.invalid("An unconfigured installation must not contain a host profile")
        }
        host.address = "codex-mac.example"
        host.user = "developer"
        host.codexPath = "/opt/homebrew/bin/codex"
        host.socketPath = "/Users/developer/.codex/app-server-control/app-server-control.sock"
        let saved = try JSONEncoder().encode(host)
        let restored = try JSONDecoder().decode(HostProfile.self, from: saved)
        guard restored.isConfigured, restored == host else {
            throw ClientError.invalid("Saved connection settings did not round-trip")
        }
        let markdown = MarkdownDocument("""
        # 进展

        | 对话 | 状态 | 值 |
        | :--- | --- | ---: |
        | **甲** | 运行中 | 12 |
        | 乙 | 已完成 | |

        > 说明

        1. 第一项

        ~~~sh
        printf 'hello'
        ~~~
        """)
        guard markdown.blocks.count == 5,
              case .heading(1, _) = markdown.blocks[0].content,
              case .table(let table) = markdown.blocks[1].content,
              table.rows.count == 3, table.rows[2][2].characters.isEmpty,
              String(table.rows[1][0].characters) == "甲",
              table.columns[2].alignment == .right,
              markdown.blocks[2].quoteDepth == 1, markdown.blocks[3].marker == "1.",
              case .code("sh", "printf 'hello'") = markdown.blocks[4].content else {
            throw ClientError.invalid("Markdown table, quotation, list or code block rendering input differed")
        }
        let multiline = MarkdownDocument("""
        | 项目 | 详情 |
        | --- | --- |
        | 分行 | **第一行<BR ><br/>第三行**<br>第四行 |
        | 字面 | `<br>` / \\<br> |
        """)
        guard case .table(let multilineTable)? = multiline.blocks.first?.content,
              multilineTable.rows.count == 3,
              String(multilineTable.rows[1][1].characters) == "第一行\n\n第三行\n第四行",
              multilineTable.rows[1][1].runs.first?.inlinePresentationIntent?.contains(.stronglyEmphasized) == true,
              String(multilineTable.rows[2][1].characters) == "<br> / <br>" else {
            throw ClientError.invalid("Table line breaks or literal Markdown formatting were lost")
        }
        let images = MarkdownDocument("""
        前面 ![图表](<outputs/测试 a.png>) 后面

        [海报](sandbox:/fixture/outputs/poster.jpg)

        ![](https://example.com/figure.png)

        `![示例](literal.png)`
        """)
        guard images.blocks.count == 4,
              case .paragraph(let mixed) = images.blocks[0].content,
              case .paragraph(let poster) = images.blocks[1].content,
              case .paragraph(let web) = images.blocks[2].content,
              case .paragraph(let code) = images.blocks[3].content else {
            throw ClientError.invalid("Image Markdown did not preserve its paragraphs")
        }
        let inline = MarkdownDocument.inlineContent(mixed)
        guard inline.count == 3,
              case .text(let before) = inline[0], String(before.characters) == "前面 ",
              case .image(let relative) = inline[1], relative.source == .remote(path: "outputs/测试 a.png"),
              case .text(let after) = inline[2], String(after.characters) == " 后面",
              case .image(let localLink)? = MarkdownDocument.inlineContent(poster).first,
              localLink.source == .remote(path: "/fixture/outputs/poster.jpg"),
              case .image(let webImage)? = MarkdownDocument.inlineContent(web).first,
              webImage.source == .web(URL(string: "https://example.com/figure.png")!),
              webImage.name == "figure.png",
              case .text? = MarkdownDocument.inlineContent(code).first else {
            throw ClientError.invalid("Markdown did not distinguish preview images, links and code")
        }
        let generated = TimelineItem(["id": "generated", "type": "imageGeneration", "status": "completed",
                                      "savedPath": "/fixture/outputs/plot.png", "fileId": "fixture-image"])
        guard generated?.images == [ConversationImage(name: "plot.png", source: .remote(path: "/fixture/outputs/plot.png"))] else {
            throw ClientError.invalid("Generated image location was lost")
        }
        let user: JSON = ["id": "user-time", "type": "userMessage", "content": [],
                          "startedAtMs": 1_798_761_601_123, "completedAtMs": 1_798_761_602_000]
        let reply: JSON = ["id": "reply-time", "type": "agentMessage", "text": "Fixture"]
        let turn: JSON = ["startedAt": 1_798_761_600, "completedAt": 1_798_761_605]
        let exact = TimelineTimestamp(date: Date(timeIntervalSince1970: 1_798_761_601.123))
        let approximate = TimelineTimestamp(date: Date(timeIntervalSince1970: 1_798_761_605), approximate: true)
        let event: JSON = ["item": reply, "completedAtMs": 1_798_761_604_500]
        guard TimelineItem.history(user, turn: turn)?.timestamp == exact,
              TimelineItem.history(reply, turn: turn)?.timestamp == approximate,
              TimelineItem.history(reply, turn: [:])?.timestamp == nil,
              TimelineItem.notification(event, completed: true)?.timestamp?.date
                  == Date(timeIntervalSince1970: 1_798_761_604.5),
              TimelineTimestamp.preferred(approximate, fallback: exact) == exact else {
            throw ClientError.invalid("Message timestamps lost item precision or used the wrong turn fallback")
        }
        let usage = ContextUsage(["last": ["totalTokens": 5_000], "modelContextWindow": 20_000])
        var quota = AccountQuota.fromSnapshot(["rateLimitsByLimitId": ["codex": [
            "primary": ["usedPercent": 20, "windowDurationMins": 300, "resetsAt": 1800000000],
            "secondary": ["usedPercent": 60]
        ]]])
        quota.merge(["limitId": "codex", "primary": ["usedPercent": 25]])
        quota.merge(["limitId": "other", "primary": ["usedPercent": 100]])
        let title = ThreadSummary(["id": "fixture", "preview": "首条消息\n用于标题", "name": "手动标题",
                                   "model": "fixture-model", "reasoningEffort": "high"])
        guard usage?.remaining == 15_000, usage?.remainingPercent == 75,
              quota.primary?.remainingPercent == 75, quota.secondary?.remainingPercent == 40,
              quota.primary?.durationMinutes == 300, quota.primary?.resetTime != nil, title?.title == "手动标题" else {
            throw ClientError.invalid("Context usage, rolling quota or title differed")
        }
        guard title?.configuredModel == "fixture-model", title?.configuredEffort == "high" else {
            throw ClientError.invalid("Configured model and effort were not read from the thread")
        }
        let mapped = ProjectFolderMapping(localRoot: URL(fileURLWithPath: "/Volumes/Example/Projects"), remoteRoot: "/Users/fixture/Projects")
        let inside = URL(fileURLWithPath: "/Volumes/Example/Projects/同济 Study")
        let sibling = URL(fileURLWithPath: "/Volumes/Example/ProjectsOther")
        guard mapped?.remotePath(for: inside) == "/Users/fixture/Projects/同济 Study",
              mapped?.remotePath(for: sibling) == nil,
              mapped?.localFolder(for: "/Users/fixture/ProjectsOther") == nil,
              mapped?.localFolder(for: "/Users/fixture/Projects/同济 Study")?.path == inside.path else {
            throw ClientError.invalid("Mounted folder did not map to the expected remote directory")
        }
        var expansion = ProjectExpansion()
        expansion.set("/kept-open", expanded: true)
        expansion.follow("/one")
        expansion.follow("/two")
        guard expansion.contains("/kept-open"), expansion.contains("/two"), !expansion.contains("/one"),
              ProjectConversations.project(for: "/two/.", in: ["/kept-open", "/two"]) == "/two",
              ProjectConversations.project(for: "/two-more", in: ["/two"]) == nil else {
            throw ClientError.invalid("Project focus, manual expansion or folder boundaries differed")
        }
        print("Markdown, image references, message timestamps, quota, and title priority passed")
    }

    private static func checkConversationProgress() throws {
        let read: JSON = ["id": "read", "type": "commandExecution", "command": "cat README.md",
                          "commandActions": [["type": "read", "name": "README.md"]],
                          "aggregatedOutput": "\u{1B}[32m已读取文档\u{1B}[0m\n"]
        let reply: JSON = ["id": "reply", "type": "agentMessage", "text": "## 结果\n\n**已通过 18 项测试**\n细节"]
        let items = [
            TimelineItem.notification(["turnId": "current", "item": read], completed: false),
            TimelineItem.history(reply, turn: ["id": "current"]),
            TimelineItem(id: "next-user", kind: "userMessage", title: "你", text: "下一条消息")
        ].compactMap { $0 }
        guard ConversationProgress.latest(in: items, activeTurn: "current", liveItemID: "read")
                == "读取 README.md · 已读取文档",
              ConversationProgress.latest(in: items, activeTurn: "next", liveItemID: "read") == nil,
              ConversationProgress.latest(in: items, activeTurn: nil, liveItemID: "read") == "已通过 18 项测试" else {
            throw ClientError.invalid("Collapsed panel progress used the wrong turn, item, or text")
        }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let completed = now.addingTimeInterval(-12 * 60)
        let lastActivity = now.addingTimeInterval(-2 * 60 * 60)
        guard ConversationProgress.idleLabel(at: now, completedAt: completed, lastActivity: lastActivity) == "空闲 12 分钟",
              ConversationProgress.idleLabel(at: now.addingTimeInterval(60), completedAt: completed, lastActivity: nil)
                == "空闲 13 分钟",
              ConversationProgress.idleLabel(at: now, completedAt: nil, lastActivity: lastActivity) == "上次活动 2 小时前",
              ConversationProgress.idleLabel(at: now, completedAt: nil, lastActivity: nil) == "空闲" else {
            throw ClientError.invalid("Collapsed panel idle time or last-activity fallback was incorrect")
        }
        print("Collapsed panel live progress, idle timing, and last-activity fallback passed")
    }

    private static func checkTimelineActivityGrouping() throws {
        let searches = (1...11).compactMap { number in
            TimelineItem.notification([
                "turnId": "first", "item": [
                    "id": .string("search-\(number)"), "type": "dynamicToolCall", "namespace": "search_service",
                    "tool": "web_run", "status": "completed", "arguments": ["query": "fixture query"],
                    "contentItems": [["type": "inputText", "text": "fixture result"]]
                ]
            ], completed: true)
        }
        let reply = TimelineItem(id: "reply", kind: "agentMessage", title: "Codex", text: "Fixture reply")
        let command = TimelineItem.history(["id": "command", "type": "commandExecution",
                                           "command": "pwd", "status": "inProgress"], turn: ["id": "second"])!
        let failing = TimelineItem.history(["id": "failure", "type": "mcpToolCall", "tool": "fixture",
                                           "status": "failed", "error": ["message": "Fixture error"]],
                                          turn: ["id": "second"])!
        let next = TimelineItem.history(["id": "next", "type": "webSearch", "query": "another query"],
                                       turn: ["id": "third", "status": "completed"])!
        let entries = ConversationTimelineEntry.grouping(searches + [reply, command, failing, next])
        guard entries.map(\.id) == ["search-1", "reply", "command", "next"],
              case .activity(let searchGroup) = entries[0], searchGroup.title == "搜索 11 次",
              searchGroup.completed, Array(searchGroup.items) == searches,
              searchGroup.items.first?.text.contains("fixture query") == true,
              searchGroup.items.first?.text.contains("fixture result") == true,
              case .item(let message) = entries[1], message == reply,
              case .activity(let mixedGroup) = entries[2], mixedGroup.title == "执行记录 2 项",
              mixedGroup.running == 1, mixedGroup.failed == 1, !mixedGroup.completed,
              mixedGroup.items.last?.text.contains("Fixture error") == true,
              case .item(let separateSearch) = entries[3], separateSearch.status == "completed",
              ConversationTimelineEntry.grouping(Array(searches.dropLast())).first?.id == searchGroup.id else {
            throw ClientError.invalid("Timeline grouped across a reply or turn, lost records, or summarized statuses incorrectly")
        }
        print("Timeline search groups, turn boundaries, stable identity, tool details, and failure counts passed")
    }

    private static func checkHostMetrics() throws {
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let sample = HostMetrics(output: """
            cpu_load=12 1.75 1.38 1.27
            logical_cpus=12
            memory_pressure=2
            disk_available_kib=2048
            """, sampledAt: timestamp)
        guard sample?.cpuPercent == 88, sample?.load?.oneMinute == 1.75,
              sample?.load?.fiveMinutes == 1.38, sample?.load?.fifteenMinutes == 1.27,
              sample?.logicalCPUs == 12, sample?.memoryPressure == .warning,
              sample?.availableDiskBytes == 2_097_152, sample?.sampledAt == timestamp,
              sample?.hasHighLoad == true else {
            throw ClientError.invalid("Host sample lost CPU, load, memory, disk, or timestamp")
        }
        let partial = HostMetrics(output: "cpu_load=101 inf 1 2\nmemory_pressure=4\ndisk_available_kib=999999999999999999")
        guard partial?.memoryPressure == .critical, partial?.cpuPercent == nil, partial?.load == nil,
              partial?.availableDiskBytes == nil, HostMetrics(output: "logical_cpus=0\nmemory_pressure=9") == nil,
              HostMetrics(output: "cpu_load=95 16 14 2\nlogical_cpus=12")?.hasHighLoad == true,
              HostMetrics(output: "cpu_load=95 16 7 2\nlogical_cpus=12")?.hasHighLoad == false else {
            throw ClientError.invalid("Malformed or partial samples or sustained host load were treated incorrectly")
        }
        print("Remote host metric parsing, partial availability, and load thresholds passed")
    }

    private static func checkPolicy() throws {
        let requested: JSON = ["network": ["enabled": true]]
        let permission = Approval(id: "r", method: "item/permissions/requestApproval",
            payload: ["threadId": "t", "permissions": requested])
        let command = Approval(id: 1, method: "item/commandExecution/requestApproval",
            payload: ["threadId": "t", "availableDecisions": ["cancel"]])
        let session = ["decision": JSON.string("acceptForSession")] as JSON
        let legacyCommand = Approval(id: 2, method: "item/commandExecution/requestApproval", payload: ["threadId": "t"])
        let file = Approval(id: 3, method: "item/fileChange/requestApproval", payload: ["threadId": "t"])
        let checkpoint = Approval(id: 4, method: "item/commandExecution/requestApproval",
                                  payload: ["threadId": "t", "kind": "humanCommand"])
        let workspace = AccessMode.workspaceWrite.turnPolicy(cwd: "/project")
        guard permission?.response(for: "accept") == ["permissions": requested, "scope": "turn"],
              permission?.response(for: "decline") == ["permissions": [:], "scope": "turn"],
              permission?.response(for: "acceptForSession") == ["permissions": requested, "scope": "session"],
              command?.choices == ["cancel"], command?.response(for: "acceptForSession") == nil,
              legacyCommand?.response(for: "acceptForSession") == session,
              file?.response(for: "acceptForSession") == session,
              checkpoint?.response(for: "acceptForSession") == nil,
              AccessMode.fullAccess.approvalPolicy == "never", AccessMode.fullAccess.sandbox == "danger-full-access",
              AccessMode.fullAccess.turnPolicy(cwd: "") == ["type": "dangerFullAccess"],
              AccessMode.readOnly.turnPolicy(cwd: "") == ["type": "readOnly", "networkAccess": false],
              workspace["writableRoots"] == ["/project"], workspace["networkAccess"] == false,
              workspace["excludeTmpdirEnvVar"] == true, workspace["excludeSlashTmp"] == true else {
            throw ClientError.invalid("Approval or sandbox scope differed from the expected policy")
        }
        print("Approval scopes, allowed decisions and all sandbox modes passed")
    }

    private static func checkConversationLayout() throws {
        var layout = ConversationLayout()
        layout.open("first")
        let original = layout.panes.first?.id
        layout.open("first", inSplit: true)
        let second = layout.focusedPaneID
        guard layout.panes.count == 2, let original, let second, second != original,
              layout.focusedThreadID == nil, layout.openThreadIDs == ["first"] else {
            throw ClientError.invalid("Opening a visible thread in split did not create a visible placeholder")
        }
        layout.open("existing")
        guard layout.pane(for: "existing")?.id == second, layout.focusedThreadID == "existing" else {
            throw ClientError.invalid("Sidebar selection did not fill the empty pane")
        }
        layout.open("existing")
        guard layout.panes.count == 2 else { throw ClientError.invalid("Selection duplicated a thread") }
        layout.close(second)
        layout.open("new-chat", inSplit: true)
        let newSlot = layout.focusedPaneID
        layout.open("another-existing")
        guard let newSlot, layout.pane(for: "another-existing")?.id == newSlot,
              layout.openThreadIDs == ["first", "another-existing"], layout.pane(for: "first")?.id == original else {
            throw ClientError.invalid("Sidebar selection after a new split chat did not replace the focused pane in place")
        }
        layout.open("third", inSplit: true)
        layout.open("fourth", inSplit: true)
        layout.open("fifth", inSplit: true)
        guard layout.openThreadIDs == ["first", "another-existing", "third", "fourth"],
              !layout.canOpenSplit else { throw ClientError.invalid("Split pane capacity was not preserved") }
        layout.open("first")
        guard layout.focusedPaneID == original else { throw ClientError.invalid("Open thread did not receive focus") }
        layout.close(original)
        guard layout.focusedPaneID == newSlot else { throw ClientError.invalid("Closing the focused pane lost focus") }
        var empty = ConversationLayout()
        empty.open("new-first", inSplit: true)
        guard empty.panes.count == 2, empty.focusedThreadID == nil else {
            throw ClientError.invalid("Starting a split from an empty workspace did not leave a selection slot")
        }
        empty.open("existing")
        guard empty.openThreadIDs == ["new-first", "existing"] else {
            throw ClientError.invalid("Sidebar selection discarded the new split chat")
        }
        print("Existing and new split actions, sidebar replacement, pane identity and capacity passed")

        layout.open("fourth", inSplit: true)
        layout.resize(.top, to: 0.68)
        layout.resize(.bottom, to: 0.32)
        layout.resize(.rows, to: 0.62)
        layout.resize(.rows, to: .nan)
        let data = try JSONEncoder().encode(layout.snapshot)
        var restored = ConversationLayout(snapshot: try JSONDecoder().decode(ConversationLayout.Snapshot.self, from: data))
        guard restored.panes.map(\.threadID) == ["another-existing", "third", "fourth", nil],
              restored.focusedPaneID == restored.panes.last?.id,
              restored.fraction(for: .top) == 0.68, restored.fraction(for: .bottom) == 0.32,
              restored.fraction(for: .rows) == 0.62 else {
            throw ClientError.invalid("Saved layout lost pane order, empty focus, or divider sizes")
        }
        restored.open("older-thread")
        restored.focus(restored.panes[1].id)
        let focusedData = try JSONEncoder().encode(restored.snapshot)
        let focused = ConversationLayout(snapshot: try JSONDecoder().decode(ConversationLayout.Snapshot.self, from: focusedData))
        guard focused.focusedThreadID == "third", focused.openThreadIDs == ["another-existing", "third", "fourth", "older-thread"],
              Set(focused.panes.map(\.id)).count == 4 else {
            throw ClientError.invalid("Restored panes lost focus or reused an occupied identity")
        }
        for pane in restored.panes { restored.close(pane.id) }
        let closed = try JSONEncoder().encode(restored.snapshot)
        let blank = ConversationLayout(snapshot: try JSONDecoder().decode(ConversationLayout.Snapshot.self, from: closed))
        guard blank.panes.isEmpty, blank.focusedPaneID == nil else {
            throw ClientError.invalid("Explicitly closed panes reopened from an empty snapshot")
        }
        var dragged = focused
        let target = dragged.panes[0].id
        dragged.place("third", in: target)
        guard dragged.openThreadIDs == ["third", "another-existing", "fourth", "older-thread"],
              dragged.focusedThreadID == "third" else {
            throw ClientError.invalid("Dropping an open conversation did not swap panes and retain focus")
        }
        dragged.place("outside", in: dragged.panes[2].id)
        guard dragged.openThreadIDs == ["third", "another-existing", "outside", "older-thread"],
              dragged.focusedThreadID == "outside" else {
            throw ClientError.invalid("Dropping a conversation did not replace the target pane")
        }
        print("Saved pane order, drag placement, populated and empty focus, divider sizes, and empty layout passed")
    }
}
