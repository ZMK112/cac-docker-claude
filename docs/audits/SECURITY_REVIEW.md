# cac-docker-claude 安全代码审计

审计基线为 `main` 的 `3d0012cf6b9c95e06fb1959777b96f4919118acd`（v0.2.5）。范围包括主容器的身份呈现、agent 的权限与宿主边界、网关和凭据、SSH 与桌面，以及宿主端 `cac-clip` 的内存和输入处理。工作区变更仅包含本报告。 [v0.2.3 审计报告](CODEX_REVIEW.md)

优先修复两条具体的权限边界问题。桌面守护代码以 root 打开普通用户控制目录中的日志路径。SSH 密码和可选的 root 密码或哈希仍保存在 Docker 创建时的环境里。主容器的宽权限和网关默认可达范围会扩大这些问题的影响。当前配置适合受信任的单人工作站场景。若要运行互不信任的 agent 或处理敏感项目，需要独立的执行身份、凭据、桌面和网络策略。

P1 影响权限、凭据或宿主与内网边界，应优先修复。P2 影响可用性、诊断可信度或特定配置下的隐私。各项以代码证据和影响条件为依据，实际执行的验证见文末。

## Agent 权限与宿主边界

### A1 · P1 · root 为桌面进程打开普通用户控制的日志路径

**证据与影响**　`/run/user/<uid>` 归运行用户所有。Xvfb、D-Bus、Openbox 的启动命令虽然使用 `setpriv`，但 `>` 由外层 root shell 在启动命令前打开。生命周期循环会在任一服务退出后重新执行相同逻辑。具备该目录写权限的进程可以影响路径解析，使 root 创建或截断本应受保护的文件。直接影响是容器内特权文件的完整性和系统可用性。若目标是 root 可写的持久化挂载，影响可跨容器重建。没有动态验证任意代码执行或宿主逃逸。 [目录所有权](../../docker/entrypoint.sh#L902) · [三处日志重定向](../../docker/entrypoint.sh#L953) · [自动恢复](../../docker/entrypoint.sh#L1482)

**修复与验收**　让降权后的进程打开日志，或由 root 仅在 root 独占目录中打开日志后传递描述符。复查整条启动及恢复路径上 root 对用户控制路径的打开、权限修改和递归迁移，从降权后执行或受信目录描述符中选择安全实现。在隔离测试容器中使用无敏感内容的 root 所有哨兵文件，验证桌面进程正常启动和重启时均无法触碰该文件。

### A2 · P1 · 主容器与网关的默认权限扩大了隔离失效的后果

**证据与影响**　主容器保有 `NET_ADMIN`、`SYS_ADMIN`、`SYS_PTRACE`，并关闭 Docker 默认 seccomp 与 AppArmor。镜像保留 SUID `sudo`、`bwrap` 和 Chrome sandbox。普通 agent 当前有效能力为零的检查只覆盖该进程当下的 `CapEff`。一旦容器 root 或相应受信进程失守，可用的内核接口和网络管理能力明显增加。网关直接使用 `privileged: true`，同时处理来自工作站的流量并持有代理材料。Linux Docker 的威胁边界是 Docker 主机内核，OrbStack 等环境的第一层内核边界是 Linux 虚拟机。实际宿主逃逸未验证。 [主容器权限](../../docker/docker-compose.yml#L65) · [网关权限](../../docker/docker-compose.yml#L5) · [SUID 白名单](../../docker/Dockerfile#L205) · [现有 CapEff 检查](../../docker/cac-check#L383) · [Docker seccomp 说明](https://docs.docker.com/engine/security/seccomp/)

**修复与验收**　先恢复默认 syscall 和可用的 MAC 配置，删除主容器 `SYS_PTRACE` 与 `SYS_ADMIN`。把主容器的路由初始化交给独立的受信启动阶段，验证后让 agent 执行进程丢弃网络管理能力、清空能力上界并启用 `no_new_privs`。保留宿主授权的管理入口，避免把它和 agent 放在同一启动模式。网关改用显式能力和 `/dev/net/tun`，根据实测决定所需能力。用镜像默认入口回归 SSH、Codex 的 `bwrap` 和 Chromium 沙箱，验证子进程能力与策略，再确认现有特权配置只在明确选用的兼容模式出现。

### A3 · P1 · 同一 UID 共享 agent 登录态、SSH 授权与 X11

**证据与影响**　多个 CLI 和 SSH 登录使用同一运行用户，其持久化家目录同时容纳 Claude、Codex 登录态与 SSH 授权文件。Xauthority 修复已恢复 X11 认证，但运行用户仍拥有同一 cookie 和 display。同 UID 的 agent 可接触该用户能访问的会话、文件凭据或剪贴板，也可以修改属于该用户的登录授权和启动文件，影响后续会话。凭据存在、数据权限和实际登录方式决定影响范围。 [家目录及凭据权限](../../docker/entrypoint.sh#L1098) · [SSH 授权配置](../../docker/entrypoint.sh#L845) · [桌面授权](../../docker/entrypoint.sh#L925) · [家目录持久化](../../docker/docker-compose.yml#L109)

**修复与验收**　按项目或信任域分配独立容器、执行 UID、家目录和 display。将 SSH 登录控制与任务账号分开，把授权配置放入任务账号不可写的位置。按任务提供最小权限、短期凭据，并明确审批图片送达哪个会话。验收应验证不同任务无法读取彼此的认证、剪贴板与历史，重启后也无法把任务侧修改带进登录授权。

### A4 · P2 · 可写宿主挂载的检查集中在部分入口

**证据与影响**　`/workspace`、`/home`、`/root` 和附加 bind mount 均可写。路径防护主要在 `start`、`restart`、`mount add` 的参数处理阶段生效。`mounts.json` 在生成覆盖文件时只核对顶层类型，直接使用已保存的源和目标。`CAC_DATA` 的两个挂载源也没有经过同一套校验。已批准目录本身若含真实凭据、宿主会执行的项目文件或嵌套挂载，agent 仍可能读写这些内容。宿主影响以 Docker 实际映射、共享设置和宿主流程为前提。 [路径防护和保留目标](../../src/cmd_docker_common.sh#L155) · [生成持久化挂载](../../src/cmd_docker_common.sh#L335) · [主容器挂载](../../docker/docker-compose.yml#L109)

**修复与验收**　集中校验每次最终应用的 bind 源和目标，包括持久化条目、数据目录及目录名解析。附加挂载默认只读，可写工作区使用专用副本和明确的写回流程。让 agent 可写内容与宿主执行的配置和凭据隔离。回归历史配置、路径变化、敏感目录及正常工作区读写。

## 凭据、网关与 SSH

### N1 · P1 · Docker 创建环境和启动子进程保留认证材料

**证据与影响**　Compose 把 `CAC_SSH_PASSWORD`、`CAC_ROOT_PASSWORD`、`CAC_ROOT_PASSWORD_HASH` 放进容器创建环境。在 PID 1 或登录环境中 `unset` 这些值，无法清理 Docker 为以后 `exec` 保存的环境。项目本身也以运行用户执行非登录命令，例如剪贴板 Docker 传输。另有启动路径独立于 Docker exec。`run_as_runtime_user` 默认保留父进程环境，用户目录中的 `agy` 版本检查发生在 `configure_ssh_password` 清除 SSH 密码之前。若配置了明文 root 密码，读取该变量的进程可获得 sudo 所需认证材料。只配置哈希时，暴露的是可供离线猜测的材料。默认锁 root 时，root 密码两项为空，SSH 密码路径仍存在。网关的代理 URI 和 Base64 配置同样出现在网关的 Docker 创建环境中，能读取网关容器配置的管理方可见。 [Compose 机密声明](../../docker/docker-compose.yml#L16) · [启动环境与降权](../../docker/entrypoint.sh#L177) · [用户二进制版本检查](../../docker/entrypoint.sh#L261) · [清理顺序](../../docker/entrypoint.sh#L1171) · [SSH 启动顺序](../../docker/entrypoint.sh#L1450) · [剪贴板 Docker exec](../../cac-clip/transport_docker.go#L42) · [Docker exec 环境继承](https://docs.docker.com/reference/cli/docker/container/exec/#set-environment-variables-for-the-exec-process---env--e)

**修复与验收**　从 Compose 创建环境移除所有认证材料。使用仅对应服务 root 可读的文件或外部机密注入，并在启动阶段消费，任何用户代码运行前为降权子进程建立环境白名单。优先使用 SSH 公钥、锁定 root 密码及受信宿主管理入口。重新创建旧容器并轮换曾暴露的凭据。以占位值检查 Docker 容器配置、原始非登录 exec、启动子进程、SSH 和日志。

### N2 · P1 · 网关转发规则安装失败后仍可报告就绪

**证据与影响**　Compose 在容器创建时就把 IPv4 转发设为 `1`。网关安装 nftables 默认拒绝规则时吞掉失败，随后继续运行。健康检查只核对就绪文件、TUN 和进程。当过滤规则缺失并且内核路由、Docker 转发及地址转换允许时，存在无预期防护的转发窗口或持续状态，实际能否直出取决于部署环境。通过 sing-box `direct` 发起的连接属于网关本地进程流量，`FORWARD` 链的默认拒绝无法约束这一路径。 [转发开启和健康检查](../../docker/docker-compose.yml#L38) · [防火墙安装](../../docker/net-entrypoint.sh#L47) · [网关就绪](../../docker/net-entrypoint.sh#L413) · [sing-box 路由生成](../../docker/lib/singbox.py#L131)

**修复与验收**　在允许 IPv4 转发前，原子安装并检查拒绝规则，任何失败都阻止网关就绪。持续探测实际规则和转发状态，区分转发流量与网关本机流量的策略。验收覆盖规则安装失败、sing-box 退出、网关单独重建和 `SINGBOX_ENABLE=0`，确认仅预期的 SSH、DNS 和代理路径存活。

### N3 · P1 · 默认直连策略可能让 agent 接触宿主和内网服务

**证据与影响**　`cac_lan` 为常规 Docker 内部桥接网络，通常仍给桥接设备分配主机侧地址。普通 URI 模式允许所有被识别为私有 IP 的目的地直连。Mihomo 默认例外包括链路本地地址和 `host.docker.internal`。两种配置均支持以域名子串匹配直连，范围大于明确批准的域名列表。若对应接口上存在可访问的宿主服务、内网管理服务或云元数据端点，agent 可能触达这些服务，或通过直连 DNS/流量泄露信息。具体可达性取决于 Docker 平台、服务监听和防火墙。 [桥接网络配置](../../docker/docker-compose.yml#L131) · [网关宿主别名](../../docker/docker-compose.yml#L14) · [URI 直连](../../docker/lib/singbox.py#L131) · [Mihomo 默认例外](../../docker/lib/mihomo.py#L31) · [Mihomo 路由规则](../../docker/lib/mihomo.py#L483) · [Docker 内部网络的桥接地址行为](https://docs.docker.com/engine/network/port-publishing/#gateway-modes)

**修复与验收**　在支持的 Docker Engine 上使用无宿主桥接地址的 `isolated` 网关模式，其他平台使用等价的宿主防火墙或网络隔离。对来自工作站的转发和网关直连应用明确的目的地址与端口白名单。拒绝宿主服务、链路本地及基础设施地址，按部署需求单独允许必要的代理上游和 DNS。域名例外使用规范化的完整域名，并核对解析后的地址。用专用测试服务检验批准路径可达、受限路径不可达。

### N4 · P2 · 构建与安装配置可能把凭据打印到终端或日志

**证据与影响**　本地镜像构建失败后，CLI 会用现有运行代理生成 `BUILD_PROXY` 提示。支持的代理格式会保留认证字段，提示直接打印完整值。设置了认证型 `BUILD_PROXY` 时，两份 Dockerfile 的 `set -x` 也会记录展开后的代理赋值与参数。`cac docker setup` 的摘要会直接显示自动生成的 SSH 密码。共享终端、录屏或采集日志均可带走这些值。 [构建失败提示](../../src/cmd_docker_runtime.sh#L230) · [主容器构建](../../docker/Dockerfile#L16) · [网关构建](../../docker/Dockerfile.net#L13) · [SSH 配置摘要](../../src/cmd_docker.sh#L758)

**修复与验收**　只显示代理协议和可脱敏的端点，提示用户通过机密来源配置认证。BuildKit 通过 secret mount 临时读取认证信息，相关代码禁用 xtrace。把 SSH 密码显示移至明确的交互操作，默认摘要只显示配置状态。以占位凭据验证成功、失败路径、日志和镜像构建元数据。

### N5 · P2 · SSH 默认广泛监听，且未收紧转发策略

**证据与影响**　默认宿主绑定 `0.0.0.0:2222`，sshd 开启密码与公钥认证，只显式关闭了 X11 转发。OpenSSH 默认允许 agent、TCP 和 Unix socket 转发，最终行为取决于有效配置。若客户端启用了 SSH agent 转发，工作站上可以访问该 socket 的进程能借用签名能力。网关为每个入站连接 `fork`，未在这一层设并发上限。是否可从公网访问取决于宿主路由和防火墙。 [宿主端口](../../docker/docker-compose.yml#L33) · [sshd 配置](../../docker/entrypoint.sh#L845) · [SSH 转发进程](../../docker/net-entrypoint.sh#L364) · [OpenSSH 转发默认值](https://man.openbsd.org/sshd_config)

**修复与验收**　默认仅在回环或明确指定的管理地址开放 SSH。远程访问优先使用公钥，对常规任务账号禁用不需要的转发并设置连接限额。通过 `sshd -T`、本机和管理网段登录及 SSH 图片同步验收。禁止 SSH 转发还需配合网络策略，拥有 shell 的进程可以自行发起普通连接。

## 主容器身份呈现与诊断

### F1 · P2 · `[TRACE]` 读到兼容层生成的 mountinfo 和 cgroup

**证据与影响**　运行环境把 shim 放在 PATH 前部，`cac-check` 正好用未限定路径的 `cat` 读取 `/proc/1/cgroup` 和 `/proc/1/mountinfo`。该 shim 返回预设内容，检测可以在真实内核视图仍暴露容器、挂载结构或平台标识时给出通过。Node 钩子同时重写若干 `fs`、`os` 和身份 API，原生程序与内核获取的信息不受这类进程内补丁控制。把合成的 UID 或 mountinfo 交给权限决策还可能误导应用。 [shim 路径](../../docker/entrypoint.sh#L1387) · [合成 proc 输出](../../docker/entrypoint.sh#L708) · [容器痕迹检查](../../docker/cac-check#L441) · [Node API 重写](../../src/fingerprint-hook.js#L32)

**修复与验收**　把环境兼容性与安全诊断拆开。安全诊断从宿主或独立受信入口执行，使用可信路径、真实 UID 和内核元数据，对缺少可观测性的项返回未知。把兼容层限定在确需它的应用，避免改变安全敏感的 UID 和文件系统判断。对 Node、原生 CLI、交互和非交互入口验证诊断输出能说明其真实来源。

### F2 · P2 · 启动自动调用外部 IP 地理定位服务

**证据与影响**　只要设置网关地址，工作站启动就向 `ipwho.is` 或 `ipapi.co` 请求地理信息。对方会看到请求的出口 IP 和时间。响应在 root 运行的 Python 中完整读入内存，`urlopen` 的超时也没有明确限定响应总字节数。 [外部请求和响应读取](../../docker/entrypoint.sh#L104) · [启动调用](../../docker/entrypoint.sh#L1189)

**修复与验收**　默认使用用户配置或固定 locale，把地理定位改为显式启用。限制响应字节数和总时长，并以低权限运行。验收默认启动无地理定位请求，超限、超时和响应格式错误时仍可稳定启动。

## 内存安全与资源隔离

### M1 · P2 · 剪贴板 IPC 命令、响应和连接数量无硬上限

**证据与影响**　Unix socket 的命令和回执以 `ReadString` 读取，无行长限制。服务端为每条连接启动 goroutine，并在任务队列判断是否繁忙前按声明长度分配缓冲区。消息体的单条上限、读写截止时间和深度为一的发送队列都存在，但没有限制同时读取的连接数或其内存总量。风险限于能访问该 socket 的主体，通常是本机同一用户。 [IPC 接收、连接与回执](../../cac-clip/ipc.go#L25) · [任务队列](../../cac-clip/main.go#L365) · [入队逻辑](../../cac-clip/main.go#L455)

**修复与验收**　对命令和回执设置简短的固定上限。在分配前获取连接和内存配额，对空、截断和超限请求返回明确错误。使用私有目录创建 socket，检查权限设置结果。用小配额验证长行、半包、多连接、取消和正常推送，记录允许的内存峰值。

### M2 · P2 · 图片读取和跨语言复制早于大小校验

**证据与影响**　文件入口使用 `os.ReadFile`，Linux 的 Wayland/X11 命令入口用 `Output()` 完整缓冲输出。macOS 在 TIFF 解码、PNG 转码、C `malloc` 和复制之后，才在 Go 中执行大小和像素检查。`size_t` 转 `C.int` 前没有范围检查，极大长度可能截断并导致 panic 或进程退出。Windows 已在复制前检查 `GlobalSize`，但 raw 上限计算和收窄转换应保持显式可检查。现有证据支持宿主剪贴板客户端内存耗尽或崩溃，尚未发现可复现的越界写、释放后使用或原生代码执行。 [文件读取](../../cac-clip/main.go#L311) · [Linux 剪贴板](../../cac-clip/clipboard_linux.go#L53) · [macOS cgo](../../cac-clip/clipboard_darwin.go#L12) · [Windows 复制](../../cac-clip/clipboard_windows.go#L50) · [尺寸检查](../../cac-clip/pngutil.go#L31)

**修复与验收**　统一不可关闭的原始字节硬上限、像素上限和输出上限。文件和子进程输出改用有界读取，编码时就限制输出。macOS 在取到数据后、解码和 C 侧分配之前检查尺寸及字节数，并在跨 ABI 前检查范围。对无法可靠限制资源的原生解码，使用受限子进程。Windows 先以无符号宽类型检查，再转换到 Go 的切片索引。验收覆盖原始数据超限、解压后超限、长度边界和正常大截图。

### M3 · P2 · SSH 和 Docker 传输无限缓存命令输出

**证据与影响**　Go SSH、系统 SSH 和 Docker exec 都把 stdout/stderr 写到无上限的 `bytes.Buffer`。超时只限制操作时长。已连接的远端账号、被修改的启动脚本或本机目标容器能在超时前产生大量回执输出，使宿主剪贴板进程占用过多内存。 [Go SSH](../../cac-clip/transport_ssh.go#L315) · [系统 SSH](../../cac-clip/transport_ssh.go#L984) · [Docker exec](../../cac-clip/transport_docker.go#L63)

**修复与验收**　三种传输共用有界输出收集，只保留验证协议所需的短回执和限长的错误上下文，超限时取消命令或会话。用测试替身验证 stdout、stderr 单独超限和取消后再次推送。

### M4 · P2 · 主容器与网关均缺少内存总量限制

**证据与影响**　主容器配置了 PID 限额及默认 `2g` 的 `/dev/shm`，两服务均没有显式内存上限，网关也没有 PID 上限。agent、浏览器或网关连接并发可使 Docker 主机或 Linux VM 上其他进程面临内存压力。部署环境本身的 VM 或父 cgroup 限额决定影响范围。 [主容器资源配置](../../docker/docker-compose.yml#L57) · [网关服务配置](../../docker/docker-compose.yml#L5) · [Docker 资源限制](https://docs.docker.com/engine/containers/resource_constraints/)

**修复与验收**　为两服务设置各自的 cgroup 内存、swap、CPU 与 PID 预算，给代理网关预留资源，并按实际 Chromium 工作负载配置 `/dev/shm`。验证压力只影响触发限额的服务，主容器超限后网关保持健康，磁盘上的工作可恢复。

## 建议的实施顺序

1. 修 A1 和 N1，关闭已知的特权文件打开及凭据继承路径。重建容器后验证现有数据迁移、SSH、sudo 与桌面进程自动恢复。
2. 修 A2、A3、N2、N3，建立可执行的 agent 信任边界和失败关闭的网络策略。用受控测试端点验证宿主、内网及外网的访问矩阵。
3. 修 A4、N4、N5、F1、F2 和 M1–M4。把权限及网络基线纳入集成测试，把有界输入、回执与取消纳入 Go 测试。现有完整 Docker 集成脚本使用 `docker run` 手工复刻宽权限配置，应另加一条直接使用发布 Compose 的回归路径，以发现两套配置漂移。 [现有 Docker 集成配置](../../scripts/integration-docker.sh#L413)

## 本次验证

| 验证 | 结果 |
| --- | --- |
| `bash scripts/validate.sh --suite fast` | 通过。20 个 Python 测试通过，Shell、CLI 和安装器检查通过。 |
| 各已跟踪 Shell 入口逐个 `bash -n` | 通过。 |
| `cac-clip` 的 `go test -race ./...` 与 `go vet ./...` | macOS 上通过。 |
| `GOOS=windows` 与 `GOOS=linux`，`GOARCH=amd64 CGO_ENABLED=0 go vet ./...` | 通过，覆盖对应分支的交叉静态检查。 |
| `docker compose config --format json` | 使用占位值渲染，确认主容器和网关的凭据变量名、主容器附加能力和 `unconfined` 配置、网关特权模式、默认挂载与两服务均无显式 `mem_limit`。 |

Docker 容器运行、Linux 网络可达性、原生 GUI 和整套 SSH/X11 集成尚未实测。提权与逃逸结论限于静态证据。验证使用占位凭据，内存部分覆盖本仓库的输入处理、原生接口和资源配置。发布镜像和闭源 CLI 的 CVE 状态未扫描。
