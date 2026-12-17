# 设计方案：工作站内 Agent 安全使用 Docker（隔离 DinD Sidecar · v2 修订版）

> 状态：**已实施（v0.2.26+ 默认启用 `CAC_ENABLE_DIND=1`；v0.2.31 合并为多阶段 `docker/Dockerfile`）**
> 适用范围：`cac-docker-claude` 硬隔离运行时（`net` + `cac` + 默认开启的隔离 `dind` Sidecar）
> 相关文档：[项目总览](../../README.md) · [Codex 审计报告](../audits/DIND_DESIGN_REVIEW.md) · [安全代码审计](../audits/SECURITY_REVIEW.md)

---

## 1. 背景与目标

在 `cac-docker-claude` 工作站内，AI Agent（Claude Code / Codex / agy）需要执行 `docker build`、`docker run`、`docker compose up`、Testcontainers 及容器集成测试。

直接挂载宿主机 `/var/run/docker.sock` 等同于将宿主机 root 权限交给容器内 Agent，因此本方案采用**隔离第三容器 DinD Sidecar**（自 v0.2.26 起默认启用 `CAC_ENABLE_DIND=1`，可随时执行 `cac docker dind off` 关闭），并吸收了 [Codex 架构安全审计](../audits/DIND_DESIGN_REVIEW.md) 的全部核心改进建议：

1. **宿主机 Docker 与代理网关彻底不可见**：Agent 仅连接专属于当前工作站的独立 `dockerd`，与宿主机 `/var/run/docker.sock` 物理断开，无法看到宿主机容器或 `boris-net`。
2. **专用 Unix socket 目录卷（替代 mTLS 证书卷）**：`cac` 与 `dind` 之间通过仅承载 `docker.sock` 的独立目录卷（`/run/cac-dind`，`0750`、`root:<CAC_FAKE_GID>`，`docker.sock` 为 `0660`）通信；消除 mTLS 卷根路径错误、CA/Server 私钥泄露风险、重启 inode 失效及主容器 `/etc/resolv.conf` 覆写导致 DNS 解析失败的问题。
3. **受信内置只读 CLI（替代共享卷分发 CLI）**：基础工作站镜像（`docker/Dockerfile` 的 `base-system` 阶段）直接内置固定版本的官方静态 `docker:27.5.1-cli`（含 `docker-compose`、`docker-buildx` 插件，关闭 DinD 时无 daemon 也无 socket），选装 C++ 目标阶段（`docker/Dockerfile` 的 `workstation-cpp`）自动继承，彻底阻断 `dind` 执行端篡改客户端二进制的反向提权路径，且避免镜像组合爆炸。
4. **独立 `internal: true` 内网 `cac_dind_lan`（替代与 `cac` 共用 `cac_lan`）**：`dind` 接入独立隔离网段 `cac_dind_lan`（默认 `192.168.189.0/24`，仅对接 `net` 网关 `192.168.189.2`），不与 `cac` 共用二层网桥；所有 `docker pull` / `docker build` / 子容器流量经由 `net` 网关的 `sing-box` TUN 路由并受 `nftables` kill-switch 约束。
5. **最小宿主机文件边界**：`dind` **仅挂载 `${CAC_WORKSPACE_HOST}:/workspace`**（支持可选只读模式 `CAC_DIND_WORKSPACE_RO=1`），不挂载宿主机 `/`、`$HOME`、容器 `/home`、`/root`、`.secrets` 或 `cac docker mount` 额外目录；启动时额外检查并警告工作区内可见敏感目录（如 `docker/.secrets`）。
6. **双模式明确边界 + 宿主侧真实校验**：支持 `privileged`（macOS 默认，借助 OrbStack / Docker Desktop 外层 Linux VM 隔离）与 `rootless`（非特权 user namespace；原生 Linux 宿主机需显式确认才允许 `privileged`）；`cac docker check` 拆分「宿主侧 `docker inspect` 强校验 + 容器内 CLI 可用性检查」。

### 非目标（Non-Goals）

- 不与宿主机共享 `/var/lib/docker` 镜像缓存。
- 不使用「宿主机 `docker.sock` + HTTP API 过滤代理」。
- 不宣称共享内核上的 `privileged` DinD 等价于硬件 VM 级多租户隔离（高敏不可信任务应使用独立 VM）。

---

## 2. 总体架构

启用 `CAC_ENABLE_DIND=1` 后，Compose 栈扩展为三容器 + 双隔离内网：

```mermaid
flowchart TD
    Internet["Internet / Proxy Exit"]
    Net["net (boris-net 代理网关)\ncac_lan: 192.168.188.2\ncac_dind_lan: 192.168.189.2\nsing-box TUN + 双 LAN DNS + Kill-Switch"]
    LanMain["cac_lan (internal: true, IPv6 off)\n192.168.188.0/24"]
    LanDind["cac_dind_lan (internal: true, IPv6 off)\n192.168.189.0/24"]
    Main["cac (boris-main 工作站)\n192.168.188.10\n- 基础镜像预装只读 docker/compose/buildx CLI\n- DOCKER_HOST=unix:///run/cac-dind/docker.sock\n- /etc/hosts 写入 192.168.189.20 dind"]
    Sock["专用 Unix socket 目录卷\ncac_dind_sock -> /run/cac-dind\n(0750, docker.sock 0660 GID=CAC_FAKE_GID)"]
    DinD["dind (boris-dind 独立引擎)\n192.168.189.20\n- 独立 dockerd + 内部子网 172.26.0.0/16\n- 仅挂 /workspace + 独立缓存卷\n- 默认路由与 DNS -> 192.168.189.2"]
    Sub["Agent 启动的子容器\n172.26.x.x -> MASQUERADE -> 192.168.189.20"]

    Internet <--> Net
    Net <--> LanMain
    Net <--> LanDind
    LanMain <--> Main
    LanDind <--> DinD
    Main -- "Unix Socket" --> Sock
    Sock -- "Unix Socket" --> DinD
    DinD <--> Sub
```

### IP 与网络规划

| 实体 / 网络 | 默认地址 / 网段 | 环境变量覆盖 | 说明 |
| --- | --- | --- | --- |
| 工作站内网 `cac_lan` | `192.168.188.0/24` | `CAC_LAN_SUBNET` | `internal: true`，仅 `net` + `cac` |
| DinD 独立内网 `cac_dind_lan` | `192.168.189.0/24` | `CAC_DIND_LAN_SUBNET` | `internal: true`，仅 `net` + `dind`，与 `cac` 二层隔离 |
| `net` 网关（DinD 侧） | `192.168.189.2` | `CAC_DIND_GATEWAY_IP` | DinD 默认路由与独立 `dns-in-dind` (`:53`) |
| `dind` 引擎 | `192.168.189.20` | `CAC_DIND_IP` | 仅接 `cac_dind_lan`，工作站 `/etc/hosts` 映射 `dind` |
| `dind` 默认 bridge (`docker0`) | `172.26.0.1/16` | `CAC_DIND_BIP` | 避开 `cac_lan`、`cac_dind_lan`、`tun0`、OrbStack |
| `dind` 自定义网络池 | `172.27.0.0/16` (`/24`) | `CAC_DIND_POOL_BASE` | 供 `docker compose` / `docker network create` 分配 |

---

## 3. 安全边界与双模式策略

### 3.1 运行模式对比（`CAC_DIND_MODE`）

| 维度 | `privileged`（macOS 默认） | `rootless`（原生 Linux 默认） |
| --- | --- | --- |
| 基础镜像 | `docker:27-dind` | `docker:27-dind-rootless` |
| 权限边界 | `dind` 容器 `privileged: true`（`cac` 与 `net` 不加特权）；**macOS（OrbStack / Docker Desktop）** 具备外层 Linux VM 边界（同 VM 隔离，非独立 VM）；**原生 Linux** 共享宿主机内核，CLI 强制提示并要求显式确认（`--allow-linux-privileged` 或 `CAC_DIND_ALLOW_LINUX_PRIVILEGED=1`） | 非特权 user namespace（需宿主机支持 unprivileged userns + `seccomp=unconfined` + `apparmor=unconfined` + `/dev/fuse`；由短时 root init 配置路由后通过 `su-exec` 降权至 `rootless` UID `1000` 运行） |
| 独立数据卷 | `cac_dind_data` -> `/var/lib/docker` | `cac_dind_rootless_data` -> `/home/rootless/.local/share/docker`（与 `privileged` 严格分离，避免属主损坏） |
| 兼容性 | 100%（原生 `overlay2`、BuildKit、Compose、Testcontainers、嵌套特权/TUN 集成测试） | 常规 `build`/`run`/`compose`；不支持子容器 `--privileged` 或 `/dev/net/tun` |

### 3.2 关键安全改进（针对 Codex 审计 P1-1 ~ P1-8）

| 审计项 | 修订措施 |
| --- | --- |
| **P1-1 特权边界** | 文档与 CLI 如实标注同 VM 边界；原生 Linux 开启 `privileged` 需显式确认，推荐 `rootless` 或独立 VM |
| **P1-2 mTLS 卷漏洞** | 全面替换为专用 Unix socket 目录卷 `/run/cac-dind`（`0750`，`docker.sock` `0660`，仅授权 `CAC_FAKE_GID`），无 TCP 端口与证书卷 |
| **P1-3 同桥二层暴露** | 新增独立 `internal: true` 网络 `cac_dind_lan`，`dind` 不加入 `cac_lan`；工作站访问 `dind:<port>` 经由 `net` 网关 `cac_killswitch` 严格限定的单向有状态转发规则（`cac -> dind` 放行，回包仅 `ct state established,related`），`dind` 侧不可向工作站发起新连接，且网关 `input` 链阻断 `cac_dind_lan`/`cac_lan` 访问网关外部 SSH 转发端口（22） |
| **P1-4/P1-5 网关规则与 DNS/ARP** | `net` 网关同时为 `cac_dind_lan` 提供 `route_exclude_address`、`dns-in-dind`、`nft` 放行与 GARP 广播；`cac` 侧由 `entrypoint.sh` 将 `192.168.189.20 dind` 写入 `/etc/hosts`（不依赖被覆写的 `/etc/resolv.conf`，且有意不写入 `boris-dind` 以避免容器名痕迹暴露） |
| **P1-6 CLI 卷反向提权** | 移除共享 CLI 卷；改为在基础工作站镜像 `docker/Dockerfile` 中直接预装只读固定版本 `docker:27-cli`（含 Compose/Buildx） |
| **P1-7 `/workspace` 敏感文件** | 启动 `dind` 前扫描工作区是否存在高敏目录（如 `docker/.secrets`）并告警；支持 `CAC_DIND_WORKSPACE_RO=1` 只读绑定模式 |
| **P1-8 检查可信度** | 宿主机 `_dk_cmd_check` 通过 `docker inspect` 强验证 `boris-dind` 的网络（仅 `cac_dind_lan`）、挂载源（仅 `/workspace` + 声明卷）、无宿主机 `docker.sock`；容器内 `cac-check` 仅检验客户端与 daemon 连通性及隔离自检 |

---

## 4. 状态模型与生命周期

将“隔离状态”明确拆分为两个可核对状态（自 v0.2.26 起，只读 `docker:27-cli` / Compose / Buildx 已常驻基础工作站镜像以合并镜像矩阵，未启用或关闭 DinD 时不存在任何 Docker daemon、socket 或 `DOCKER_HOST` 执行端点）：
- **未启用（`CAC_ENABLE_DIND=0`）**：无 `dind` 容器、无 `/run/cac-dind/docker.sock`、无 `DOCKER_HOST`、无 `cac_dind_*` 卷（仅基础镜像保留只读客户端二进制）。
- **启用后关闭（`cac docker dind off`）**：
  1. 先使用**包含 DinD override 的 Compose 文件列表**停止并删除 `boris-dind` 容器与临时 `cac_dind_sock` 卷（防止先改 `.env` 导致 `dind` 变成孤儿容器）；
  2. 再将 `.env` 设为 `CAC_ENABLE_DIND=0`；
  3. 重建 `cac` 撤销 `/run/cac-dind/docker.sock` 与 `DOCKER_HOST` 执行端点；保留镜像缓存卷 `cac_dind_data` / `cac_dind_rootless_data` 并明确提示占用状态（需要彻底清除时执行 `cac docker dind off --purge-data` 或 `cac docker destroy --purge-dind-data`）。

---

## 5. CLI 命令与配置项

### `.env` 配置项
- `CAC_ENABLE_DIND=1`（默认启用；设 `0` 或运行 `cac docker dind off` 关闭）
- `CAC_DIND_MODE=`（留空按宿主机自动选择：macOS VM 默认 `privileged`，原生 Linux 默认 `rootless`；可显式设为 `privileged` | `rootless`）
- `CAC_DIND_ALLOW_LINUX_PRIVILEGED=0`（原生 Linux 使用 `privileged` 需显式置 `1` 或传 `--allow-linux-privileged`）
- `CAC_DIND_WORKSPACE_RO=0`（设 `1` 使 `/workspace` 以只读挂入 `dind`）
- `CAC_DIND_CONTAINER_NAME=boris-dind`
- `CAC_DIND_LAN_SUBNET=192.168.189.0/24`
- `CAC_DIND_GATEWAY_IP=192.168.189.2`
- `CAC_DIND_IP=192.168.189.20`
- `CAC_DIND_MEM_LIMIT=4g`、`CAC_DIND_PIDS_LIMIT=1024`
- `CAC_DIND_BIP=172.26.0.1/16`、`CAC_DIND_POOL_BASE=172.27.0.0/16`

### CLI 子命令（`src/cmd_docker_dind.sh`）
- `cac docker dind on [--mode privileged|rootless] [--ro|--rw] [--allow-linux-privileged]`
- `cac docker dind off [--purge-data]`
- `cac docker dind status`
- `cac docker dind logs`
- `cac docker dind prune [--all]`
- `cac docker logs [main|net|dind]`
- `cac docker status` / `cac docker check` / `cac docker destroy [--purge-dind-data]` 自动联动 `dind`（默认 `destroy` 保留 DinD 持久化数据卷，需显式 `--purge-dind-data` 并单独确认后删除）

---

## 6. 验收与测试清单

1. **单元测试（`tests/test_dind.py`、`tests/test_protocols_and_singbox.py`、`tests/test_mihomo_converter.py`）**：
   - `singbox.py` / `mihomo.py` / `net-entrypoint.sh` 对 `cac_dind_lan`（`route_exclude_address`、`dns-in-dind`、`192.168.189.20/32` 路由）的生成与隔离验证。
   - `_dk_compose_files` 在 `CAC_ENABLE_DIND=0` 与 `CAC_ENABLE_DIND=1`（`privileged` / `rootless`）下的正确组合与零侵入回归。
   - `cac docker dind on/off/status` 生命周期、Linux `privileged` 防护门禁、敏感工作区告警、关闭顺序（先停删 `dind` 再切配置）验证。
   - `docker/cac-check` 中 `check_dind` 单元测试（正常隔离、误挂 `/var/run/docker.sock`、可见宿主机容器名必 FAIL）。
   - `docker/Dockerfile` 仍保证零 `docker.io` / `docker-real`（现有 `test_shell_modules.sh` 断言 100% 保持）。
2. **语法与版本同步**：`scripts/validate.sh`（Shell 语法、Python 全部单测、帮助输出校验）与 `.github/workflows/ci.yml` / `docker.yml` 同步更新。
