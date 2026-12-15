# cac-docker-claude v0.2.31 容器验证与设计核对

2026-12-15 · `linux/arm64` · `main` 分支提交 `6122281`

**快速测试全部通过，额外的临时目录测试复现了 3 个问题。** 其中 2 个影响旧版本自动升级，1 个会改变源文件权限。另有 2 项设计差异，分别涉及 DinD 关闭后的镜像内容和网关健康检查。

## 验证基线

容器内的 `/etc/cac/image-version` 为 `v0.2.31`。经 SHA-256 比对，已安装的 `entrypoint.sh` 和 `cac-check` 均与提交 `6122281` 一致。验证时工作区已有以下未提交修改：

- [docker/Dockerfile](../../docker/Dockerfile)
- [docker/cac-check](../../docker/cac-check)
- [docker/entrypoint.sh](../../docker/entrypoint.sh)
- [src/cmd_docker_runtime.sh](../../src/cmd_docker_runtime.sh)

快速测试使用工作区源码。运行检查使用现有容器。升级测试分别提取容器和工作区的入口函数，在临时用户目录中执行，未替换真实用户的程序，也未重建镜像。

## 验证结果

| 项目 | 结果 | 验证范围 |
|---|---|---|
| `bash scripts/validate.sh --suite fast` | 通过 | 0 项失败，包含 84 项 Python 测试及 Shell、CLI、安装和迁移检查 |
| Claude Code | 通过 | 2.1.347，命令路径符合预期 |
| Codex CLI | 通过 | 0.177.4，版本查询成功 |
| Antigravity CLI（AGY） | 通过 | 1.5.31，命令路径符合预期 |
| Docker-in-Docker（DinD） | 通过 | 当前 privileged 模式下可连接 Docker 27.5.1，Compose 2.33.0 可用 |
| Playwright | 通过 | 1.65.2，有界面 Chromium 成功打开本地测试页并读取中文标题 |
| Compose 配置 | 通过 | 基础、rootless、privileged 各验证普通配置与本地构建配置，共 6 种，均成功解析 |
| ShellCheck | 跳过 | 环境未安装，未执行可选的 SC2154 检查 |

首次运行时，沙箱限制导致部分测试报错。允许访问本地套接字后，使用临时 HOME 重跑快速套件通过。Compose 配置解析只验证了配置能否生成，未启动全部组合。

## 可复现的缺陷

### P1 · AGY 的版本记录为 `cached` 时跳过升级

当前镜像内置 AGY 实际版本为 `1.5.31`，版本文件却记录为 `cached`。[版本比较函数](../../docker/entrypoint.sh#L329) 要求两侧都能提取出数字，因此无法判定镜像版本更新。

在临时目录放入报告版本为 `0.1.0` 的模拟 AGY，调用 [ensure_agy_binary](../../docker/entrypoint.sh#L403)。

| 测试对象 | 镜像或模拟种子 | 执行后版本 |
|---|---|---|
| 容器已安装的入口函数 | 真实种子，版本文件为 `cached` | `0.1.0`，未升级 |
| 工作区入口函数 | 模拟种子，版本文件为 `cached`，程序报告 `1.5.31` | `1.5.31`，升级成功 |

**修复状态**　工作区新增了版本探测逻辑，已通过上述模拟测试。仍需重建镜像，用真实种子验证旧版升级和新版保留两种情况。

### P1 · Claude 历史链接指向占位版本时跳过升级

将临时用户的 `~/.local/bin/claude` 链接到可执行的 `versions/cached`，模拟旧版本 `0.1.0`，再调用 [ensure_claude_binary](../../docker/entrypoint.sh#L340)。预期链接切换到镜像内置的 `2.1.347`，容器和工作区入口函数执行后都仍指向 `cached`。

[运行时比较逻辑](../../docker/entrypoint.sh#L366) 从链接目标文件名读取版本。[构建阶段的版本探测](../../docker/Dockerfile#L63) 无法更新持久化目录中已有的链接。`bundled` 同样不含数字，按代码推断会触发同一问题，本次只实测了 `cached`。

**建议与验收**　为历史占位版本补充迁移逻辑。覆盖 `cached`、`bundled` 和正常版本号，确认旧版可升级、较新版不会降级，探测失败时保留可用程序。

### P2 · 创建种子缓存会改变源文件权限

在同一文件系统的临时数据目录中，以权限 `0700` 的 ARM64 ELF 文件模拟 AGY，执行 `_dk_prepare_seed_cache linux/arm64`。源文件权限变为 `0755`，且源文件与缓存文件的 inode 均为 `6311206`。

[link_or_copy](../../src/cmd_docker_runtime.sh#L477) 优先创建硬链接，随后对临时路径执行 `chmod`。硬链接共享 inode，因此权限修改会同时作用于源文件，原地写入也会影响两份内容。

**建议与验收**　采用独立副本或写时复制。验证缓存生成后源文件权限仍为 `0700`，修改缓存内容也不会改变源文件。

## 设计与实现差异

### DinD 关闭后仍保留 Docker 客户端

[DinD 设计第 4 节](../design/DIND_ISOLATION.md#L93) 要求从未启用 DinD 时基础镜像不含 Docker CLI。[命令帮助](../../src/cmd_docker_dind.sh#L316) 也描述了关闭后切换到不含 Docker 的基础镜像。

[基础镜像](../../docker/Dockerfile#L200) 已内置 Docker CLI、Compose 和 Buildx，[单元测试](../../tests/test_dind.py#L358) 明确要求保留客户端。建议统一设计文档和命令帮助，分别说明客户端、守护进程、套接字和数据卷的生命周期。当前容器已启用 DinD，本次未实际执行关闭流程。

### 网关健康检查仍依赖具体后端

[网关设计第 3.2 节](../design/SOCKS5_GATEWAY_PERFORMANCE.md#L144) 规划了统一运行状态，包含配置模式、生效模式、活跃会话数、累计转发字节和降级原因。

目前 [Compose 健康检查](../../docker/docker-compose.yml#L66)、[宿主端就绪检查](../../src/cmd_docker_runtime.sh#L1309) 和 [网关监控循环](../../docker/net-entrypoint.sh#L864) 仍直接检查 sing-box 进程或 `tun0`。现有 `ready` 文件记录启动实例标识，尚未覆盖上述状态字段。

源码已包含 `GOMEMLIMIT`、`fq_codel` 和 DinD 流量调度逻辑，仓库也有 [Go 转发原型](../../cac-ebpf/README.md)。可选后端的生产集成取决于[设计中的准入条件](../design/SOCKS5_GATEWAY_PERFORMANCE.md#L135)，本次未验证性能收益或 eBPF 生产准入情况。

## 后续验证顺序

1. 为 Claude 历史版本迁移和缓存权限保持补充回归测试，修复后重跑快速套件。
2. 用工作区源码重建镜像，验证真实 AGY 和 Claude 在旧用户目录中的升级行为。
3. 补跑本次未执行的 `full` 集成套件、双架构镜像构建、Rootless DinD 生命周期、Go 子项目测试和网关性能基准。
