## v0.2.48 更新说明

- **本机/局域网智能上游代理低延迟 DNS 模式**：新增 `CAC_PROXY_DNS_MODE=auto|hijack|doh` 与 `cac docker net dns` 命令。当 `PROXY_URI` 指向本机或局域网 `socks5`/`http` 代理且使用默认 DNS 时，网关经 `detour: "proxy"` 探测代理 `53` 端口接管能力，通过公网 IPv4 与非 FakeIP 校验后自动切换为 `tcp://1.1.1.1:53`（否则安全回退 DoH `https://1.1.1.1/dns-query`）；同步调整本机代理拨号超时为 `2s` 并将容器 `/etc/resolv.conf` 更新为 `options ndots:0 timeout:2 attempts:2`，减轻上游节点切换时的解析卡顿。
- **直出 DNS FakeIP 检测与防护**：在网关启动、`cac docker direct add`、`cac docker net status` 与 `cac docker check` 中检测 `CAC_DIRECT_DNS_SERVER` 是否返回 `198.18.0.0/15`（FakeIP），新增 `cac docker direct dns` 支持一键切换为 IP 字面量 DoH（如 `https://223.5.5.5/dns-query`），避免宿主机透明代理 FakeIP 与 `ip_is_private: reject` 冲突。
- **诊断可观测性增强**：`cac docker check` 在 `[HTTP ]` / `[EXIT ]` 输出各阶段耗时拆解（`dns / tcp / tls / ttfb / total`）并展示网关活跃 DNS 与直出 FakeIP 告警，新增 `-v`/`--verbose` 查看冷/热缓存 DNS 耗时对比。
- **远程 macOS 剪贴板支持**：包含已合并的 `cac-clip` 远程 macOS 剪贴板写入与文件缓存校验能力。

更新 CLI 后即可使用新增管理命令；网关低延迟 DNS、`/etc/resolv.conf` 选项与容器内耗时拆解需本地重建网关及工作站镜像（`cac docker rebuild`）后生效。重建会断开当前会话，请先保存工作。
