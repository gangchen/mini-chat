import CryptoKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MiniChatMobile
import MiniChatCore

struct MobileTests {
    @Test
    func testHistoryRetainsStreamingUpdateAndOlderPages() {
        let partial = TimelineItem(id: "a", kind: "agentMessage", title: "Codex", text: "开始")
        let streamed = TimelineItem(id: "a", kind: "agentMessage", title: "Codex", text: "开始工作")
        let old = TimelineItem(id: "z", kind: "agentMessage", title: "Codex", text: "之前的回复")
        let next = TimelineItem(id: "b", kind: "userMessage", title: "你", text: "下一条")
        let merged = MobileWorkspace.merge(stored: [partial, next], existing: [old, streamed], older: false)
        #expect(merged == [old, streamed, next])
        #expect(MobileWorkspace.merge(stored: [old, partial], existing: [streamed, next], older: true)
                == [old, streamed, next])
    }

    @Test func testSSHProfileRequiresAPinnedHost() {
        var host = MobileHost()
        host.address = "mac-mini.local"
        host.user = "fixture"
        host.socketPath = "/Users/fixture/socket's name"
        #expect(!host.isConfigured)
        host.fingerprint = "SHA256:" + String(repeating: "A", count: 43)
        #expect(host.isConfigured)
        #expect(host.socketCommand == "exec /usr/bin/nc -U '/Users/fixture/socket'\\''s name'")
        host.socketPath += "\n"
        #expect(!host.isConfigured)
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MINI_CHAT_SSH_SMOKE_STATE"] != nil),
          .timeLimit(.minutes(1)))
    func pinnedSSHStreamsACodexTurn() async throws {
        let env = ProcessInfo.processInfo.environment
        let fixture = URL(fileURLWithPath: try #require(env["MINI_CHAT_SSH_SMOKE_STATE"]))
        let identity = try PhoneIdentity(rawRepresentation: Curve25519.Signing.PrivateKey().rawRepresentation)
        try (identity.publicKey + "\n").write(to: fixture.appendingPathComponent("authorized_keys"),
                                             atomically: true, encoding: .utf8)

        var host = MobileHost()
        host.address = "127.0.0.1"
        host.port = try #require(Int(env["MINI_CHAT_SSH_SMOKE_PORT"] ?? ""))
        host.user = NSUserName()
        host.socketPath = try #require(env["MINI_CHAT_SSH_SMOKE_SOCKET"])
        host.fingerprint = "SHA256:" + String(repeating: "A", count: 43)
        do {
            let peer = try await MobileSSHConnection.open(host: host, identity: identity)
            peer.close()
            Issue.record("Accepted an incorrect SSH host fingerprint")
        } catch {
            #expect(error.localizedDescription.contains("指纹不匹配"))
        }

        host.fingerprint = try #require(env["MINI_CHAT_SSH_SMOKE_PIN"])
        let stranger = try PhoneIdentity(rawRepresentation: Curve25519.Signing.PrivateKey().rawRepresentation)
        await #expect(throws: (any Error).self) {
            let peer = try await MobileSSHConnection.open(host: host, identity: stranger)
            peer.close()
        }

        let suite = "MiniChatPhone.test." + UUID().uuidString
        let settings = try #require(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let workspace = MobileWorkspace(defaults: settings, loadIdentity: { identity })
        defer { workspace.disconnect() }
        workspace.configure(host)
        try await eventually { workspace.connected && !workspace.listing }
        let created = await workspace.newChat(in: fixture.path)
        let thread = try #require(created)
        let sourcePath = fixture.appendingPathComponent("fixture-image.png")
        let source = try #require(CGImageSourceCreateWithURL(sourcePath as CFURL, nil))
        let bitmap = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let jpeg = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, bitmap, nil)
        try #require(CGImageDestinationFinalize(destination))
        workspace.updateDraft(thread, "Mini Chat iOS SSH smoke test")
        workspace.updatePhoto(thread, jpeg as Data)
        try Data().write(to: fixture.appendingPathComponent("release"))
        await workspace.send(thread)

        let reply = "Image-only attachment reached Codex"
        try await eventually {
            workspace.conversations[thread]?.activity == nil &&
            workspace.conversations[thread]?.items.contains(where: { $0.text == reply }) == true
        }
        workspace.disconnect()

        let recovered = MobileWorkspace(defaults: settings, loadIdentity: { identity })
        defer { recovered.disconnect() }
        #expect(recovered.selectedID == thread)
        recovered.setForeground(true)
        try await eventually {
            recovered.threads.contains { $0.id == thread } &&
            recovered.conversations[thread]?.items.contains(where: { $0.text == reply }) == true
        }
        let projectImage = try await recovered.projectData(sourcePath.lastPathComponent, thread: thread)
        #expect(projectImage == (try Data(contentsOf: sourcePath)))
    }

    @MainActor
    private func eventually(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(7)
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(ready())
    }
}
