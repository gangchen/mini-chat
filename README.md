# Mini Chat

Mini Chat 是一个 macOS 客户端，通过 SSH 连接另一台 Mac 上的 Codex App Server。对话和任务在远端运行，本机可以分屏查看进度、发送附件和处理审批。

另有 iPhone 客户端，可通过 SSH 打开同一台 Mac 上的 Codex 会话。见 [iOS 安装与连接说明](iOS/README.md)。

## 连接 Mac mini

1. 在 Mac mini 的「系统设置 → 通用 → 共享」打开「远程登录」，并安装、登录 Codex CLI。
2. 从客户端所在的 Mac 先测试 SSH 登录，核对并信任 Mac mini 的主机指纹。Mini Chat 使用已有的 SSH 密钥或代理。
3. 打开 Mini Chat，点「设置连接」，填入主机地址、SSH 用户和端口。使用指定密钥时，填写客户端上该密钥的路径。
4. 在 Mac mini 上用 `command -v codex` 查找 Codex 的绝对路径。默认的 App Server socket 位于远端用户的 `~/.codex/app-server-control/app-server-control.sock`，在 Mini Chat 中填写展开后的绝对路径。已有服务时点「连接」，需要启动服务时点「启动远端服务」。

从构建 14 升级时，已保存的连接配置会继续使用。之前使用内置地址的安装需要填写一次连接设置。已保存的对话布局按主机和 socket 匹配。

## 使用

- 从侧栏拖动会话到分屏，可替换指定面板。拖到工具栏的分屏菜单可添加面板。已打开的两个会话互相拖放时会交换位置。最多同时显示四个面板。按住 Option 点击侧栏会话可以直接分屏。
- 从分屏菜单切换网格或主从布局。主从布局会把当前会话放在左侧，其余会话在右侧显示状态。双击面板标题或按 Command-Shift-F 放大当前面板，按 Esc 恢复。Command-1 到 Command-4 跳到对应分屏，Control-Tab 循环切换。
- 工具栏和 macOS 菜单栏的任务入口可以查看运行中、待审批、待回答、失败和完成未读的会话，包括未显示在分屏中的任务。点击待处理项可打开对应会话。四个面板已满时，可用「返回原分屏」恢复查看任务前的布局。在任务中心开启「系统通知」后，其他面板的审批、问题和完成事件可发送系统提醒。
- 按 Command-K 搜索会话、已记录的成果、项目和常用操作。连接时可以按标题搜索远端已保存的对话。工具栏中也可按标题和目录筛选已加载的对话。
- 输入框按 Return 发送，Shift-Return 换行。忙碌会话的后续消息默认排队，可以立即插话，也可以右键编辑待发消息或拖动调整顺序。macOS 客户端会在本机保存草稿、附件、队列和阅读位置。发送状态不确定时，先核对历史再决定是否重试。
- 从检查器的「成果」页查看当前会话或所有已记录的成果。可以使用 Quick Look、保存文件、拖到 Finder、复制远端路径，或定位到来源消息。同一路径有多轮记录时，会显示各轮成果。任务完成时会尝试保存体积较小的文件快照，已保存的快照可用于查看历史版本。没有快照的旧记录会在预览中标明读取的是远端当前文件。
- 模型、推理强度、权限和上下文空间按分屏显示。点击工具栏的剩余额度可查看账户限额和重置时间。点「Mac mini」可查看远端 CPU、系统负载、内存压力和磁盘可用空间。
- Command-N 创建项目外会话，每个会话在 Mac mini 上使用独立工作目录。需要在项目中发起任务时，可右键项目，选择「在此项目新建对话」。新会话默认只读，会话权限档位在重启后恢复。
- 可以粘贴图片、拖入文件或添加附件。对话里的图片可放大、复制和保存。项目文件链接支持预览及定位到行。连续的搜索、命令和工具调用会折叠显示。长回复正在输出时优先显示最新一段，完成后显示完整格式。

## 构建与打包

需要 macOS 14 或更新版本，以及 Swift 6.2 或更新版本。当前安装包在 Apple 芯片 Mac 上构建并验证。依赖版本固定在 `Package.resolved`。

```sh
swift build -c release --product MiniChat
bash Tools/package.sh
```

脚本把 ZIP 写到 `dist/`，包含 macOS 应用、macOS 和 iOS 源码以及第三方许可。应用使用临时签名。可下载已构建的版本。 [GitHub Releases](https://github.com/gangchen/mini-chat/releases)

## 验证

```sh
swift build --product ProtocolProbe
.build/debug/ProtocolProbe --check-client
.build/debug/ProtocolProbe --check-policy
.build/debug/ProtocolProbe --check-layout
python3 Tools/smoke.py .build/debug/ProtocolProbe
```

协议测试会启动隔离的 Codex App Server，并用本机模拟模型。0.4 包含结构化问题的真实协议测试和 5,000 片段的并行输出测试。Codex CLI 可从 `PATH` 查找，也可通过 `MINI_CHAT_CODEX_BINARY` 指定。

第三方依赖的许可证和声明见 [ThirdParty](ThirdParty)。
