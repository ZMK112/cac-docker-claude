# SOCKS5 网关转发优化方案审计报告

> 审计对象：[docs/design/SOCKS5_GATEWAY_PERFORMANCE.md](../design/SOCKS5_GATEWAY_PERFORMANCE.md)（v1 草案）
> 审计方式：对照仓库当前实现与安全基线的静态架构与安全审计（未执行基准测试）
> 状态：**核心 P1/P2 建议已采纳并合入 v2 开发方案（双线并行 + Go 先行）**

## 核心结论

v1 草案在工程方法上较为克制：明确要求先度量再立项、如实记录回环对照中 `sing-box` 仅增加约 `0.1 ms` 的基线数据，并识别出了 socket 交接原子性、策略等价与回滚演练等关键问题。

但 v1 草案阶段二、三的 **`TPROXY + C++20 + eBPF sockmap`** 架构路线存在多项阻断级（P1）安全边界回退、Linux 内核机制缺口、与 `sing-box 1.12.14` 真实代码路径不匹配以及投入产出失衡的问题。

**推荐修订方向**：
1. **双线并行推进**：将“现有网关零提权排查与调优（`auto_redirect` 实际路径、`splice(2)` 命中核查、`CAC_NET_TUNING` BBR、`cac_lan` / `cac_dind_lan` 双子网 QoS 与 `GOMEMLIMIT`）”与“独立透明转发原型”并行立项。
2. **原型改由 Go 先行**：用 Go 替代 C++20 构建统一原型，支持普通拷贝（C0）、Linux `splice(2)` 零拷贝（C1，零提权候选）与 `cilium/ebpf` `sockmap`（D，实验路径）同构对照；兼顾内存安全、与仓库工具链（`sing-box` / `cac-clip`）一致及低本地构建成本。
3. **补齐内核正确性与安全门禁**：前置闭环 `sockmap` 的预到达数据防死锁、半关闭（FIN）与 `psock` backlog 同步、重定向失败一致性、TPROXY 防自环/目标黑名单；生产启用 `CAP_BPF` 必须附带威胁模型评审与最小自定义 seccomp profile。
4. **修正阶段三立项门槛**：为 CPU 收益增加绝对节省下限，避免在 `~0.04 CPU·s/GiB` 的极小基线上误触立项，并明确协议覆盖边界与健康检查解耦方案。

## P1 阻断项与处置状态

| 编号 | 问题摘要 | 依据与影响 | 处置状态（v2 方案） |
| --- | --- | --- | --- |
| **P1-1** | `sockmap` 迫使已收敛权限的 `net` 容器重新提权，扩大内核攻击面 | 当前 [docker-compose.yml](../../docker/docker-compose.yml#L11-L19) 已落实 [SECURITY_REVIEW.md](SECURITY_REVIEW.md#L17-L21) `A2`，移除 `privileged: true`，仅保留 `NET_ADMIN` + `NET_RAW` 与默认 seccomp。加载 `BPF_PROG_TYPE_SK_SKB` 需 `CAP_BPF` 并放开默认 seccomp 对 `bpf(2)` 的拦截，在持有代理凭据且暴露于外网/工作站流量的网关边界引入 eBPF verifier 攻击面。 | 已修订：将零提权路径（线一调优 + Go `splice(2)`）列为首选；eBPF 模式默认关闭，生产准入强制要求独立威胁模型评审与最小自定义 seccomp profile（禁止 `seccomp:unconfined` / `privileged: true`）。 |
| **P1-2** | `SK_SKB verdict` 的三类核心内核正确性问题未闭环 | 1) `SK_SKB` 不自动传播 TCP FIN，用户态收到 `EPOLLRDHUP` 后直接 `shutdown(peer, SHUT_WR)` 会与内核 `sk_psock` 异步 backlog 竞态截断在途数据；2) 客户端在 SOCKS5 握手期提前发完 `ClientHello` 进入 `sk_receive_queue` 后再 `map_update` 可能导致不再触发 `sk_data_ready` 而握手死锁，或与用户态预读数据交错乱序；3) 慢消费者/重定向失败时 `SK_DROP` 会静默丢弃已 ACK 字节、`SK_PASS` 会破坏后续包顺序。 | 已修订：在 v2 模式 D 验收中将三类问题拆为显式设计约束与强制故障夹具（预到达数据排空/触发协议、FIN 与 `psock` 排空同步、失败时原子摘除映射并保持流序一致或确定性关闭）。 |
| **P1-3** | 阶段三 `sing-box 1.12.14` 挂接前提低估了入站缓存、Go `netpoller` 生命周期及构建成本（线一源码实证后进一步精化） | 经线一核查 `sing-box v1.12.14` + `sing v0.7.14` 源码确认：`socks.Client.DialContext` 会同步完成 `ClientHandshake5` 并返回裸 `*net.TCPConn`，且 `sing-box` 在排空 `sniff` 的 `CachedConn` 后**已自动走 Linux `splice(2)` 零拷贝**（`bufio/splice_linux.go`）；因此“在 `route/conn.go` 挂接 `sockmap`”不仅要处理入站 `CachedConn` 预读、Go `netpoller` FD 生命周期竞争，以及破坏 [Dockerfile.net](../../docker/Dockerfile.net#L21-L24) 轻量预编译分发的问题，其相对原生 `splice(2)` 的增量空间也远小于假设。 | 已修订：以 `sing-box` 实际已命中 `splice(2)` 为基线重新评估收益，并明确任何接管都必须在 `CachedConn` 排空且管好 Go `netpoller` 边界后进行。 |
| **P1-4** | 独立 TPROXY 后端在默认配置下无法策略等价，且遗漏与 `sing-box` 路由冲突及自环防护 | [docker-compose.yml](../../docker/docker-compose.yml#L25) 默认 `CAC_DIRECT_DOMAIN_KEYWORDS` 非空，且 [singbox.py](../../docker/lib/singbox.py#L195-L210) 包含私网白名单/拒绝与 UDP 拒绝规则，纯 IP TPROXY 在默认配置下无法等价；v1 仅排查 SSH `0x1022` 与 WAN 表 `100+`（[net-entrypoint.sh](../../docker/net-entrypoint.sh#L142-L241)），漏掉与 `table inet sing-box` 的冲突；且 `cac_killswitch` 仅覆 `forward` 链（[net-entrypoint.sh](../../docker/net-entrypoint.sh#L90-L99)），缺少对目标为网关自身/监听口/回环/元数据/上游代理自身的防自环与拒绝校验。 | 已修订：补齐与 `table inet sing-box` 的冲突检查、TPROXY 目标黑名单与防自环门禁，明确仅在可证明策略等价的配置启用独立后端，否则回退 `sing-box`。 |
| **P1-5** | 优化手段与核心痛点错配、跳过零提权方案，且 CPU 立项门槛缺少绝对下限 | 首要指标“拉镜像时交互 P95/P99”在已隔离的 `cac_lan` / `cac_dind_lan` 双子网下（[docker-compose.dind.yml](../../docker/docker-compose.dind.yml#L67-L73)）更可能受出口排队、Bufferbloat 或 Go GC 影响，而 `sockmap` 无法加速新建连接且可能加剧大流排队；v1 跳过了 Linux `splice(2)`、`auto_redirect` 核查与已内置 `CAC_NET_TUNING`（[net-entrypoint.sh](../../docker/net-entrypoint.sh#L119-L140)）；且“每 GiB CPU 降 ≥20%”在 `~0.04 CPU·s/GiB` 基线上仅省 `0.008 CPU·s/GiB`，容易误触立项。 | 已修订：新增“线一”零提权验证与双子网 QoS/BBR/`splice(2)` 排查；为 CPU 立项门槛增加绝对节省下限与整机可观测条件。 |

## P2 问题与处置状态

- **P2-1 语言割裂、内存安全倒退与本地构建成本**：v1 在持有凭据的网关边界引入仓库首个 C++20 网络守护进程，既引入 UAF/越界等内存安全风险，又与阶段三 Go 集成路线语言割裂，且拖慢默认本地构建（[cmd_docker_runtime.sh](../../src/cmd_docker_runtime.sh#L193-L224)）。**已修订**：线二原型改用 Go（`io.Copy` 走 `splice(2)` + `cilium/ebpf`），仅在实测证明 Go runtime 成为瓶颈时才评估 Rust（`aya`）。
- **P2-2 协议覆盖天花板未明示**：`sockmap` 与 `splice(2)` 直通仅适用于明文 SOCKS5（及潜在明文 HTTP CONNECT），对仓库支持的 `shadowsocks`/`vmess`/`vless`/`trojan`/`hysteria2` 及 Mihomo 链式代理（[singbox.py](../../docker/lib/singbox.py#L419-L427)）永久不适用。**已修订**：在 v2 方案开头明确标注永久适用边界。
- **P2-3 代理解析入口、凭据卫生、512 MiB 预算与测试夹具缺口**：
  - [protocols.py](../../docker/lib/protocols.py#L78-L152) 解析 SOCKS5 有三个入口（`_parse_compact`、`_parse_socks5`、`_parse_socks`），v1 仅链接了 L95；
  - 缺少 RFC 1929 用户名/密码 1–255 字节校验及禁止通过 CLI 参数/环境变量传密的约束（对齐 `N1`）；
  - 未按 [docker-compose.yml](../../docker/docker-compose.yml#L9-L10) 的 `mem_limit: 512m`、`pids_limit: 512` 量化并发连接、FD、cgroup v2 内核缓冲与 BPF map 预算；
  - [dev-socks5.py](../../tests/dev-socks5.py#L31-L50)、[L147-L152](../../tests/dev-socks5.py#L147-L152) 不仅 `pump` 缺少半关闭，服务端也尚不支持 RFC 1929 用户名密码认证。
  **已修订**：均已在 v2 方案中补全并列入原型验收清单。
- **P2-4 内核版本/BTF 兼容性与健康检查强耦合**：`BPF_SK_SKB_VERDICT` 需 Linux ≥ 5.13 且跨内核存在 `psock` 行为差异，未明确避免强依赖宿主机 BTF；[docker-compose.yml](../../docker/docker-compose.yml#L60-L65)、[cmd_docker_runtime.sh](../../src/cmd_docker_runtime.sh#L740-L757) 与 [net-entrypoint.sh](../../docker/net-entrypoint.sh#L561-L581) 的健康检查/等待/守护循环均硬编码 `tun0` 与 `sing-box`。**已修订**：v2 明确要求 BPF 程序仅使用稳定 UAPI、记录目标内核矩阵，并把健康检查与运行态契约改造纳入交付项。
