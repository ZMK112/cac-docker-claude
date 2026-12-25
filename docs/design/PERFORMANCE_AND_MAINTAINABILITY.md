# 性能与可维护性优化计划

状态为已实施（网关 24 小时持续观测已提供采集与分析工具，需在目标宿主机长期运行复核）。本文以 `01dc559` 为基线，在 `v0.2.46` 中按顺序完成全部 1–4 项改造、基准对比与回归测试。各项均以独立原子提交落地，可按需独立验证或回退。

建议先测量常用命令，再合并重复的 Docker 查询。维护性方面先拆测试，再拆业务模块。网关长期观测可以同期进行，等数据表明存在持续开销后再决定是否调整。

## 1. 建立可重复的性能基线

[现有基准脚本](../../scripts/benchmark.py)使用 Hyperfine 预热 2 次、测量 12 次，覆盖版本和帮助命令。已修复的配置缓存曾在一次本地实验中将 30 次连续读取从 1.208 秒降到 0.090 秒。这个结果只适用于该配置读取实验，完整命令还要等待 Docker 和 Compose。

建议保留原有基准，另设需要 Docker 的场景组，避免把宿主机差异和容器状态变化混入同一组结果。

| 场景 | 固定条件 | 记录指标 |
| --- | --- | --- |
| `cac docker status`、`cac docker net status` | 同一组健康容器，分别测试 DinD 开关 | 总耗时中位数、Compose 和 Docker 调用次数 |
| `cac docker start`，容器已运行 | 同一工作区，镜像已存在，健康检查通过 | 总耗时、镜像与平台查询次数、等待就绪耗时 |
| 从停止状态启动 | 独立测试项目，镜像已在本地，每轮恢复相同初始状态 | 配置准备、Compose 启动、等待就绪各阶段耗时 |
| 缓存失效 | 同一进程内分别执行连续读取、等长改写、原子替换、切换符号链接 | Python 解析次数、读取结果、总耗时 |

在同一主机、架构、Docker 和 Compose 版本上交替测量基线与候选版本。首次运行和预热后结果分开报告。沿用现有脚本的初筛规则，当中位数同时增加超过 25% 和 5 毫秒时复测。涉及容器启动的场景应单列异常轮次与原因。

## 2. 减少重复的 Docker 调用

入口见 [命令调度](../../src/cmd_docker.sh) 和 [运行时辅助函数](../../src/cmd_docker_runtime.sh)。

1. 在测试中对 Docker 调用按子命令计数，先找出同一阶段反复查询的服务和镜像。
2. 在 `_dk_cmd_start` 判断现有服务状态时，通过一次 `compose ps --all` 按服务名读取状态和健康度。与 `_dk_wait_runtime_ready` 共用解析逻辑，每轮等待仍读取实时状态。
3. 在状态展示中把多个容器的只读字段合并到一次 `docker inspect`，按服务名或容器 ID 匹配结果。部分容器不存在时保留其余服务的结果。
4. 只在一次命令的只读阶段复用目标平台、镜像 ID 和架构。拉取、构建、重建或切换 C++ 与 DinD 配置后重新查询。避免依赖 Bash 命令替换中的变量修改传回父进程。

**验收**：对健康、启动中、不健康、未创建和 DinD 关闭五种状态比对输出与退出码。确认服务缺失不会被误判为健康，镜像更新提示仍然有效。记录每个场景节省的调用次数和时间，收益不稳定时保留更简单的实现。

## 3. 分阶段拆分 Shell 代码与测试

| 顺序 | 现有文件 | 建议拆分边界 | 重点验证 |
| --- | --- | --- | --- |
| 1 | [Shell 回归测试](../../tests/test_shell_modules.sh) | 保留统一入口，按配置、启动恢复、挂载、迁移、剪贴板分组 | 每组可单跑，整套执行无遗漏，各组有独立临时目录和模拟命令 |
| 2 | [环境配置](../../src/cmd_docker_env.sh) 与 [剪贴板](../../src/cmd_docker_clip.sh) | 共用文件签名、解析结果读取和缓存失效逻辑，保留独立缓存及各自的键处理规则 | 两份配置交替读取不串值，解析失败后可重试，覆盖 macOS Bash 3.2 与 Linux Bash |
| 3 | [Docker 命令](../../src/cmd_docker.sh) | 按交互配置、生命周期、网络管理、诊断拆分，保留原命令入口 | 帮助、交互默认值、退出码和失败回滚一致 |
| 4 | [Docker 运行时](../../src/cmd_docker_runtime.sh) | 分离镜像与平台、Compose 上下文、就绪检查和恢复 | 本地构建和预构建镜像、不同工作区、DinD 与 C++ 组合 |
| 5 | [剪贴板](../../src/cmd_docker_clip.sh) | 分离安装与更新、宿主机进程管理、剪贴板传输 | 自动启停、重复启动、传输失败与重试 |
| 6 | [主容器入口](../../docker/entrypoint.sh) | 按用户初始化、运行环境、桌面会话与服务监督拆分 | 保留初始化顺序、信号处理、子进程回收和桌面恢复行为 |

每次只迁移一组职责，保留原函数名和调用约定。先核对函数对外层局部变量、全局数组和退出钩子的依赖。新增文件时同时检查启动器加载顺序、镜像复制清单、安装包内容和测试中直接读取源码的断言。

测试分组先串行运行。确认各组不共享端口、文件、环境变量或模拟服务后，再对独立组试行并行。比较总耗时和重复运行的失败率，保留串行方式便于定位问题。

## 4. 跟踪网关长期运行成本

[网关入口](../../docker/net-entrypoint.sh)的监督循环与 Compose 健康检查各有职责。建议先保留现有检查频率，分别观察空闲、持续传输和连接突增后的恢复阶段。

- 首轮覆盖至少 24 小时，每分钟记录 CPU 时间增量、内存当前值与峰值、进程数、文件描述符数和块设备读写增量。标记重启和负载变化，计数器重置时重新分段。
- 对空闲时段做短时采样，统计进程唤醒和外部命令启动次数，区分监督循环、健康检查和代理后端各自的开销。
- 比较负载停止后内存及文件描述符能否回到稳定区间。若多轮出现持续增长，再对相应进程跟踪资源释放。单次峰值和累计 I/O 不能证明资源泄漏。
- 如发现重复操作，优先合并同一轮中的查询或移除内容未变化的写入。复测相同负载，比较单位时间 CPU、写入量、吞吐量和服务异常后的恢复时间。

## 5. 交付与回退

每个变更单独提交，附上对应场景的前后对比、测试命令和已知限制。基础检查沿用 [静态检查](../../scripts/lint.sh) 和 [快速验证](../../scripts/validate.sh)。涉及镜像、启动顺序或服务恢复的改动，再在独立 Docker 项目中运行完整验证，并用安装包复测。若行为出现差异，先回退对应提交，保留基准和回归测试。

## 6. `v0.2.46` 实施结果与前后对比

以下数据在同一 Linux/arm64 宿主机、Docker 27.5.1 与 Compose v2.33.0、隔离 Alpine 夹具上按 5 轮测量采集（首次与预热后分开记录，均通过 `scripts/benchmark.py --suite all --runs 5` 无回归阈值校验）。

| 场景 | 基线中位数 / 调用数 | 实施后中位数 / 调用数 | 变化 |
| --- | --- | --- | --- |
| `./cac docker help` | 14.56 ms | 14.43 ms | -0.9% |
| `cac docker status`（DinD 开启） | 623.90 ms / 11 次 | 94.64 ms / 2 次 | -84.8%（-9 次调用） |
| `cac docker status`（DinD 关闭） | 610.28 ms / 9 次 | 89.79 ms / 2 次 | -85.3%（-7 次调用） |
| `cac docker net status` | 577.47 ms / 7 次 | 171.54 ms / 4 次 | -70.3%（-3 次调用） |
| `cac docker start`（已运行，DinD 开启） | 1152.57 ms / 11 次 | 337.72 ms / 6 次 | -70.7%（-5 次调用） |
| `cac docker start`（已运行，DinD 关闭） | 1134.58 ms / 10 次 | 338.10 ms / 6 次 | -70.2%（-4 次调用） |
| 从停止状态启动（DinD 开启） | 4258.93 ms / 17 次（准备 1135.15 ms） | 3428.47 ms / 9 次（准备 318.40 ms） | -19.5%（准备阶段 -72.0%） |
| 缓存测试（`.env` / `clip.env` 30 次连读） | 1 次解析（53.01 ms clip） | 1 次解析（49.50 ms clip），含等长/原子/软链失效 | 共享 KV 缓存引擎，补齐子进程缓存失效修复 |
| Shell 回归测试（5 组） | 115.7 s（串行） | 63–64 s（`--parallel`），串行模式保留 | -45%，连续多轮 0 失败 |
| 网关健康检查（`check_net_health`） | 3 次 `nft` / 10s | 1 次 `nft` / 10s（复用 `_verify_gateway_nft_rules`） | 节省 720 次 fork/小时，检查频率不变 |

### 模块拆分落地清单

1. **Shell 回归测试**：`tests/test_shell_modules.sh` 保留为统一入口（默认串行，`--parallel` / `--group` / `--list`），拆分出 `tests/shell/_common.sh` 及 `01_config.sh`、`02_lifecycle.sh`、`03_mounts_runtime.sh`、`04_migrate_install.sh`、`05_clipboard.sh` 5 组独立套件。
2. **配置与剪贴板缓存**：在 `src/cmd_docker_env.sh` 统一共享命名空间 KV 缓存引擎与延迟工具解析，供 `.env` 与 `clip.env` 独立复用；兼容 macOS Bash 3.2 与 Linux Bash。
3. **Docker 命令**：`src/cmd_docker.sh` 拆分为 `cmd_docker_setup.sh`、`cmd_docker_lifecycle.sh`、`cmd_docker_net.sh`、`cmd_docker_diag.sh` 及薄调度入口。
4. **Docker 运行时**：`src/cmd_docker_runtime.sh` 拆分为 `cmd_docker_runtime_images.sh`、`cmd_docker_runtime_compose.sh`、`cmd_docker_runtime_ready.sh` 及薄入口。
5. **剪贴板**：`src/cmd_docker_clip.sh` 拆分为 `cmd_docker_clip_install.sh`、`cmd_docker_clip_daemon.sh` 及传输主入口。
6. **主容器入口**：`docker/entrypoint.sh`（3019 行 -> 709 行）拆分为 `docker/entrypoint.d/{10_user_init,20_runtime_env,30_desktop_supervise}.sh`，并同步纳入 `docker/Dockerfile`、安装包校验、`preserved_state.py` 与全量 SC2154 拼接检查。

### 网关 24 小时长期观测运行方式

日常 24 小时观测与负载后漂移核查可通过 [网关观测脚本](../../scripts/observe-gateway.py) 在目标宿主机执行：

```bash
# 持续记录 24 小时（每 60s 采样一次，支持通过 --phase-file 动态切换 idle/sustained/burst/recovery）
python3 scripts/observe-gateway.py record --container boris-net --interval 60 --duration 86400 --output /tmp/gw-24h.jsonl

# 空闲短时唤醒与子进程采样（区分 supervisor / healthcheck / backend / ssh_forwarder）
python3 scripts/observe-gateway.py idle-sample --container boris-net --duration 60 --poll-ms 250

# 按重启动/计数器重置自动分段并对比负载前后稳态内存与 FD 漂移
python3 scripts/observe-gateway.py analyze /tmp/gw-24h.jsonl
```
