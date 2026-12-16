# SOCKS5 网关转发优化开发方案（v2）

> 修订说明：本 v2 方案吸收了 [SOCKS5 网关转发优化方案审计报告](../audits/SOCKS5_GATEWAY_DESIGN_REVIEW.md) 的全部 P1/P2 意见，将路线调整为 **“双线并行 + Go 先行”**：线一推进现有 `sing-box` 网关的零提权排查与网络层调优，线二以 Go 构建可切换 `copy` / `splice(2)` / `cilium/ebpf sockmap` 的透明 SOCKS5 转发原型，替代 v1 的 C++20 + libbpf 方案。

目标是在现有 `cac → net → 上游 SOCKS5 → 目标服务` 链路上，系统性测量并降低网关处理每个请求和每 GiB 流量的成本。首要用户体验指标是**交互请求的首字节延迟，尤其是 DinD 同时拉取镜像时的 P95 和 P99**。

**适用边界（永久天花板）**：Linux `splice(2)` 与 eBPF `sockmap` 的内核态直通优化**仅适用于明文 SOCKS5（及潜在明文 HTTP CONNECT）、IPv4、TCP CONNECT**。仓库支持的其他协议（`shadowsocks`、`vmess`、`vless`、`trojan`、`hysteria2` 及 Mihomo 链式代理）均需用户态加解密或分帧，始终由 `sing-box` 处理。

**当前开发决定（双线并行）**：
- **线一（现有网关零提权验证与优化）**：先在现有 `sing-box` 网关上核查 `auto_redirect` 实际入口路径、`splice(2)` 命中情况、内置 `CAC_NET_TUNING`（BBR）、`GOMEMLIMIT` 与双子网（`cac_lan` / `cac_dind_lan`）QoS 隔离，并补全完整透明网关基线。
- **线二（Go 透明转发原型）**：同步推进基于 Go 的独立透明 SOCKS5 转发原型，在同一代码库内提供 **普通用户态拷贝（C0）**、**Linux `splice(2)` 零拷贝（C1，零提权候选）** 与 **`cilium/ebpf` `sockmap`（D，实验性内核转发）** 三种可切换模式，量化每种机制的独立增量收益与工程代价。

---

## 现状、安全基线与测量边界

当前 `net` 网关容器使用 `sing-box 1.12.14` 的 `system` 栈、`tun0` 与 `auto_redirect: true` 处理入口，同时承担 LAN/DinD DNS 劫持、TLS/HTTP 协议嗅探、域名关键词直连分流、私有/链路本地地址策略与外部 SSH 转发。相关实现见 [网关入口](../../docker/net-entrypoint.sh)、[路由生成器](../../docker/lib/singbox.py)、[Compose](../../docker/docker-compose.yml) 与 [DinD 网络覆盖](../../docker/docker-compose.dind.yml)。

**现有安全与资源基线（不可静默回退）**：
- `net` 已在 v0.2.5 安全加固后移除 `privileged: true`，仅保留 `NET_ADMIN`、`NET_RAW`、`/dev/net/tun` 与 Docker 默认 seccomp（[docker-compose.yml](../../docker/docker-compose.yml#L11-L19)）。
- 资源硬上限为 `mem_limit: 512m`、`pids_limit: 512`（[docker-compose.yml](../../docker/docker-compose.yml#L9-L10)）。
- 网关通过 `table inet cac_killswitch`（`forward` 链默认 drop，仅放行 `tun0`）和 `table ip6 cac_block_v6` 维持 fail-closed，但注意 `cac_killswitch` **不覆盖网关本机 `output` 流量**（[net-entrypoint.sh](../../docker/net-entrypoint.sh#L90-L103)）。
- Compose 健康检查、`_dk_wait_net_ready`、`cac docker net status`/`check` 和入口 watchdog 现已解耦为统一运行态状态契约（`/run/cac-net/status.json` + `/usr/local/bin/net-entrypoint.sh --healthcheck`），不再硬编码强依赖 `tun0` 与 `pgrep -x sing-box`（同时保留 `/run/cac-net/ready` 与旧版镜像回退兼容；见 [docker-compose.yml](../../docker/docker-compose.yml#L65-L70)、[cmd_docker_runtime.sh](../../src/cmd_docker_runtime.sh#L1480-L1500)、[net-entrypoint.sh](../../docker/net-entrypoint.sh#L6-L65)）。

### 2026-12-11 既有回环基准验证（历史记录）

在 OrbStack arm64 工作站经实际网关访问 Anthropic 和 OpenAI 的未认证 `/v1/models`，每家 1 轮预热、5 轮正式测试，每轮在同一 curl 进程内连续请求两次（24 条响应均为预期 HTTP/2 401）。新建与复用连接的首字节中位数分别为：Anthropic `860 ms` / `261 ms`，OpenAI `862 ms` / `261 ms`。

为分离公网波动，在仅有回环接口的独立网络命名空间内对比显式 SOCKS5 与叠加 `sing-box 1.12.14`（TCP `direct` 入站 + 协议嗅探 + SOCKS5 出站）访问同 TLS 服务 256 字节响应的 HTTP/1.1 耗时（预热后 5 轮交替，每工况 125 条新建 / 1,000 条复用；后台下载限速 16 MiB/s），合并正式样本的首字节 P95 如下：

| 工况 | 显式 SOCKS5 | 加 sing-box | 差值 |
|---|---:|---:|---:|
| 空载，新建 | 3.950 ms | 4.243 ms | +0.293 ms |
| 空载，复用 | 0.683 ms | 0.826 ms | +0.143 ms |
| 后台下载，新建 | 2.888 ms | 3.364 ms | +0.476 ms |
| 后台下载，复用 | 0.714 ms | 0.822 ms | +0.108 ms |

256 MiB 单流吞吐 5 轮中位数为显式 SOCKS5 `2,985 MiB/s`、加 `sing-box` `2,751 MiB/s`；`sing-box` 进程 CPU 中位数约 `0.04 CPU 秒/GiB`。复用请求逐轮 P95 差值在两种负载下均低于 `0.22 ms`。本地回环仅覆盖中继阶段，完整 TUN/`auto_redirect`/nftables/虚拟网卡、真实 DinD 镜像拉取和双线方案对照均待宿主机 Docker 拓扑验证。[逐请求 CSV、实验脚本及统计复核说明](benchmarks/socks5-baseline-2026-12-11.zip)

---

## 线一：现有网关零提权验证与优化

在引入任何新权限或新转发进程之前，先查清现有 `sing-box` 网关在真实拓扑下的瓶颈所在，并验证零提权、零新进程的优化空间。

### 1.1 零提权核查与调优项（2026-12-11 源码与内核实证结果）

| 检查/调优项 | 源码/运行态实证结论 | 工程推论与后续动作 |
|---|---|---|
| **`auto_redirect` 实际数据路径** | **已证实绕过 `tun0`**。`sing-box v1.12.14`（`protocol/tun/inbound.go#L241-L268, L427-L434`）在 Linux 下启用 `AutoRedirectMarkMode = true`，且 `autoRedirect.Start()` 失败会直接终止启动（无静默退化）。`sing-tun v0.7.3`（`redirect_nftables.go#L114-L129`、`redirect_server.go#L58-L81`）在 `table inet sing-box` 的 `prerouting` 链将 `cac_lan`/`cac_dind_lan` 的 TCP 流量直接 redirect 到本机 `*net.TCPListener`（裸 `*net.TCPConn`），仅 UDP/ICMP 经 `tun0`。 | TCP 入口本身已是内核原生 TCP socket，不存在“TCP 走 `tun0` 逐包解封”的瓶颈。同时证实共存 TPROXY 必须显式协调 `table inet sing-box` 及 `AutoRedirectInputMark`/`OutputMark`。 |
| **`sing-box` `splice(2)` 命中情况** | **已证实双端均已命中 Linux `splice(2)` 零拷贝**。核查 `sing v0.7.14`：`socks.Client.DialContext`（`protocol/socks/client.go#L116-L144`）同步完成 `ClientHandshake5` 并直接返回裸 `*net.TCPConn`；`route/conn.go#L233-L280` 排空 `sniff` 的 `CachedConn` 后双端解包为裸 `syscall.Conn`，由 `bufio/copy.go#L62-L70` → `bufio/splice_linux.go#L14-L79` 调用 `unix.Splice` 零拷贝转发。 | 1）解释了回环基线中 `sing-box` 吞吐达 `2,751 MiB/s`、CPU 仅 `0.04 CPU·s/GiB` 的原因。<br>2）**发现隐藏开销与内存风险**：`splice_linux.go#L17-L24` 对每条连接的每个方向新建 1 条 `1 MiB` pipe（`unix.Pipe2` + `F_SETPIPE_SZ`）且**不做池化**，每连接额外消耗 4 个 FD、最多 `2 MiB` 内核 pipe 缓冲（计入 `net` `512m` cgroup v2）和每次建连的系统调用开销——这正是线二 Go 原型（Go 标准库 `internal/poll.Splice` 带 pipe `sync.Pool`）可对照的真实差异点。 |
| **`CAC_NET_TUNING` 与 `GOMEMLIMIT`** | **发现真 Bug**：当前非特权容器 `/proc/sys` 为只读挂载（`ro,nosuid,nodev,noexec`），导致 [net-entrypoint.sh](../../docker/net-entrypoint.sh#L119-L138) 中 `apply_net_tuning()` 的所有 `sysctl -w ... 2>/dev/null \|\| true` **全部静默失效**。同时当前 OrbStack Linux 6.6.31 内核 `tcp_available_congestion_control` 仅为 `reno cubic`（未加载 `bbr`）。[docker-compose.yml](../../docker/docker-compose.yml#L9) 已设 `mem_limit: 512m` 但未设 `GOMEMLIMIT`。 | 1）将可安全 namespaced 的参数（`tcp_fastopen`、`tcp_mtu_probing`、`tcp_keepalive_*`）迁至 Compose `sysctls:`（或可选 override），修复静默失效，避免硬编码 `bbr` 导致无 BBR 内核启动失败。<br>2）在 `net` 容器设置 `GOMEMLIMIT=384MiB`，为内核 TCP 缓冲与 `splice` pipe 预留约 `128 MiB` 安全余量。 |
| **双子网交互优先 QoS（防 Bufferbloat）** | **具备零提权实施条件**。[Dockerfile.net](../../docker/Dockerfile.net#L15) 已内置 `iproute2`（`/usr/sbin/tc`），`net` 已有 `CAP_NET_ADMIN`；当前默认网卡 qdisc 为 `noqueue`。由于 `cac`（`192.168.188.0/24`）与 `dind`（`192.168.189.0/24`）已分离不同网卡，DinD 下行拉镜像对应 `net` 在 `cac_dind_lan` 网卡的 **egress**，无需 IFB 即可直接挂 `tbf`/`htb` + `fq_codel`；WAN 口可挂 `fq_codel` 保护交互小流。 | 在宿主机 Docker 环境中实测 `tc qdisc replace` 可用内核模块（`sch_fq_codel`/`sch_tbf`/`sch_htb`），优先验证“DinD 拉镜像时保护 `cac` 交互 P95/P99”的效果；不支持的内核自动优雅跳过。 |

### 1.2 隔离测试拓扑与数据口径

在宿主 Docker 创建独立 Compose 测试项目，将源站置于仅测试上游可达的网络，使用固定测试域名与测试 CA，确保各组指向相同目标并经由同一 SOCKS5 上游。

| 路径 | 测试接线 | 回答的问题 |
|---|---|---|
| **A 显式 SOCKS5** | 基准客户端显式连接测试 SOCKS5 上游 | 同一目标与上游的端到端基线是多少？ |
| **B 现有网关（及 B+ 线一调优）** | 客户端仅接测试 LAN，以测试版 `net` 为默认网关，使用仓库生成的 TUN/`auto_redirect`/DNS/防火墙配置 | 完整透明网关增加了多少延迟与 CPU？线一零提权调优能消除多少？ |
| **C0 / C1 / D（线二 Go 原型）** | 隔离拓扑中使用同一 Go TPROXY 监听器与同一 SOCKS5 握手，切换 `copy` / `splice(2)` / `sockmap` 模式 | `splice(2)` 与 `sockmap` 各自贡献多少增量？相对 B/B+ 是否有净收益？ |

**口径与防作弊校验**：
- 避开现有 `CAC_ALLOW_LAN_CIDRS` 私网直连规则，每轮交叉核对客户端成功数、源站请求数、上游 `CONNECT` 目标与连接数（复用连接仅产生一次 `CONNECT`）；任一对照组零 `CONNECT` 或意外直连则本轮作废。
- 负载覆盖：新连接小请求（256 B HTTPS）、复用连接小请求、定时分块流式小响应、持续双向大流；并在受控后台下载及同镜像摘要/同缓存状态的 DinD 拉取下重复交互测试。
- 预热后交替顺序运行至少 5 轮（P99 工况每轮 ≥ 10,000 次本地请求），报告每轮分位数、配对差值与跨轮波动。
- CPU 以成功传送的应用数据 GiB 为分母，分别采集网关 cgroup CPU、代理进程 CPU、宿主/VM 总 CPU 与软中断增量（分层报告，避免重复相加），记录 CPU 配额、节流时间、镜像版本、内核版本与架构。

---

## 线二：Go 透明 SOCKS5 转发原型（`copy` / `splice(2)` / `sockmap`）

### 2.1 为什么先用 Go（而非 C++20）

1. **零提权内核零拷贝基线**：Go 在 Linux 上对两个 `*net.TCPConn` 调用 `io.Copy` 会自动走内核 **`splice(2)`**（经内核 pipe 零拷贝，无需 `CAP_BPF`，无需修改默认 seccomp，天然支持 `CloseWrite()` 半关闭与 TCP 背压）。线二应首先建立 `C0（普通用户态拷贝）` vs `C1（splice(2)）` 对照，再叠加 `D（sockmap）`。
2. **安全边界与工具链统一**：`net` 持有代理凭据并直接解析不可信网络字节，使用内存安全的 Go 避免在仓库引入首个 C++20 网络守护进程（消除 UAF/越界等内存破坏面）；且仓库现有 `sing-box` 与 `cac-clip` 均为 Go，使用 `cilium/ebpf` 编写的 BPF 加载/管理逻辑可直接复用至阶段三 Go 集成，不会因语言割裂造成原型废弃。
3. **本地构建友好**：用户默认从 `~/.cac/source` 本地构建镜像（[cmd_docker_runtime.sh](../../src/cmd_docker_runtime.sh#L193-L224)）。Go + `cilium/ebpf`（支持 `bpf2go` 预编译稳定 UAPI 字节码或轻量构建）无需在用户默认镜像构建链路塞入 `g++` + `libbpf-dev` 重型工具链。
4. **演进逃生门**：只有当实测明确证明 `Go + splice(2)` 与 `Go + sockmap` 的控制面仍受 Go runtime/GC 拖累产生毫秒级尾延迟时，才评估迁移到内存安全的 **Rust（`aya`）**，不采用 C++20。

### 2.2 透明入口、路由无冲突与防自环门禁

在隔离测试网关中，使用 `nftables TPROXY` + 策略路由将指定测试 LAN 到目标的 IPv4 TCP 流量交由 Go 监听器（设置 `IP_TRANSPARENT`；通过 `conn.LocalAddr()` 读取原始目的 IP:Port 并在夹具上核对）。

- **全量路由与防火墙冲突检查**：
  - 启动前必须检查并隔离冲突对象，不仅覆盖现有 SSH 规则（`fwmark 0x1022`）与 WAN 路由表（`100+`）（[net-entrypoint.sh](../../docker/net-entrypoint.sh#L142-L241)），**还必须检查 `sing-box` `auto_route` / `auto_redirect` 创建的 `table inet sing-box`、fwmark 与 `ip rule` 优先级**。
  - 独立测试模式下不混挂冲突规则；共存模式下明确划分 nftables priority 与独立 mark/路由表，安装失败原子回滚本次创建对象。
  - 上游连接由网关本机发起，需验证其出口路由、DNS 解析与回包路径不再次命中 TPROXY 规则。
- **TPROXY 目标黑名单与防自环门禁（强制）**：
  - 接收入站连接后、拨号上游之前，必须拒绝以下目标（直接关闭并计数）：
    1. 网关自身任意网卡 IP（含 `CAC_GATEWAY_IP`、`CAC_DIND_GATEWAY_IP`、WAN IP）与 TPROXY 监听端口；
    2. `127.0.0.0/8`、`0.0.0.0/8`、多播/广播地址；
    3. `169.254.0.0/16`（云元数据/链路本地地址）及未列入允许列表的私有地址（对齐 [singbox.py](../../docker/lib/singbox.py#L205-L208)）；
    4. 上游 SOCKS5 服务器自身 `IP:Port`（防止代理转发自环造成 FD/CPU DoS）。
  - 网关本机 `output` 侧若需 fail-closed 保证，需配合专用 fwmark/UID 或目标白名单校验，防止异常回退造成直出泄露。

### 2.3 SOCKS5 状态机、凭据卫生与资源预算

| 模块 | 开发细节与完成条件 |
|---|---|
| **URI 与凭据读取** | 兼容仓库全部 3 种 SOCKS5 格式：`ip:port[:user:pass]`（`_parse_compact`）、`socks5[h]://`（`_parse_socks5`）与 `socks://`（`_parse_socks`），见 [protocols.py](../../docker/lib/protocols.py#L78-L152)。**严禁通过命令行参数或进程环境变量传入凭据**，仅从 `0600` 机密文件（`/run/cac-secrets/net.env`）或受控 FD 读取并脱敏日志（对齐 [SECURITY_REVIEW.md](../audits/SECURITY_REVIEW.md#L37-L41) `N1`）。 |
| **上游连接与域名解析** | 复用网关 `capture_named_route` / `host.docker.internal` 语义（[net-entrypoint.sh](../../docker/net-entrypoint.sh#L275-L312)、[config.py](../../docker/lib/config.py#L50-L69)）；外部域名走非阻塞解析并显式指定上游 DNS，不依赖独立模式下可能不存在的 `TUN_DNS`（`172.19.0.2`）。 |
| **RFC 1928 / 1929 握手** | 支持无认证（`0x00`）与用户名密码认证（`0x02`）。严格校验 RFC 1929 用户名/密码长度在 **1–255 字节**（拒绝空值或超长截断）；显式配置认证时拒绝服务端降级到 `0x00`。校验 `CONNECT` 应答版本、状态码、保留位及 `ATYP`（`0x01`/`0x03`/`0x04`）完整绑定地址；处理单字节分片与应答后粘包到达的首批应用字节。单调时钟约束分阶段及握手总截止时间。 |
| **三种可切换转发模式** | **C0（普通拷贝）**：固定缓冲区 `Read`/`Write`（包装掉 `ReaderFrom` 禁用 `splice`），作为基准对照。<br>**C1（`splice(2)` 零拷贝）**：排空任何已预读缓冲后，对双端裸 `*net.TCPConn` 执行内核 `splice(2)`，双向独立传播 `CloseWrite()` 半关闭。<br>**D（`cilium/ebpf` `sockmap`）**：握手成功后通过 `SOCKHASH` + `SK_SKB verdict` 在内核重定向，受 2.4 节硬性门槛约束。 |
| **512 MiB 内存与 FD 预算** | 按 `net` 容器 `mem_limit: 512m`、`pids_limit: 512` 量化上限：启动时检查 `RLIMIT_NOFILE`，按“每活跃会话 2 个 TCP socket + 内核 `rmem`/`wmem`（计入 cgroup v2）+ 用户态/BPF map 预算”设定显式最大并发连接数（如默认 512–1,024 可配）；超限时对新连接快速拒绝并计数，不拖垮存量会话。 |

### 2.4 eBPF `sockmap`（模式 D）的硬性内核正确性门槛

模式 D 必须逐项闭环以下三类 Linux `sockmap` 经典缺陷，并通过故障夹具逐字节校验（零丢失、零重复、零乱序、零死锁）：

1. **预到达数据的防死锁与顺序协议**：
   - 场景：客户端在网关执行 SOCKS5 握手期间已发送完整 TLS `ClientHello` 并停等响应；同时服务端可能在 `CONNECT` 应答同一 TCP 段内粘包发送欢迎语。
   - 约束：
     - **先写清所有用户态已读字节**（例如应答粘包尾部字节），绝不允许用户态 `Write` 与内核 `SK_SKB` 重定向并发写入同一对端 socket。
     - **解决 `sk_receive_queue` 既有数据死锁**：插入 `SOCKHASH` 后，不同 Linux 内核版本对插入前已停留在 `sk_receive_queue` 的数据不会必然重新触发 `sk_data_ready`。原型必须设计并实测确定性交接协议（例如：先完成映射注册与队列状态检测，或在目标内核上验证/显式驱动已排队字节无竞态派发；若当前连接存在无法证明无竞态的预读/队列状态，在取得所有权前直接留在 C1 `splice(2)` 路径，并在指标中如实统计 `sockmap` 实际启用率与回退率）。
2. **半关闭（TCP FIN）与 `sk_psock` backlog 排空同步**：
   - `SK_SKB verdict` **不自动传播 TCP FIN**。
   - 当控制面通过 epoll / `SOCK_OPS` 感知到某方向对端关闭（EOF / `EPOLLRDHUP`）时，**禁止立刻对另一端调用 `shutdown(SHUT_WR)`**——否则会与内核 `sk_psock_backlog` 异步工作队列中尚未发出的在途数据发生竞态，导致尾字节丢失或触发 RST。
   - 原型必须实现确定性的摘除/排空顺序（或在无法安全观察 `psock` 排空的内核上记录限制并执行安全同步/回退策略），并在“客户端发完数据立即 `SHUT_WR`，服务端延迟回包”及“大流半关闭”用例下 100% 校验字节完整性。
3. **慢消费者与重定向失败的流一致性策略**：
   - 当对端发送缓冲满（背压）或 `bpf_sk_redirect_hash()` 失败时：
     - **严禁返回 `SK_DROP`**（会静默丢弃已被本端 TCP ACK 的字节，造成流损坏）；
     - **严禁简单返回 `SK_PASS` 后继续让后续包走内核重定向**（造成包乱序）。
   - 必须明确定义失败处理：在内核可背压重排（`psock` backlog）的前提下保持流序；若发生不可恢复的重定向错误或对端映射失效，执行**原子摘除双向映射并确定性关闭会话清理两端**，同时递增按原因分类的失败计数器。
4. **Go `netpoller` 协同、内核矩阵与测试夹具补齐**：
   - 接入 `sockmap` 时必须通过 `SyscallConn().Control()` 明确管理 FD 与 Go runtime `netpoller` 的生命周期边界，禁止使用引发阻塞模式副作用或双 FD 泄漏的粗放 `File()` 拷贝，并验证连接关闭/重启后 FD、map 条目与代次标识 100% 回收。
   - BPF 程序仅使用稳定 Linux UAPI（`struct __sk_buff` + `BPF_MAP_TYPE_SOCKHASH`），**不强制依赖宿主机 `/sys/kernel/btf/vmlinux`（BTF/CO-RE）**；明确要求 Linux ≥ 5.13，并记录 OrbStack / Docker Desktop / Colima / 原生 Linux（`amd64` 与 `arm64`）实测支持矩阵。
   - **补齐测试夹具**：扩展 [dev-socks5.py](../../tests/dev-socks5.py)（或独立 Go 测试替身），同时修复两项既有缺口——1）`pump`（[L31-L50](../../tests/dev-socks5.py#L31-L50)）支持单向 EOF 后继续反向转发以测试半关闭；2）服务端支持 RFC 1929 用户名密码认证（当前 [L147-L152](../../tests/dev-socks5.py#L147-L152) 仅支持 `NO AUTH`）。故障夹具覆盖：单字节拆分 SOCKS 应答、应答与服务端首包粘包、提前到达 `ClientHello`、同时双向写、慢读端、FIN 后延迟回包、RST、map 满与高频 FD 重用。

---

## 阶段三：准入门槛、安全门禁与生产集成

### 3.1 立项与上线门槛（性能 + 安全双门禁）

1. **性能门槛（须跨轮复现、超过基线波动且无 P99/空载/错误率回归）**：
   - **延迟门槛**：代表性负载（含 DinD 拉镜像背景）和相同吞吐下，交互 P95 同时改善 **≥ 10% 且 ≥ 1 ms**。
   - **CPU 容量门槛（相对 + 绝对双条件）**：每 GiB 网关 CPU 成本降低 **≥ 20%**，**且绝对节省具有工程意义（例如 ≥ 0.05 CPU·s/GiB，或在真实拉镜像工况下可观测降低整机 CPU / cgroup 节流）**——防止在当前 `~0.04 CPU·s/GiB` 的极小基线上因节省 `0.008 CPU·s/GiB` 误触立项。
2. **安全准入门槛**：
   - **零提权方案优先**：线一调优（`auto_redirect` / BBR / QoS / `GOMEMLIMIT`）与 Go `splice(2)`（C1）均不增加容器能力、不放开 seccomp，达标后可直接按常规变更推进。
   - **eBPF 方案（模式 D）额外门禁**：任何在生产 `net` 中请求 `CAP_BPF` 或放开 `bpf(2)` 系统调用的方案，必须先通过独立威胁模型评审，提供**最小自定义 seccomp profile**（严格禁止 `seccomp:unconfined` 与 `privileged: true`），且产品默认关闭、仅显式启用。

### 3.2 生产集成路径与运行态契约

达到门槛后，按侵入度从低到高评估集成路径：

1. **路径 A（首选，零提权）**：将线一验证有效的配置/QoS/网络调优（修复 `CAC_NET_TUNING` 只读 `/proc/sys` 问题、补充 `GOMEMLIMIT`、接入双子网 `tc`/`fq_codel`）合入默认或可选开关；鉴于 `sing-box 1.12.14` 已原生命中 `splice(2)`，仅在实测证明其每连接非池化 `1 MiB` pipe 成为瓶颈时，再评估是否优化 pipe 复用或上游提交。
2. **路径 B（独立 Go 透明后端，可选模式）**：
   - **严格策略等价约束**：由于默认配置 `CAC_DIRECT_DOMAIN_KEYWORDS` 非空（[docker-compose.yml](../../docker/docker-compose.yml#L25)），独立 Go 透明后端只有在**能证明与当前生效策略完全等价**的配置下才允许启用（若启用域名分流，需在独立后端实现等价 SNI/Host 路由且不破坏 2.4 节交接正确性；否则整机自动回退 `sing-box`，禁止仅按 TCP 443 抢流量）。
   - **明文协议限定**：仅当上游为明文 SOCKS5 且非 Mihomo 复杂链时可启用；其他协议自动回退 `sing-box`。
3. **健康检查与运行态契约解耦（已落地）**：
   - 已改造 [docker-compose.yml](../../docker/docker-compose.yml#L65-L70) 健康检查、[cmd_docker_runtime.sh](../../src/cmd_docker_runtime.sh#L1480-L1500) `_dk_wait_net_ready`、[cmd_docker.sh](../../src/cmd_docker.sh#L1228-L1242) 与 [net-entrypoint.sh](../../docker/net-entrypoint.sh#L6-L65) watchdog，由统一状态文件 `/run/cac-net/status.json`（记录 `configured_mode`、`effective_mode`、`backend`、`backend_pid`、`tun_dev`、`killswitch_active`、`ipv6_blocked`、`fallback_reason`、`updated_at`）驱动就绪判断，解除了对 `tun0` 与 `pgrep -x sing-box` 的硬编码耦合。
   - 线二 `cac-ebpf/` 原型已补齐 `--outbound-mark`（`SO_MARK`）/`--outbound-interface`（`SO_BINDTODEVICE`）与 `internal/tproxy/installer.go`（共存 `nftables` TPROXY 安装与原子回滚）；路径 B 正式接入生产 `Dockerfile.net` 仍严格受 3.1 节多容器压测收益与安全威胁模型门禁约束。
   - 启动顺序固定为：先验证 `cac_killswitch`（及 `cac_block_v6`）→ 验证主后端与可选加速自检 → 写入 `/run/cac-net/ready`。加速初始化失败但主后端健康时自动降级并报告原因；出口策略或主后端失效时立即撤销 ready 并退出触发恢复。
   - 严格保持 `SINGBOX_ENABLE=0` 的 SSH-only 语义不变。
   - 回滚演练：关闭加速并执行 `cac docker net restart` 仅重建 `net`，验证 `cac` 保持运行、新连接恢复、旧连接中断可观测且全程受 kill-switch 约束。

### 3.3 策略回归与交付顺序

| 阶段交付 | 评审时必须具备的证据 |
|---|---|
| **1. 线一核查与完整网关基线** | `auto_redirect` 与 `splice(2)` 真实代码/运行态核查结论；A/B 及 B+（BBR/QoS/GC 调优）隔离拓扑、路径证据、逐轮原始数据与结论。 |
| **2. 线二 Go 原型（C0 / C1 `splice(2)`）** | 隔离镜像、TPROXY 冲突检查与目标防自环单测、全 3 种 SOCKS5 URI + RFC 1929 认证 + 故障/半关闭夹具通过记录，以及 C0/C1 相对 B/B+ 的实测对比。 |
| **3. 线二 Go 原型（D `cilium/ebpf sockmap`）** | 仅依赖稳定 UAPI 的 BPF 对象、预到达数据/FIN 排空/慢消费者失败一致性夹具 100% 通过记录；目标内核矩阵（`linux/arm64`、`linux/amd64`）、最小能力与自定义 seccomp 约束、启用率/回退率、延迟与 CPU 增量报告。 |
| **4. 可选生产集成与回归** | 满足 3.1 性能与安全双门禁后的集成补丁/配置、健康检查解耦、表驱动策略回归（覆盖域名关键词与近似误命中、私有/元数据地址、代理/直连 DNS、UDP QUIC/STUN 拒绝、DinD 独立 LAN、上游故障与多协议自动回退）及仅重建 `net` 的回滚演练记录。 |

生产接入点涉及 [网关镜像](../../docker/Dockerfile.net)、[网关入口](../../docker/net-entrypoint.sh)、[运行状态与重启](../../src/cmd_docker_runtime.sh)、[CLI 诊断](../../src/cmd_docker.sh) 与 [Docker 集成测试](../../scripts/integration-docker.sh)。发布前分别记录 `linux/arm64` 与 `linux/amd64` 的验证结果。
