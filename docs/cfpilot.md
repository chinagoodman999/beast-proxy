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

### 双脚本编排（动态池回填 + 隧道静态回写，结果优先 + 失败兜底）

当体系里同时存在「上游动态优选池」和「自有隧道静态优选节点」两类节点时，用两个独立脚本错峰跑，避免并发关闭/恢复代理栈：

- **运行版（动态池回填）**：只把优选 IP 回填上游面板动态池（provider），不改订阅外壳节点；06:00 触发，脚本内按 `INTERVAL_DAYS` 节流（默认 3 天），成功标记 `.last_success`。
- **变体（隧道静态回写）**：06:05 触发，先轮询等运行版进程退出、再静置约 5 分钟；等待超时（如 40 分钟）说明运行版仍在跑，**直接退出、不并发兜底**。它按运行版本轮结论走三分支：
  1. **节流跟随**：运行版今日日志有「跳过本轮」，变体直接退出，不扫 / 不推 / 不回写；
  2. **A 复用（正常）**：运行版本轮已成功产出结果（成功标记与结果文件均为今日更新且非空），变体直接读结果，按机房（colo）分组、TCP 升序各取若干，只替换订阅外壳里自有隧道静态节点的 `server` 行（UUID/SNI/Host/WS 路径原样保留），再重建产物、发布、同步本机；**不重新扫描、不覆盖动态池、不关代理栈**；
  3. **兜底自扫**：到期日运行版未成功产出（扫描失败 / 异常 / 未被拉起）且进程已退出，变体才关代理自行扫描一轮（判据与运行版一致，`overwrite` 回填动态池），恢复后再回写 / 发布 / 同步。
- 节流结论以运行版**今日日志**为准，不能用成功标记的年龄判断（运行版刚成功后变体随即运行，年龄很小会被误判成节流）；变体自己的状态文件只记录最近回写时间，不参与节流。
- 回写后的连通性默认用客户端内核 API 实测节点延迟（A 路径代理 / TUN 未关，`env -u` 清不掉 TUN 路由，直连探活会被劫持误判）；仅在显式开启探活且本轮已关代理（兜底路径）时才 `--resolve` 直连自有隧道后端，400/2xx/401/403 算可达、502/超时剔除。
- 发布线上、同步本机 profile 由环境变量开关控制（默认全开，可逐项关）；`DRY_RUN=1` 必须零写入（包括内联 python 改 yaml），只打印回写映射预览。
- 模板与定时：变体脚本 `local/cfpilot/auto-scan.tunnel.sh`（部署到 `~/.local/share/cfpilot-scan/`；占位 `<DATA_HOST>` / `<PANEL_HOST>` / `<HK_TUNNEL_ORIGIN>` / `<US_TUNNEL_ORIGIN>` / `<PROFILE_ID>` 替换为自有值，订阅产物目录用环境变量 `PUB_SUB` 覆盖、默认 `$HOME/pub-sub`，运行版进程匹配可用 `PRIMARY_SCRIPT` 覆盖）；plist 模板 `local/launchd/cfpilot-scan.tunnel.plist.example`（每天 06:05、不设 `RunAtLoad`）。运行版模板仍是 `local/cfpilot/auto-scan.sh` + `local/launchd/cfpilot-scan.plist.example`（06:00）。两脚本文件名若与模板不同，务必让变体的 `PRIMARY_SCRIPT` 能匹配到运行版进程，否则等待/并发保护失效。

### 发布闸、空结果降级与线上验收

- **以内容变化为发布闸**：回写后比对两份 yaml 的 md5，只有 `TUNNEL_CHANGED=1` 才重建 Worker 产物、`wrangler pages deploy` 并同步本机 profile；IP 无变化时跳过构建 / 部署 / 重载（构建产物确定、部署幂等），避免无意义发布和断网重载。
- **DRY 零写入边界**：`run()` 包装器只拦截它包住的外部命令（`node build.js`、wrangler、open、curl 等）；内联 python 改文件、shell 重定向 `>`、`cp`、`touch` 不经过 `run()`，必须各自加 `DRY_RUN` 守卫。演练前后记录 yaml / dist 的 md5，应完全不变。
- **空结果降级**：`last-results.txt` 可能为 0 字节（扫描成功但结果提取落空）。A 复用分支要求结果非空且与成功标记同为今日 mtime；不满足时，到期日走兜底自扫，节流日则被"今日跳过"分支优先拦截、安静退出。节流只看成功标记的 mtime，不看其内容。
- **线上验收（以分发端点实际内容为准）**：
  - `GET /health` 返回 200；不带 key 请求订阅路径（如 `/mac`、`/ios`）返回 403；
  - 带 `?key=<订阅密钥>` 返回明文 Clash yaml，核对目标节点"名称 → server"配对与本地源一致，不能只看本地文件或构建产物；
  - 偶发 `http=000` 多为本地代理瞬断，重试即可，不要误判为线上故障。

### 本机内核重载口径（Clash Verge Rev）

- Verge 控制器（unix socket）对 reload 的文件路径有白名单（SAFE_PATHS），通常只放行 root 合成的 `runtime/` 目录；home 下 profile 路径传 `PUT /configs?force=true` 会被 400 拒（"path is not subpath of home directory"）。
- `runtime/config.yaml` 是 root 合成件，普通用户命令行不可改写；非交互可行链路：① 把生成的订阅 yaml 覆盖用户态 profile 文件；② 用 profile 文本作 **payload** 直载（`PUT /configs?force=true`，body `{"payload":<完整yaml>,"force":true}`，不走 path 即绕过目录校验），payload 内把混合端口覆写为 Verge 全局端口；③ 重载后 `PUT /providers/proxies/<name>` 重拉动态池。
- 若 payload 解析失败，回退 `path=runtime` 重载保内核不悬空；静态节点最终仍以 Verge 重新激活订阅后合成的 runtime 为准。

### 出口组按地区过滤（exclude-filter 非港组）

业务出口（如 GPT）要求排除某地区时，不要把动态 provider 节点按地区塞进地区组，也不要改 provider 后端；做法是在该 provider 上新增一个专用过滤组，只给对应业务出口引用：

```yaml
- name: CFPilot-非港
  type: fallback            # 故障转移：按顺序取第一个健康节点；要“自动选最快”才用 url-test
  url: https://chatgpt.com  # 探测目标对齐该业务，而不是通用 204
  interval: 120
  timeout: 5000
  max-failed-times: 3
  use: [cfpilot]
  exclude-filter: '(?i)(HKG|Hong[ _-]?Kong|香港|(^|[^A-Za-z])HK([^A-Za-z]|$))'
```

- `filter` 是“只保留匹配”，`exclude-filter` 是“排除匹配”。mihomo 的正则是 Go RE2，不支持负向先行 `(?!...)`，无法用一条 `filter` 表达“不含香港”，排除语义用 `exclude-filter`（需较新内核，v1.19 已验证；旧客户端可能静默忽略该字段，发布后必须核对组成员）。
- 过滤只匹配**节点名**（地区码 / 中文地区名通常来自扫描时的 colo 映射），不是真实出口 IP；动态池国家会漂移、映射缺失或命名变更时会漏放“名字不带港、实际在港”的节点。要 100% 保证出口地区，只能让该业务只走地区确定的自有节点（固定 VPS / Reality 等），名称过滤仅作减少明显地区的辅助。
- provider 按 `interval`（如 3600s）自动刷新，`exclude-filter` 是组属性，新节点拉取后自动重新过滤，无需改配置 / 重启 / 重新发布；只有命名规则变化才需要更新正则。
- 原全量 provider 组（如 `CFPilot`）与 provider 后端保持不动，其他出口组继续引用；仅把目标业务出口的成员替换为过滤组。
- 嵌套 fallback：外层业务组（探测业务域名）把过滤组当一个成员；若过滤组内“入口健康但业务不可达”，外层会切到下一个成员，不会让过滤组自动换第二个节点。需要组内也按业务可达性选节点时，把该组 `url` 设为业务域名。

### 已知坑

- scan 内取令牌偶发 `fetch failed`（直连握手异常被 CLI 吞掉），靠第 7 步恢复后兜底补回填兜住，结果不丢；
- 客户端 TUN/全局模式下本机测速失真，扫描必须退到纯直连；
- provider 首拉偶发 503，脚本内重试 2~3 次；
- 改订阅/编排要改生成脚本，别手改产物（定时任务会还原）。

## 安全注意

- 面板持有 Cloudflare Token 的**读写权限**，能部署/删除项目、读写 KV、查看订阅密钥；**只监听 `127.0.0.1`，不要暴露公网**。
- 容器默认映射回环；局域网访问需另设 `CFPILOT_ALLOW_LAN=1`，且 Host 校验不是访问控制。
- 上游为 AGPL-3.0：若修改其代码并以网络服务形态对外提供，须按 AGPL 开源修改部分。
