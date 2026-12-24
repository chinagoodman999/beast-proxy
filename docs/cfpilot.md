# CFPilot（上游开源面板）对接说明

> 本仓库的「CFPilot」代理组/Provider 对应上游开源项目 **[xmwengxing/CFPilot](https://github.com/xmwengxing/CFPilot)**（AGPL-3.0）。
> 本仓库**不内嵌其源码**，只记录对接方式；部署、升级、优选以官方上游 README 为准。

## 它是什么

Cloudflare 代理微内核 + 真连接优选面板：控制面（Web 面板/订阅）跑 Pages，数据面（流量转发）跑 Pages 或 Workers，
自带优选 IP 扫描、多格式订阅输出（Clash YAML / sing-box JSON / Base64）、盲中继与异地组网（+mesh）。

## 与本仓库的关系

- 客户端配置 `configs/clash-*.example.yaml` 里的 `CFPilot` 组，其 `proxy-providers` 订阅地址就是 CFPilot 面板下发的订阅链接：
  ```
  https://<控制面域名>/sub/<UUID>?target=clash
  ```
- 本仓库自带的 `subscription/worker/` 是**另一套**轻量订阅后端（本地 Node / 边缘 Worker 内嵌配置），与 CFPilot 面板二选一，不要混用。
- CFPilot 优选出的节点 `server` = 优选 IP，`sni`/`Host` = 自有域名，端口 `443`。

## 部署方式（上游提供，任选其一）

| 方式 | 命令 / 产物 | 说明 |
|---|---|---|
| npx 远程部署（免安装） | `npx -y cfpilot@latest deploy` | 交互式引导：检测账号 → 建 KV → 部署数据面/控制面 → 绑定变量 → 打印面板地址与密码 |
| npm 全局 CLI | `npm i -g cfpilot` 后 `cfpilot`；子命令 `deploy / scan / status / token --check` | 配置存 `~/.cfpilot/config.json`（0600），需 Node.js 18+ |
| 桌面版（Go 单文件） | Releases 下载对应平台 dmg/exe/linux-arm64 等 | 托盘运行，面板在 `127.0.0.1:19726` |
| Docker | `docker pull ghcr.io/xmwengxing/cfpilot:latest` | 适合 NAS/软路由常驻定时优选；数据挂卷 `cfpilot-data` |
| 手动 Pages 上传 | 上游仓库 `CFPilot-dataplane.zip` / `CFPilot-control.zip` / `_worker.js` | 无 Token 时的备用流程 |

## 关键变量（数据面 / 控制面）

| 变量 | 作用 |
|---|---|
| `UUID` | VLESS UUID（数据面/控制面保持一致） |
| `WS_PATH` | WebSocket 路径（带前导斜杠；别用保留名 `PATH`） |
| `DATA_HOST` | 数据面域名（Pages 的 `*.pages.dev` 或 Workers 自定义域名） |
| `PANEL_PATH` / `PANEL_PASSWORD` | 面板路径与登录密码（注意不是 `ADMIN_PASSWORD`） |
| `ENABLE_TROJAN` / `ENABLE_XHTTP` | 入站协议开关 |

## Cloudflare API Token 权限

- 必选：Account Settings Read、Workers KV Storage Edit、Pages Edit。
- 数据面用 Workers 时再加：Workers Admin。
- 优选扫描：`cfpilot scan`（或 `npx -y cfpilot@latest scan`），跑之前关掉本机代理/TUN。

## 安全注意

- 面板持有 Cloudflare Token 的**读写权限**，能部署/删除项目、读写 KV、查看订阅密钥；**只监听 `127.0.0.1`，不要暴露公网**。
- 容器默认映射回环；局域网访问需另设 `CFPILOT_ALLOW_LAN=1`，且 Host 校验不是访问控制。
- 上游为 AGPL-3.0：若修改其代码并以网络服务形态对外提供，须按 AGPL 开源修改部分。
