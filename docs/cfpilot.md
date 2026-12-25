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

## 自动优选脚本与定时（本机运维留档）

仓库内 `local/cfpilot/auto-scan.sh` 是把上面的手动扫描固化成一轮全自动流程，部署时拷到 `~/.local/share/cfpilot-scan/`，域名占位 `<DATA_HOST>` / `<PANEL_HOST>` 替换为自有值。

### 一轮流程

1. **读凭据与现有候选**：从面板配置读面板密码，拉现有优选 IP 作为候选；
2. **同步积累池**：`source sync` 拉公开清单/ RIPE 统计，并入面板现有节点；
3. **退代理纯直连**：先关 TUN → 退出各代理 GUI（残留普通进程 TERM→KILL 补杀）→ 清代理 env → 等路由/DNS 稳定；特权 Helper（root 守护、KeepAlive）不硬杀，普通权限杀不掉且会被拉起；
4. **面板直连预检**：纯直连重试若干次，失败仅告警不中断；
5. **执行扫描**：`cfpilot scan --sample 6556 --family auto --top N --push-mode overwrite`，纯直连裸 socket 探活；
6. **结果层收口**：按国家白名单（ISO2）过滤，再按速度门槛 `<2 MB/s` 直接剔除；不足 N 条留实际条数，不补位；
7. **兜底回填**：若 scan 内回填/令牌失败，结果先落盘；恢复代理后再走 login → scanner-token → preferred-ips 补写一次；
8. **恢复代理**：只重启 Usque / Clash Verge，TUN 按原值 PATCH 并读回确认（失败重试），最后强制重拉 provider 下发新节点。

### 关键参数（脚本顶部 CONFIG）

| 参数 | 含义 | 默认 |
| --- | --- | --- |
| `TOP` | 回填优选条数 | 20 |
| `SPEED_MIN` | 速度门槛（MB/s），低于剔除 | 2.0 |
| `SAMPLE` | 官方网段采样数（不走积累池时生效） | 6556 |
| `FAMILY` | 地址族：auto / v4 / v6 / both | auto |
| `COUNTRIES` | 国家白名单 ISO2，逗号分隔；留空不限 | 见脚本 |
| `INTERVAL_DAYS` | 轮次节流天数（LaunchAgent 每天唤醒，脚本内判跳） | 3 |
| `PUSH_MODE` | overwrite=清空池写 topN；incremental=保留补新 | overwrite |

### 积累池与候选来源

- 本地积累池文件 `~/.cfpilot/external-candidates.json`，后台持续积累，带 `failCount / successCount / status / sources` 等字段；
- 候选三选一互斥：`--from-pool`（本地池）/ `--ip-file`（指定文件）/ 官方网段 `--sample`；
- 本地池上限小、只适合后台积累；要几千候选必须走官方大采样。本轮自动扫描走 `--sample`，池仅作后台积累。

### 定时挂载

- plist 模板：`local/launchd/cfpilot-scan.plist.example`，`StartCalendarInterval` 每天 06:00；节流在脚本内（`INTERVAL_DAYS`），未到天数自动退出；
- 手动强制跑：`FORCE=1 ./auto-scan.sh`；只演练不改动：`DRY_RUN=1 ./auto-scan.sh`；
- 本机用 `pmset repeat wake` 定时唤醒（只从睡眠唤醒，关机不自启）。

### 已知坑

- scan 内取令牌偶发 `fetch failed`（直连握手异常被 CLI 吞掉），靠第 7 步恢复后兜底补回填兜住，结果不丢；
- 客户端 TUN/全局模式下本机测速失真，扫描必须退到纯直连；
- provider 首拉偶发 503，脚本内重试 2~3 次；
- 改订阅/编排要改生成脚本，别手改产物（定时任务会还原）。

## 安全注意

- 面板持有 Cloudflare Token 的**读写权限**，能部署/删除项目、读写 KV、查看订阅密钥；**只监听 `127.0.0.1`，不要暴露公网**。
- 容器默认映射回环；局域网访问需另设 `CFPILOT_ALLOW_LAN=1`，且 Host 校验不是访问控制。
- 上游为 AGPL-3.0：若修改其代码并以网络服务形态对外提供，须按 AGPL 开源修改部分。
