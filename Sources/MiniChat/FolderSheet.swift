import AppKit
import MiniChatCore
import SwiftUI

@MainActor
private final class FolderState: ObservableObject {
    @Published var path = ""
    @Published var field = ""
    @Published var entries: [String] = []
    @Published var loading = false
    @Published var validDirectory = false
    @Published var error: String?
    @Published var creating = false
    @Published var name = ""
    @Published var linkedMount: ProjectFolderMapping?
    @Published var browseID = UUID()
}

@MainActor
struct FolderSheet: View {
    let initialPath: String
    let mapping: ProjectFolderMapping?
    let read: (String) async throws -> [String]
    let makeDirectory: (String) async throws -> Void
    let saveMapping: (ProjectFolderMapping) -> Void
    let onChoose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = FolderState()

    private var mountedMapping: ProjectFolderMapping? { browser.linkedMount ?? mapping }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("选择 Mac mini 上的项目").font(.headline)
            HStack {
                Button { browse((browser.path as NSString).deletingLastPathComponent) } label: {
                    Label("上一级", systemImage: "arrow.up")
                }
                .disabled(browser.path == "/" || browser.loading)
                TextField("远端绝对路径", text: $browser.field)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { navigateToField() }
                Button("前往") { navigateToField() }
            }
            if let error = browser.error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            if browser.loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(browser.entries, id: \.self) { folder in
                    Button { browse((browser.path as NSString).appendingPathComponent(folder)) } label: {
                        Label(folder, systemImage: "folder").frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                }
            }
            HStack {
                Button { browser.name = ""; browser.creating = true } label: {
                    Label("新建文件夹", systemImage: "folder.badge.plus")
                }.disabled(browser.loading || !browser.validDirectory)
                Menu("系统选择器") {
                    Button("用系统选取项目…", action: chooseMountedProject).disabled(mountedMapping == nil)
                    Button(mountedMapping == nil ? "关联 Finder 已挂载目录…" : "更换挂载目录关联…", action: linkMountedRoot)
                        .disabled(!browser.validDirectory)
                }.disabled(browser.loading)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("选择此目录") { onChoose(browser.path) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(browser.loading || !browser.validDirectory)
            }
        }
        .padding(16)
        .frame(width: 660, height: 460)
        .alert("新建文件夹", isPresented: $browser.creating) {
            TextField("文件夹名称", text: $browser.name)
            Button("取消", role: .cancel) {}
            Button("新建", action: createFolder)
        } message: {
            Text(browser.path)
        }
        .task { if browser.path.isEmpty { browse(initialPath) } }
        .task(id: browser.browseID) {
            let path = browser.path
            guard !path.isEmpty else { return }
            browser.loading = true
            do {
                let entries = try await read(path)
                guard !Task.isCancelled, browser.path == path else { return }
                browser.entries = entries
                browser.validDirectory = true
                browser.loading = false
            } catch {
                guard !Task.isCancelled, browser.path == path else { return }
                browser.error = error.localizedDescription
                browser.loading = false
            }
        }
    }

    private func navigateToField() {
        let entered = browser.field.trimmingCharacters(in: .whitespacesAndNewlines)
        guard entered.hasPrefix("/") else { browser.error = "请输入远端的绝对路径。"; return }
        browse(entered)
    }

    private func browse(_ path: String) {
        let target = path.isEmpty ? "/" : path
        browser.field = target
        browser.validDirectory = false
        browser.path = target
        browser.error = nil
        browser.browseID = UUID()
    }

    private func createFolder() {
        let name = browser.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else {
            browser.error = "请输入有效的文件夹名称。"
            return
        }
        let parent = browser.path
        let path = (parent as NSString).appendingPathComponent(name)
        browser.loading = true
        browser.error = nil
        Task {
            do {
                try await makeDirectory(path)
                if browser.path == parent { browse(path) }
            } catch {
                if browser.path == parent { browser.error = error.localizedDescription }
            }
            if browser.path == parent { browser.loading = false }
        }
    }

    private func linkMountedRoot() {
        let remoteRoot = browser.path
        let panel = folderPanel(title: "关联已挂载目录", prompt: "关联", canCreate: false)
        panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        panel.message = "在 Finder 中挂载 Mac mini 的共享后，选择与 \(remoteRoot) 对应的目录。"
        panel.begin { response in
            guard response == .OK, let folder = panel.url else { return }
            guard isMountedNetworkFolder(folder),
                  let link = ProjectFolderMapping(localRoot: folder, remoteRoot: remoteRoot) else {
                browser.error = "请选择已挂载的网络共享目录。"
                return
            }
            browser.linkedMount = link
            saveMapping(link)
            browser.error = nil
        }
    }

    private func chooseMountedProject() {
        guard let mapping = mountedMapping, isMountedNetworkFolder(mapping.localRoot) else {
            browser.error = "请先在 Finder 中挂载已关联的 Mac mini 共享目录。"
            return
        }
        let panel = folderPanel(title: "选择 Mac mini 项目", prompt: "选择", canCreate: true)
        panel.directoryURL = mapping.localFolder(for: browser.path) ?? mapping.localRoot
        panel.begin { response in
            guard response == .OK, let folder = panel.url else { return }
            guard let path = mapping.remotePath(for: folder) else {
                browser.error = "请选择已关联共享目录下的文件夹。"
                return
            }
            browser.loading = true
            browser.error = nil
            Task {
                defer { browser.loading = false }
                do {
                    _ = try await read(path)
                    onChoose(path)
                } catch {
                    browser.error = error.localizedDescription
                }
            }
        }
    }

    private func folderPanel(title: String, prompt: String, canCreate: Bool) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = canCreate
        panel.allowsMultipleSelection = false
        return panel
    }

    private func isMountedNetworkFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false
    }
}
