# DinD 隔离设计安全审计（Codex）

> 审计对象：[docs/design/DIND_ISOLATION.md](../design/DIND_ISOLATION.md)（v1 草案，基线 `e1c034e`）
> 审计工具：OpenAI Codex (`codex exec -s read-only`)
> 状态：**核心 P1/P2 建议已采纳并合入 v2 设计方案**

## 核心结论

独立 `dockerd` 能隔离宿主 Docker 的 API 与对象列表，但 v1 草案在控制面（mTLS 共享卷）、CLI 分发（`dind` 可写共享卷）、网络拓扑（与 `cac` 共用 `cac_lan`）、DNS 别名（与主容器覆写 `/etc/resolv.conf` 冲突）及特权边界表述上存在明显缺陷。

**推荐修订方向**：
1. 保持默认关闭；启用时使用**每工作区专用 Unix socket 目录卷**替代 mTLS 证书卷。
2. 由受信构建预装 `docker` / `compose` / `buildx` CLI 至独立工作站镜像变体，取消由 `dind` 往共享卷写入 CLI。
3. 为 `dind` 分配独立 `internal: true` 内网 `cac_dind_lan`，不与 `cac` 共用二层网桥。
4. 如实标注 `privileged` 在 macOS（同 VM 边界）与原生 Linux（共享宿主内核）上的差异，原生 Linux 启用 `privileged` 须显式确认，并提供 `rootless` 模式与独立数据卷。
5. 将隔离验收从容器内自证拆分为「宿主机 `docker inspect` 强校验 + 容器内 CLI 可用性探测」。

## P1 阻断项与处置状态

| 编号 | 问题摘要 | 处置状态（v2 方案） |
| --- | --- | --- |
| **P1-1** | 完整 Docker API 扩大特权 DinD 的信任边界；原生 Linux 共享内核，macOS OrbStack 属同 VM 边界 | 已修订：文档明确边界；原生 Linux 开启 `privileged` 增加显式确认门禁；保留 `rootless` 选项 |
| **P1-2** | mTLS 同卷挂载 `dind:/certs` 与 `cac:/certs/client` 导致挂载到卷根（路径错且暴露 CA/Server 私钥），`0644` 权限过宽 | 已修订：同机/同 VM 改用专用 Unix socket 目录卷 `/run/cac-dind`（`0750`、`docker.sock` `0660` 仅授权 `CAC_FAKE_GID`） |
| **P1-3** | `dind` 与 `cac` 共用 `cac_lan` 二层网桥，绕过网关 `forward` 过滤链 | 已修订：为 `dind` 新增独立 `internal: true` 内网 `cac_dind_lan`（`192.168.189.0/24`）专门对接 `net` 网关 |
| **P1-4** | `sing-box` 默认允许 RFC1918/Tailscale 直连，`forward` kill-switch 不覆盖网关本机 `OUTPUT` | 已修订：明确 `cac_dind_lan` 仅经 `net` 出网，保持 `169.254.0.0/16` 始终拒绝，文档如实说明兼容直连策略 |
| **P1-5** | 主容器覆写 `/etc/resolv.conf` 导致 Compose DNS `dind` 别名不可解析；GARP 仅覆盖 `cac_lan` | 已修订：工作站 `/etc/hosts` 显式写入 `dind` IP；`net-entrypoint.sh` 同时在 `cac_dind_lan` 广播 GARP 并监听 `dns-in-dind` |
| **P1-6** | `dind` 可写 `/opt/cac-dind-bin` 卷再由 `cac` 执行，存在反向篡改客户端二进制风险 | 已修订：移除 CLI 共享卷，改用受信只读镜像变体 `docker/Dockerfile.cac-dind` 预装 `docker:27-cli` |
| **P1-7** | live-bind `/workspace` 可能把仓库内敏感目录（如 `docker/.secrets`）带入 `dind` | 已修订：启动前检测并告警工作区敏感路径，提供可选只读挂载开关 `CAC_DIND_WORKSPACE_RO=1` |
| **P1-8** | 容器内 `cac-check` 仅凭名称和版本输出容易把 API 可用误报为隔离成功 | 已修订：宿主机 `_dk_cmd_check` 通过 `docker inspect` 强核验网络、挂载与 socket 隔离，容器内负责可用性验证 |

## P2 问题与处置状态

- **Rootless 启动合同与独立数据卷**：`rootless` 与 `privileged` 分离数据卷（`cac_dind_rootless_data` vs `cac_dind_data`），启动脚本显式区分降权逻辑。
- **Compose 生命周期与 `off`/`destroy` 顺序**：修正 `_dk_compose_files` 位于 [src/cmd_docker_runtime.sh](../../src/cmd_docker_runtime.sh#L577)；`dind off` 先按含 DinD override 的配置停删 `boris-dind`，再写 `CAC_ENABLE_DIND=0` 重建 `cac`，避免孤儿容器；`destroy` 校验返回码并清理 DinD 资源。
- **“零痕迹”状态拆分**：明确区分「从未启用」与「启用后关闭（保留缓存卷并显式报告）」。
