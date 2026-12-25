## 性能优化

- **合并重复 Docker / Compose 查询**：在单次命令只读阶段复用平台、镜像元数据、Compose 版本和容器状态，将 `docker inspect` 合并为批量查询，并与启动就绪等待共用 `compose ps --all` 状态解析。实测 `cac docker status` 耗时降低约 85%（11 次 -> 2 次调用），`cac docker net status` 与已运行状态的 `cac docker start` 降低约 70%，冷启动准备阶段降低约 72%。
- **统一配置与剪贴板缓存**：`docker/.env` 与 `clip.env` 共用命名空间 KV 缓存引擎与延迟工具解析，修复剪贴板配置在子进程命令替换中丢缓存的问题，同时保留独立键空间、解析失败自动重试与 macOS Bash 3.2 兼容。
- **网关健康检查去重与长期观测**：`docker/net-entrypoint.sh` 健康检查复用 `_verify_gateway_nft_rules`，将每次健康检查的 `nft` 调用从 3 次合并为 1 次（保持原有检查频率不变）；新增 `scripts/observe-gateway.py` 支持 24 小时分段指标记录、空闲唤醒采样与负载后内存/FD 漂移分析。

## 可维护性与测试增强

- **分阶段模块化拆分**：按职责拆分 `src/cmd_docker.sh`、`src/cmd_docker_runtime.sh`、`src/cmd_docker_clip.sh` 以及 `docker/entrypoint.sh`（拆出 `docker/entrypoint.d/{10_user_init,20_runtime_env,30_desktop_supervise}.sh`），保持所有现有 CLI 命令、函数名和镜像启动顺序完全兼容，并将 `entrypoint.d` 纳入 Dockerfile、安装包及全量 SC2154 拼接检查。
- **Shell 回归测试分组与并行化**：将 `tests/test_shell_modules.sh` 拆分为 5 组隔离套件（`tests/shell/01_config.sh` 至 `05_clipboard.sh`），保留默认串行入口并新增 `--parallel`（耗时约缩短 45%）、`--group` 与 `--list`。
- **可重复性能基准扩展**：`scripts/benchmark.py` 新增 `cache`、`docker`、`cold-start` 与 `all` 场景组，自动统计子命令调用次数和冷启动分阶段耗时。

本次变更不会修改容器密码或中断正在运行的容器。
