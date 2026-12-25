## v0.2.49 修复说明

- **修复 OrbStack 下 `host.docker.internal` 出站 `connect_timeout` 未生效为 `2s` 的问题**：`docker/lib/singbox.py` 的 `render()` / `build_outbound()` 与 `docker/lib/config.py` 透传原始代理主机名，避免 `host.docker.internal` 在 macOS OrbStack 下解析为 `0.250.250.254` 后回落到 `5s`；同时仅对非 `detour` 直连上游启用 `2s`，避免链式代理内层节点误判。
- **修复 `cac docker check -v` 的 `[RTT ]` 冷/热 DNS 对比被前置 `[HTTP ]` 预热的问题**：将 `CAC_CHECK_RTT_URL` 默认值调整为独立的 `https://connectivitycheck.gstatic.com/generate_204`，仍支持通过环境变量 `CAC_CHECK_RTT_URL` 覆盖。

更新 CLI 后本地重建网关与工作站镜像（`cac docker rebuild`）即可生效。重建会断开当前会话，请先保存工作。
