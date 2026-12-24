## 容器启动和告警

- `cac docker start` 会检查已运行容器的健康状态和工作站就绪标记。发现异常时返回失败，保留已有容器供排查。
- `cac docker stats --alerts` 在缺少工作站、网关或已启用的 DinD 时返回退出码 2。

## 减少空闲写入和探测开销

- 网关启动时在内存中生成状态快照，取消每 30 秒重写。原路径仍可读取，`updated_at` 表示快照生成时间。请使用健康检查判断服务是否存活。
- 网关继续每 2 秒检查防火墙规则。工作站和网关的 Docker 健康检查默认间隔为 10 秒，DinD 为 15 秒。可分别设置 `CAC_MAIN_HEALTH_INTERVAL`、`CAC_NET_HEALTH_INTERVAL` 和 `CAC_DIND_HEALTH_INTERVAL`。

## 发布与更新

发布和断点续传都会核对 origin 所有推送地址上的 main 和版本标签。部分推送失败后可以再次运行 `--resume` 补齐。

本版提供源码、安装脚本、剪贴板和 eBPF 附件。镜像工作流保持手动触发。运行 `cac update` 后，在工作目录执行 `cac docker rebuild` 以应用容器变更。重建会中断现有会话。
