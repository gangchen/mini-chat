# Mini Chat for iPhone

Mini Chat 在 iPhone 上以会话列表和单会话页面呈现 Mac mini 上的 Codex。可以搜索已加载的会话、回看历史、查看实时输出、发送文字和照片、选择模型和推理强度、停止任务和处理审批。对话支持时间戳、可横滑的 Markdown 表格，以及项目内图片和文件链接。首页可查看账户剩余额度和重置时间。

iPhone 通过 SSH 直接连接现有的 Codex App Server。切回前台时会连接 Mac mini 并同步打开的会话。Codex 继续在远端执行。首次打开会话时，手机端发起的新任务默认使用只读权限。

## 安装到 iPhone 17 Pro Max

1. 在带有 iOS SDK 和 Swift 6.4 工具链的 Xcode 中打开 `iOS/MiniChatPhone.xcodeproj`。将 `iOS` 目录和上一级 Swift 包一起保留，等待 Xcode 下载依赖。
2. 在 `MiniChatPhone → Signing & Capabilities` 勾选自动签名，选择你的 Team。如果 Xcode 提示 Bundle Identifier 不可用，把 `iOS/Phone.xcconfig` 中的 `PRODUCT_BUNDLE_IDENTIFIER` 改成你的唯一标识。
3. 将 iPhone 接入 Mac，按提示信任电脑。若系统提示启用开发者模式，在 iPhone 的「设置 → 隐私与安全性 → 开发者模式」开启并重启确认。
4. 在 Xcode 选择 `MiniChatPhone` scheme 和这台 iPhone，按 **Run** 安装并启动。该工程的最低部署目标是 iOS 17。

## 连接现有 Mac mini

1. 确认 iPhone 能通过同一局域网或已有的 Tailscale 网络访问 Mac mini。在 Mac mini 的「系统设置 → 通用 → 共享」确认 SSH 用户已获准使用「远程登录」。
2. 在 Mac mini 的 Codex 用户账户下获取用户名、服务路径和 SSH 主机指纹。已有 App Server 时直接使用它的 socket。如果默认 socket 尚未启动，运行 `codex app-server daemon start`。

   ```sh
   id -un
   printf '%s\n' "${CODEX_HOME:-$HOME/.codex}/app-server-control/app-server-control.sock"
   ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
   ```

3. 在 iPhone 打开「连接设置」，填写 SSH 地址、端口、用户名、socket 绝对路径和 `SHA256:…` 主机指纹。连接局域网时，按系统提示允许本地网络访问。
4. 点「复制公钥」，将完整公钥另起一行加入 **Mac mini 上同一 SSH 用户** 的 `~/.ssh/authorized_keys`。已有授权行继续保留。首次创建时，`~/.ssh` 使用权限 `700`，文件使用 `600`。私钥留在 iPhone 的钥匙串里。
5. 在 iPhone 点「保存并连接」。会话列表来自 Mac mini，可回到手机上一次打开的会话。执行中的任务可以停止，编辑中的文字和照片会保留在当前 App 进程的草稿里。

项目文件链接支持查看项目内不超过 8 MB 的普通文件。文字文件可预览，其他文件可从分享菜单打开。

## 开发验证

```sh
swift test --package-path iOS --disable-xctest
python3 Tools/smoke.py iOS/Tests/run-ssh-smoke.py
```

第二条命令在 macOS 上启动临时 SSH 服务和 Codex App Server，使用模拟模型测试主机指纹校验、设备公钥授权、会话读取及含图片消息的流式回复。若 Codex 未在 `PATH` 中，使用 `MINI_CHAT_CODEX_BINARY` 指定其可执行文件。

在仅安装 Command Line Tools 的 Mac 上，如果测试构建找不到 `TestingMacros`，将 `-Xswiftc -plugin-path -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing"` 加到第一条命令。
