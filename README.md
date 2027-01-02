# Mini Chat

Mini Chat 是一个 macOS 客户端，通过 SSH 连接另一台 Mac 上的 Codex App Server。对话和任务在远端运行，本机可以分屏查看进度、发送附件和处理审批。

## 连接 Mac mini

1. 在 Mac mini 的「系统设置 → 通用 → 共享」打开「远程登录」，并安装、登录 Codex CLI。
2. 从客户端所在的 Mac 先测试 SSH 登录，核对并信任 Mac mini 的主机指纹。Mini Chat 使用已有的 SSH 密钥或代理。
3. 打开 Mini Chat，点「设置连接」，填入主机地址、SSH 用户和端口。使用指定密钥时，填写客户端上该密钥的路径。
4. 在 Mac mini 上用 `command -v codex` 查找 Codex 的绝对路径。默认的 App Server socket 位于远端用户的 `~/.codex/app-server-control/app-server-control.sock`，在 Mini Chat 中填写展开后的绝对路径。已有服务时点「连接」，需要启动服务时点「启动远端服务」。

从构建 14 升级时，已保存的连接配置会继续使用。之前使用内置地址的安装需要填写一次连接设置。已保存的对话布局按主机和 socket 匹配。

## 使用

- 在侧栏展开项目，右键对话选择「在分屏中打开」，最多可同时查看四条对话。拖动分隔线调整尺寸，重开应用时会恢复布局。
- 三、四分屏时，当前面板展开输入框，其他面板显示任务状态。点击标题或正文切换面板，点底部状态栏可以直接续写草稿或查看审批。悬停标题可查看完整工作目录。
- 顶部工具栏可切换连接、刷新会话、查看剩余额度和搜索已加载的对话。滚动条会自动隐藏，鼠标移到分隔线上时会显示拖拽把手。
- 点「新对话」或按 Command-N 会创建项目外对话，记录保存在侧栏「对话」。每条新对话在 Mac mini 的 `~/Library/Application Support/Mini Chat/Standalone Chats/` 下有独立工作目录，关闭或归档对话后目录仍会保留。在项目里工作时，右键项目选「在此项目新建对话」。
- 闲置连接会自动检查并在掉线后重连。历史短暂读取失败时会先重试，持续失败可在对应分屏重新同步。
- 输入框按 Return 发送，Shift+Return 换行。运行中发送的新消息会排队，也可以撤回或立即插话。
- 可以粘贴图片、拖入文件或通过回形针添加附件。对话里的图片可点击放大，右键可复制图片或保存原图。
- 点击对话里的项目文件链接可预览或保存文件。源代码链接带行号时会定位到对应行。
- 模型、推理强度、权限和剩余上下文空间按分屏显示。点击顶部的剩余额度可查看账户限额与重置时间。
- 新对话默认只读。需要写入项目时可切换到「工作区写入」，「完全权限」使用远端 Codex 账户的文件和网络权限。

## 构建与打包

需要 macOS 14 或更新版本，以及 Swift 6.2 或更新版本。当前安装包在 Apple 芯片 Mac 上构建并验证。依赖版本固定在 `Package.resolved`。

```sh
swift build -c release --product MiniChat
bash Tools/package.sh
```

脚本把 ZIP 写到 `dist/`，包含应用、源码和第三方许可。应用使用临时签名。可下载已构建的版本。 [GitHub Releases](https://github.com/gangchen/mini-chat/releases)

## 验证

```sh
swift build --product ProtocolProbe
.build/debug/ProtocolProbe --check-client
.build/debug/ProtocolProbe --check-policy
.build/debug/ProtocolProbe --check-layout
python3 Tools/smoke.py .build/debug/ProtocolProbe
```

协议测试会启动隔离的 Codex App Server，并用本机模拟模型。构建 15 已使用 Codex CLI 0.177.3 验证。Codex CLI 可从 `PATH` 查找，也可通过 `MINI_CHAT_CODEX_BINARY` 指定。

第三方依赖的许可证和声明见 [ThirdParty](ThirdParty)。
