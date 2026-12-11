# cac-docker-claude 代码审计

审计基线为 main 的 `f47eb6d9b12809f559d2b06090363565135ef0a8`（v0.2.3）。项目整体审查覆盖安装与升级、运行配置、网关与工作站启动、发布和测试入口。SSH 图片剪贴板单独审计，覆盖本地客户端、远端接收和 X11。

优先处理工作站 root 信任边界、LAN 更新来源和升级回滚。SSH 剪贴板先修复主机密钥策略、连接超时和上传回执。P1 为优先修复项，涉及权限边界、交付完整性、恢复能力或主流程阻塞。P2 为有明确触发条件的兼容性或可靠性问题。

## 一、项目整体审查

### G1 · P1 · 工作站 root 登录 shell 会加载运行用户可修改的文件

- **证据与影响**　入口脚本将家目录中的 `.cac-env` 交给运行用户。`/etc/profile.d/cac-env.sh` 用 shell 加载它，`/root/.cac-env` 也指向同一文件。Compose 健康检查以镜像默认用户 root 运行 `bash -lc`。因此普通运行用户可以影响 root shell 执行的内容，削弱了工作站的密码保护和 sudo 限制。影响首先在容器内。 [环境文件所有权](../../docker/entrypoint.sh#L1185) · [root 链接和 profile](../../docker/entrypoint.sh#L275) · [健康检查](../../docker/docker-compose.yml#L125) · [镜像入口](../../docker/Dockerfile#L195)
- **方案与验收**　把 root 用的运行环境放到由 root 控制的目录和文件中。系统 profile 按身份加载对应配置，让用户家目录配置和迁移以该用户权限执行。健康检查直接调用固定脚本或使用非登录 shell。验证 root 环境加载器仅访问受信路径，并回归普通用户的 SSH 登录、桌面和 CLI 环境。复核 root 启动时对用户家目录中的文件写入及符号链接处理。

### G2 · P1 · LAN 安装与更新默认从明文 HTTP 获取可执行代码

- **证据与影响**　两条路径都优先请求明文 HTTP 归档，配置了 `GITEA_TOKEN` 就随请求发送。归档解包后找到 `install.sh` 就进入安装流程。传输无法认证服务端或保证归档完整性，也会暴露 Token。SSH 仅在 HTTP 获取失败后回退。影响范围是执行安装或更新的宿主用户权限。 [安装默认源](../../scripts/install-lan.sh#L5) · [下载和 Token](../../scripts/install-lan.sh#L134) · [执行安装](../../scripts/install-lan.sh#L245) · [更新默认源](../../src/cmd_self.sh#L3) · [更新回退](../../src/cmd_self.sh#L441)
- **方案与验收**　默认使用验证主机密钥的 Git SSH，或校验服务端证书的 HTTPS。发布端提供可独立校验签名的固定版本产物，安装和更新共用一套校验逻辑。限制携带 Token 的请求和重定向只到授权来源。测试明文 HTTP、身份验证失败与签名不符均停止安装，以及合法 SSH 和 HTTPS 来源能够更新。

### G3 · P1 · LAN 更新的失败分支可能继续安装或清理可恢复备份

- **证据与影响**　LAN 更新使用 `_self_cmd_upgrade ... || rc=$?`。Bash 在此条件上下文中忽略函数体的 `errexit`，升级也未显式检查备份和恢复结果。备份失败可能继续安装，恢复失败后可能仍清理备份并声称已恢复。安装还可能替换 `cac-clip`，但备份未覆盖这个二进制，回滚后可能出现版本混用。 [LAN 调用](../../src/cmd_self.sh#L479) · [备份及恢复](../../src/cmd_self.sh#L46) · [升级结果处理](../../src/cmd_self.sh#L295) · [剪贴板二进制安装](../../install.sh#L219)
- **方案与验收**　显式检查每项备份、安装、验证和恢复结果。先在暂存目录验收，再切换入口，把 `cac-clip` 纳入同一回滚边界。恢复失败时保留备份并返回实际位置。对备份失败、安装中途失败、恢复失败分别做故障注入，并验证旧版入口、配置和 Docker 数据仍可恢复。

### G4 · P2 · 生成的 dotenv 在直接使用 Compose 时会改变部分字面值

- **证据与影响**　编码器遇到单引号、换行或部分反斜杠组合时改用双引号，未处理 Compose 的美元变量展开。用无敏感占位值和临时配置实测，带单引号和变量表达式的输入被 `docker compose config` 展开。直接用生成的 `.env` 调用 Compose 时，手动设定的密码或代理参数可能改变。CLI 自己还会先解析并导出值，和本次直接调用路径不同。 [dotenv 编码](../../docker/lib/dotenv.py#L66) · [CLI 环境加载](../../src/cmd_docker_env.sh#L47) · [Compose 调用](../../src/cmd_docker_runtime.sh#L561)
- **方案与验收**　按 Compose 兼容的字面值规则编码，保留项目对旧文件的读取兼容。用项目解析器和 `docker compose config` 对同一配置做往返测试，覆盖美元符号、引号、反斜杠及换行。

## 二、SSH 图片剪贴板独立审计

本地图片经 PNG 归一化，通过内置 Go SSH 或 `--ssh-cmd` 使用的系统 OpenSSH 发往工作站。网关转发同一 SSH 端口，远端脚本接收 PNG，由 `xclip` 持有 X11 的 `CLIPBOARD` selection。tmux/OSC52 属于旁路的文本剪贴板功能。 [客户端选项](../../cac-clip/main.go#L163) · [网关转发](../../docker/net-entrypoint.sh#L364) · [远端写入](../../cac-clip/remote_script.go#L51)

### S1 · P1 · 默认主机密钥策略在无法持久化首次信任时仍放行

- **证据与影响**　内置 SSH 默认使用 `accept-new`。无法推导 `known_hosts` 路径时直接跳过校验。新主机的密钥登记忽略打开、写入和关闭文件的错误，已有文件可读但不可追加时仍继续连接。已有密钥变更会被拒绝。风险集中在首次登记失败后的连接，可能将密码或剪贴板图像交给身份未确认的远端。 [默认策略](../../cac-clip/transport_ssh.go#L74) · [校验与持久化](../../cac-clip/transport_ssh.go#L454)
- **方案与验收**　`accept-new` 无法找出存储路径或持久化时返回错误，提供显式 `--known-hosts` 路径。首次登记加锁并重读以处理并发。常用远端按先核对指纹、再启用 `strict` 的流程配置。补测未知主机、已知密钥、密钥变更、只读文件、并发首次连接和非默认端口。

### S2 · P1 · 内置 SSH 握手和通道建立可超过命令超时

- **证据与影响**　命令为检查、守护模式启动探测和推送分别配置 15、20、30 秒超时。TCP 连接受 `DialContext` 约束，随后在未设置连接截止时间的情况下调用 `ssh.NewClientConn`。`ssh.ClientConfig.Timeout` 不会给这条已建立连接施加握手期限。复用连接的 `client.NewSession()` 也在监听取消之前执行。卡住时会阻塞启动、热键处理或退出，失败重试也未先检查上下文。 [命令超时](../../cac-clip/main.go#L232) · [守护模式超时](../../cac-clip/main.go#L291) · [会话与重试](../../cac-clip/transport_ssh.go#L159) · [初次连接及密码重连](../../cac-clip/transport_ssh.go#L222)
- **方案与验收**　统一首次连接和重连逻辑。为底层连接设置握手期限，在取消时关闭，成功后清除临时期限。取消应能中断通道建立，必要时淘汰当前连接。为认证交互定义可退出的流程。仅在可以确认远端尚未开始提交且上下文有效时重试。验证握手和通道延迟、主动取消、恢复后再次连接和退出。

### S3 · P1 · 上传缺少有效回执时仍可显示同步成功

- **证据与影响**　远端命令退出码为零时，`parseRemoteOKLine` 找不到 `OK` 也会返回默认 `:99` 和本地字节数。它也未校验回执中的远端字节数。例如 SSH 账号的固定命令直接返回零时，客户端会显示已同步，而后续粘贴可能读取旧图。两种 SSH 模式和 `docker exec` 共用该解析器。 [回执解析](../../cac-clip/transport.go#L23) · [内置 SSH](../../cac-clip/transport_ssh.go#L124) · [系统 SSH](../../cac-clip/transport_ssh.go#L620) · [Docker](../../cac-clip/transport_docker.go#L91)
- **方案与验收**　要求唯一且完整的回执，校验 display 和接收字节数，并把解析错误传到 CLI 和日志。由远端在确认 selection 可读后发送回执。测试缺失、歧义、格式错和长度不符，再用真实 X11 读回比对哈希。写入后回执丢失时，报告提交结果未知，避免重发覆盖后来写入的图片。

### S4 · P2 · 系统 OpenSSH 模式丢失目标别名并覆盖部分 SSH 配置

- **证据与影响**　系统模式先经过简化配置解析，再把解析后的 `User@Host` 和端口传给 OpenSSH。当别名用 `HostName` 映射真实目标时，OpenSSH 可能不再匹配原别名下的 `ProxyJump`、`IdentityAgent` 或 `HostKeyAlias`。简化解析也跳过 `Include` 和 `Match`，默认端口可能覆盖这些配置。命令未强制禁用 PTY，也影响继承强制 TTY 的配置。 [默认目标](../../cac-clip/sshconfig.go#L89) · [配置解析](../../cac-clip/sshconfig.go#L145) · [OpenSSH 参数](../../cac-clip/transport_ssh.go#L566)
- **方案与验收**　把原始别名传给 OpenSSH，仅覆盖用户在目标或命令行明确指定的参数，显式使用 `-T`。明确项目默认用户和 OpenSSH 默认用户的优先级。用 `ssh -G` 核对别名、`Include`、跳板及主机密钥别名，再验证非默认端口和字节完整性。

### S5 · P2 · 远端接收未校验完整图片或限制写入大小

- **证据与影响**　远端脚本将 stdin 写入临时文件，仅校验长度大于 8 字节和 PNG 签名。接收期没有独立上限，也没有预期长度或内容摘要，提前结束且保留签名的数据可能被发布。发端 `--max-bytes` 约束归一化后的输出。这段接收逻辑也用于 `docker exec`。 [接收与发布](../../cac-clip/remote_script.go#L59) · [发端 PNG 处理](../../cac-clip/pngutil.go#L33)
- **方案与验收**　协议传递长度与摘要，接收时执行独立的大小限制，校验文件完整性，并在解码前限制尺寸。校验成功后再切换 selection。错误时清理临时文件并保留旧图。保持 SSH 单次远端执行及现有端口。测试空输入、超限、提前结束、校验失败和两种传输方式的正常写入。

### S6 · P2 · X11 剪贴板对同工作站的本地进程缺少访问控制

- **证据与影响**　Xvfb 使用 `-ac` 关闭 X11 访问控制，并通过 `-nolisten tcp` 关闭 TCP 监听。SSH 认证后，图像写入共享 display。能访问其 Unix socket 的本地进程可以参与同一 selection。风险取决于工作站是否运行其他 UID 或不受信任的任务。 [Xvfb 启动](../../docker/entrypoint.sh#L798) · [selection 写入](../../cac-clip/remote_script.go#L76)
- **方案与验收**　为 Xvfb 和授权用户启用私有 `XAUTHORITY`。将授权传给 SSH 接收脚本、Docker 传输和桌面应用，验证其他 UID 无法读取或覆盖剪贴板。需要区分同一 UID 下的任务时，分配独立用户与 display。回归 Xvfb 自动重启、已有 SSH 会话和应用粘贴。

### 端到端验收

- 现有集成探测覆盖 Docker 写入、SSH 密码和密钥上传及 X11 哈希读回。SSH 用例使用 `--insecure-ignore-host-key`，每次重新启动客户端，覆盖不到主机密钥策略、同连接多次推送、断线恢复或系统 OpenSSH。脚本有两份相同的 `clipboard_sync_probe`，后者覆盖前者，补测时合并。 [探测定义](../../scripts/integration-docker.sh#L108) · [SSH 用例](../../scripts/integration-docker.sh#L161) · [重复定义](../../scripts/integration-docker.sh#L225)
- 验收覆盖已核验目标首次上传、同一连接多次推送、重连、Xvfb 恢复、回执错误后读取旧图，以及实际应用中粘贴。macOS 和 Windows 真机检查热键及图片采集，Linux 检查 X11、Wayland 和一次性推送。

## 三、本次验证

| 验证 | 结果 |
| --- | --- |
| `bash scripts/validate.sh --suite fast` | 通过，包含 19 个 Python 测试和 Shell 模块测试。首次受沙箱的回环端口限制，授权重跑通过。 |
| 逐个执行已跟踪 Shell 文件的 `bash -n` | 通过。 |
| 在 `cac-clip/` 执行 `go test -race ./...` 及 `go vet ./...` | macOS 上通过。 |
| `GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go vet ./...` | 通过，为交叉静态检查。 |
| 临时 dotenv 与 `docker compose config` | 实测确认 G4。使用占位值，无需连接 Docker daemon。 |
| 完整 Docker / SSH / X11 集成及 GUI 热键 | 本次未运行，沙箱内 Docker daemon 探测返回套接字权限错误。除 G4 的配置验证外，问题条目依据静态审查。 |
