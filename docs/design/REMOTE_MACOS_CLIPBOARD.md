# cac-clip 远程 macOS 剪贴板写入方案

基线为 v0.2.47。本文是开发提案，新增命令、协议和验收项目均未实施，发布版本待定。

## 1. 用户操作与边界

在 MacBook 或 Windows PC 上复制内容，按一次快捷键，随后在远程 Mac 的应用中按 Command + V。文字可粘贴到文本编辑器，截图可粘贴到支持图片的应用，复制的文件可粘贴到 Finder 文件夹。发送端剪贴板保持原样。

| 来源 | 默认触发 | 目标 |
| --- | --- | --- |
| macOS | Ctrl + Option + V | 远程 Mac 当前登录用户的系统剪贴板 |
| Windows | Ctrl + Alt + V | 同上 |

首版只支持主动单向推送。无后台剪贴板轮询、远程拉取、自动模拟粘贴、目录递归、富文本或跨用户桌面写入。两端不要求相同 Apple ID。沿用现有 SSH，无需 Docker 或额外 TCP 端口。远程 Mac 须开启远程登录，SSH 账户与当前前台图形用户一致。

### 拟议使用流程

1. 在接收端安装匹配架构、通过发布清单校验的 Darwin 版 `cac-clip` 到 `~/.cac/bin/cac-clip`，以普通用户运行。首版不通过 SSH 静默部署程序。
2. 在发送端用 `check` 探测目标，首次核对 SSH 主机密钥。Mac 的 SSH 端口和该 Mac 上 CAC 容器的映射端口可能不同，须连接 **Mac 本机**。
3. 启动快捷键服务或执行一次 `push`。只有接收端确认写入后才显示成功。用户自行在远程桌面粘贴。

macOS 发送端示例，主机名和用户名均为占位值。

```bash
cac clip check --ssh dev@mac-mini.local:22 --target-os macos
cac clip start --ssh dev@mac-mini.local:22 --target-os macos
cac clip push
cac clip status
```

Windows PowerShell 示例，使用现有独立客户端的命令形式。

```powershell
.\cac-clip-windows-amd64.exe check --ssh dev@mac-mini.local:22 --target-os macos
.\cac-clip-windows-amd64.exe --ssh dev@mac-mini.local:22 --target-os macos
```

Windows 可在未启动守护进程时用 `push --ssh ... --target-os macos` 单次发送。显式传入目标时不得误用另一个目标的本地守护进程。切换目标前显示账户、主机、端口和接收类型，探测成功后再保存。

## 2. 先验证远程桌面会话

最大的不确定性在于 SSH 进程能否访问预期的图形会话。先做独立原型，再决定是否需要常驻接收端。

| 路径 | 适用条件 | 实现 |
| --- | --- | --- |
| A，按需执行 | 已在支持的系统版本实测 SSH 写入与前台粘贴一致 | SSH 启动一次 `cac-clip receive --stdio`，调用 AppKit 后退出 |
| B，用户级代理 | A 无法可靠定位桌面，或出现 SSH 报成功、桌面未变化 | 用户在目标桌面显式启用 LaunchAgent，SSH 接收器通过本地 Unix socket 转交写入 |

原型使用专用测试账户和合成数据。分别从 macOS 与 Windows 发一段随机标记、一张小 PNG、两个文件，在目标 Mac 的文本编辑、预览和 Finder 中实际粘贴。记录系统版本、架构、登录状态、SSH 客户端及结果。**仅有 SSH 退出码或同一 SSH 会话回读成功，不能证明桌面可用。**

- 测试正常登录、锁屏、快速切换用户、注销、休眠唤醒及重连。首版只允许已确认的前台未锁定会话。无法可靠判断时返回 `SESSION_UNAVAILABLE`，不尝试切换身份或向其他会话写入。
- 若必须采用 B，提供拟议的 `cac-clip receiver install|status|uninstall`，限定当前用户的 GUI 域。socket 父目录 0700，端点 0600，核对对端 UID，仅接收本协议。代理与 SSH 接收器共用同一写入实现，每批只选择一条路径。
- `check` 只检查平台、版本、会话和能力，不读取剪贴板正文、不写测试标记。首次桌面粘贴验证须由用户主动触发。没有可用路径时提供修复指引，不把任务排到下次登录后执行。

## 3. 接入现有代码

| 位置 | 开发任务 |
| --- | --- |
| [main.go](../../cac-clip/main.go)、[clipboard_files.go](../../cac-clip/clipboard_files.go) | 增加目标类型、文本载荷及读取策略。让单次推送、快捷键、IPC 走相同的类型判定与限制检查。 |
| [clipboard_darwin.go](../../cac-clip/clipboard_darwin.go)、[clipboard_windows.go](../../cac-clip/clipboard_windows.go) | 分别读取原生字符串与 Windows `CF_UNICODETEXT`。保留现有 PNG、TIFF、DIB 和文件列表读取逻辑。 |
| [transport.go](../../cac-clip/transport.go)、[transport_ssh.go](../../cac-clip/transport_ssh.go) | 保留现有 `Sender` 和 X11 扩展。抽出两种 SSH 实现共用的定长输入、受限输出、超时和取消接口。新增 Mac 专用批量发送路径，避免强套 X11 的 Display 与 URI 列表语义。 |
| [remote_script.go](../../cac-clip/remote_script.go)、[transport_docker.go](../../cac-clip/transport_docker.go) | 保留现有 Linux 脚本和 Docker 行为。Darwin 分支不调用 xclip、DISPLAY 探测或 GNU 专用命令。 |
| [ipc.go](../../cac-clip/ipc.go)、[dedup.go](../../cac-clip/dedup.go) | 区分本地触发与网络协议。触发消息优先让守护进程读取剪贴板，校验目标标识和策略。旧 IPC 不识别新能力时明确要求升级，禁止按图片解释文本。 |
| [cmd_docker_clip.sh](../../src/cmd_docker_clip.sh)、[守护进程管理](../../src/cmd_docker_clip_daemon.sh) | 透传参数，保存到 clip.env，加入守护进程配置匹配和切换逻辑。更新 `check/status/help`，避免在 Mac 目标上执行桌面 X11 检测。 |

建议新增平台无关的 `mac_protocol.go`、`mac_sender.go` 和仅 Darwin 编译的 `receiver_darwin.go`、`pasteboard_darwin.go`。Windows 只编译发送端和协议层。Darwin 无 cgo 构建应明确报告缺少接收能力。AppKit 调用集中在锁定的主 OS 线程，管理 Objective-C 对象生命周期。接收子命令在注册快捷键、读取本机剪贴板之前分派。

### 目标识别与兼容

新增 `--target-os auto|linux|macos`，对应 `CAC_CLIP_TARGET_OS`。Docker 固定 Linux。SSH 自动模式先通过已验证的连接执行固定的 `uname -s`，Linux 走现有流程，Darwin 再请求接收器的版本及能力。未知平台、探测输出异常或显式目标不匹配时停止。受限 SSH 环境允许显式 Linux 复用原路径。能力只按连接缓存，重连必须重验。

旧配置升级时保留 Linux 图片和文件行为。首次连接 Mac 时明确提示该目标支持纯文本，保存后才能通过快捷键发送文本。建议提供 `--no-text` 关闭。单次显式选择 macOS 视作主动选择。禁止在未确定目标前把文本写入发送队列。

## 4. 内容选择与原生写入

| 用户复制的内容 | 发送处理 | 接收端写入 |
| --- | --- | --- |
| Finder / Explorer 文件或显式 `--file` | 优先识别文件列表，保留原始字节、扩展名和顺序，单张图片文件也按文件处理 | 每个文件一个本机文件 URL，按顺序一次写入 Finder 可用的列表 |
| 截图、复制的图片像素 | 沿用 PNG 归一化、尺寸校验、压缩阈值和上限 | 直接声明 PNG 类型，按兼容性实测决定是否补充 TIFF |
| 纯文本 | 以上类型均不存在时读取。Windows 解码 UTF-16，移除终止符，传输 UTF-8，保留换行、空白及 Emoji | 使用原生字符串类型，不执行文本或解释为文件路径 |
| 目录、空剪贴板、不支持的格式 | 明确跳过。文件列表读取失败时禁止回退成路径文本 | 不覆盖目标剪贴板 |

Mac 目标的单图片文件策略有意区别于 Linux 当前行为，避免在 Finder 复制 JPG 后只能粘贴压缩图片。保留现有 `--stdin` 图片语义。每次触发只选一种内容，读取期间剪贴板序号变化则取消。

使用 Apple [NSPasteboard](https://developer.apple.com/documentation/appkit/nspasteboard) 的 general pasteboard。先完成解码、文件校验与所有待写对象构造，再调用清空和 [writeObjects](https://developer.apple.com/documentation/appkit/nspasteboard/writeobjects%28_%3A%29)。清空和写入之间存在失败窗口，不承诺原子回滚。检查写入结果和变化计数，不回传远程原有内容。提交失败应明确告知剪贴板可能已清空。

## 5. SSH 协议与可靠性

沿用持久 Go SSH 和 `--ssh-cmd`，禁用 PTY。远端只运行固定命令 `"$HOME/.cac/bin/cac-clip" receive --stdio`。用户文件名、路径、文本和图片都不拼进命令。每个 SSH exec 通道承载一次请求，一次传输可复用同一 SSH 连接的多个通道。

1. **hello** 返回协议主版本、接收端版本、平台、会话状态、支持类型和大小限制。主版本不匹配时先提示升级。
2. **prepare** 发送随机请求 ID、类型及有序清单。文件项包含序号、清理后的文件名、字节数和完整 SHA-256。接收端检查配额、会话和已有缓存，返回短期批次标识与缺失序号。文本和图片可跳过此步。
3. **commit** 携带完整清单、批次标识以及缺失项的字节流。接收端核对清单和用户绑定，逐项验证长度和摘要，全部就绪后再次核对前台用户，再写剪贴板。即使文件全部命中缓存也要提交，保证用户再次推送能覆盖后来复制的内容。
4. **receipt** 返回请求 ID、状态码、类型、数量、校验字节数及提交结果。发送端核对请求和退出码，不接受多余输出。成功仅表示接收器完成写入，应用是否接受粘贴另行验证。

建议线格式为 4 字节大端无符号 JSON 头长度、UTF-8 JSON 头、按声明顺序拼接的原始字节。头和回执分别限制 64 KiB、8 KiB。严格读取每段，拒绝截断、超长、重复索引、尾随数据和溢出。客户端发送完须关闭写端，再等回执。标准输出仅用于协议，诊断输出限长脱敏。

- 复用现有主机密钥校验、交互认证超时和 `fileTransferTimeout`。只读探测可重试。提交后断线且未获回执时返回 `RESULT_UNKNOWN`，禁止自动重放覆盖用户随后复制的内容。
- 每用户串行提交，冲突返回 `BUSY`。记录短期请求 ID 和结果以识别重复提交，不保存正文。不同请求即使内容相同也应允许重新写入。
- 文本和截图首版不持久化、不做远端内容比对。文件去重仅限该用户的接收缓存，`--force` 跳过缓存复用。禁止提供任意路径查询或远程剪贴板读取接口。

## 6. 文件生命周期与隐私

沿用现有限制，每批最多 64 个普通文件、合计 256 MiB，单文件默认 50 MiB、硬上限 128 MiB，PNG 默认 25 MiB。新增文本默认上限建议 1 MiB。两端分别校验，以较小限制为准。超过限制拒绝整批，不截断。

接收端拟用 `~/Library/Application Support/cac-clip/inbox/<batch-id>/`。目录 0700、文件 0600。批次 ID 由接收器生成，不接收客户端绝对路径。现有 Linux `--remote-dir` 不得直接沿用到 Mac。检查路径归属，拒绝符号链接、路径穿越、设备文件和异常名称。保留 Unicode，同名、大小写或规范化冲突时按顺序加后缀，避免覆盖。

- 先流式写入独占临时文件，校验通过后在同一文件系统内改名。失败清理未完成项。命中缓存时校验完整摘要，优先克隆或独立复制，避免 Finder 修改后污染后续批次。
- Finder 粘贴依赖源文件持续存在，写入成功后不能立即删除。建议默认保留 24 小时、总配额 1 GiB，在接收时机会式回收。保护当前引用批次和在途批次，无法确认时保留最近成功批次。达到上限且无法回收时返回 `QUOTA_EXCEEDED`。不承诺第三方剪贴板历史中的旧引用永久有效。
- 日志只记录请求 ID、类型、计数、大小、耗时和错误码。排除正文、文件名、路径、完整摘要、凭据和原始 stderr。禁止自动打开或执行接收文件。系统通用剪贴板、剪贴板管理器可能另行同步或保存数据，须在使用说明中提示。

## 7. 实施顺序与验收

| 阶段 | 交付与通过条件 |
| --- | --- |
| P0 会话原型 | 确认 A 或 B 在真实桌面可用，记录失败场景，验证不跨用户写入。未通过时不宣称支持该环境。 |
| P1 文本与截图 | 完成目标探测、受限协议、原生写入和两端快捷键。验证普通推送、断线、重连、目标切换与关闭文本选项。 |
| P2 文件 | 完成多文件流式传输、文件 URL、部分去重、重名处理、配额与清理，验证 Finder 实际粘贴。 |
| P3 交付 | 更新客户端帮助、安装说明、接收端版本提示和发布清单。记录真实机器覆盖范围，回归现有 Linux 与 Docker 模式。 |

### 最小验收矩阵

| 场景 | 验收标准 |
| --- | --- |
| macOS 和 Windows 分别推送到 Mac | 两端各测快捷键与单次命令，覆盖 Go SSH 和系统 SSH。接收端覆盖 Apple Silicon 与 Intel，有缺测平台须标明。 |
| 文本与图片 | 中日文、Emoji、空白和多行可粘贴。截图能在预览中新建，透明通道及压缩策略符合预期。纯文本禁用时不发送。 |
| 文件 | Finder 粘贴单个 JPG 及混合多文件后，与源文件逐一比对 SHA-256。部分命中只传缺失项，重复推送后仍可粘贴。 |
| 异常 | 错主机密钥、缺接收器、无 GUI、不同用户、非法帧、超限、磁盘满、传输中断均有明确错误。提交前失败不改变旧剪贴板。提交结果未知时不自动重试。 |
| 生命周期 | 切换用户、并发两台客户端、批次过期、缓存被编辑、休眠唤醒后无串写、误删或过期任务重放。 |
| 兼容性 | Linux X11 继续忽略纯文本，单图片文件仍按图片发送。Docker 不探测 Darwin。旧版守护进程无法识别新协议时提示升级。 |

开发阶段在 `cac-clip/` 运行 `go test ./...`，支持的平台补跑 `go test -race ./...`。为协议解析加入截断、长度溢出和乱序测试，为发送器加入模拟 SSH 和丢回执测试。仓库根目录运行 `bash tests/test_shell_modules.sh --group 05_clipboard`。真实桌面粘贴不可用交叉编译或模拟测试替代。

回退时停止发送端快捷键服务，恢复原 SSH 或 Docker 目标与旧配置。采用 B 的部署先卸载当前用户的 LaunchAgent，再移除接收程序。接收文件单独列出、确认后清理，不删除其他 CAC 数据。整个功能无需重建现有容器或改动网关。
