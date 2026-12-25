# 牛逼代理王 · beast-proxy

一套自建代理体系留档：**客户端 Clash/mihomo 编排 + 两台 VPS 服务端（香港 / 美国 AWS）+ 订阅后端（本地 Node / CF Worker）+ 本地辅助工具**。

> ⚠️ **安全须知**：仓库内所有 IP、UUID、密码、Reality/WARP 密钥、订阅 token、隧道域名均已替换为 `<...>` 占位符。
> 真实凭据只保存在本机私密备份与服务端，**不要**把填好真实值的配置再提交回仓库。

## 一、拓扑概览

```
                         ┌─────────────────────────────┐
                         │  本机 Mac（Clash Verge Rev） │
                         │  mihomo 内核 / TUN / 分流规则 │
                         └──────────────┬──────────────┘
            ┌───────────────┬────────────┼───────────────┬────────────────┐
            ▼               ▼            ▼               ▼                ▼
      香港 VPS        美国 AWS VPS    WARP 边缘     本地辅助进程     CFPilot 优选
   (hy2/vless/        (hy2/vless/    (usque/        (hiddify       (CF Pages/
    anytls/reality)    anytls/reality)  WARP)        socks5 12334)   Workers provider)
            └───────────────┴────────────┴───────────────┴────────────────┘
                                   │
                                   ▼
                     订阅后端：本地 Node :8787（key 鉴权）
                     或 CF Worker / Pages Functions（边缘常驻）
```

流量按规则分到不同出口组；每个出口组只串联「地区聚合组 / 本地代理 / 兜底」，由 fallback 自动选活节点。

## 二、目录结构

```
.
├── README.md                        # 本文件
├── .gitignore
├── .env.example                     # 服务端部署变量模板（凭据集中填写，.env 不入库）
├── configs/
│   ├── clash-mac.example.yaml        # Mac 客户端配置模板（占位符）
│   └── clash-ios.example.yaml       # iOS 客户端配置模板（无本地进程项）
├── subscription/
│   ├── local-server.js              # 本地 Node 订阅后端（:8787，key 鉴权 + 限流）
│   └── worker/
│       ├── worker.js                 # CF Worker 模板源码（配置/钥匙由构建注入）
│       └── build.js                 # 构建脚本：内嵌配置与钥匙 → dist/worker.js、Pages Functions
├── local/
│   ├── sing-box/config.example.json # 本地 sing-box 出站配置模板（urltest 选 hy2/reality）
│   ├── cfst/refresh-cfst.py          # CF 边缘 IP 优选脚本（二次下载校验，路径环境变量可覆盖）
│   ├── cfpilot/auto-scan.sh          # CFPilot 自动优选：退代理直连扫描→国家/速度收口→兜底回填→恢复
│   └── launchd/                      # macOS 自启 / 定时 plist 模板（cloudflared / cfst / sing-box / cfpilot）
├── deploy/
│   ├── scripts/
│   │   ├── server-setup.sh           # 美国 VPS 一键部署：装二进制 → 渲染配置 → 起 systemd → 放行端口
│   │   ├── hk-setup.sh               # 香港 VPS 一键部署：xray / sing-box / hysteria / nginx SNI / cf-tunnel
│   │   └── gen-reality-keypair.sh    # 生成 Reality x25519 密钥对
│   ├── hk-vps/
│   │   ├── README.md                 # 香港 VPS 协议/端口/路径留档（脱敏）
│   │   ├── conf/                     # xray / sing-box / hy2 配置模板
│   │   ├── nginx/                    # 443 SNI 分流模板（stream 模块）
│   │   └── systemd/                  # xray / sing-box-anytls / hysteria / cf-tunnel(临时+命名) / iptables 单元
│   └── us-aws/
│       ├── README.md                  # 美国 VPS 部署留档
│       ├── conf/                     # 服务端配置模板（hy2 / sing-box / xray，占位符）
│       └── systemd/                  # xray / hysteria / sing-box / cloudflared(临时+命名) 单元
└── docs/
    ├── security-hardening.md        # 防蹭排查与凭据轮换留档
    ├── tunnel-migration.md          # Cloudflare Tunnel 迁移留档
    ├── tunnel-domain.md              # 临时隧道随机域名 vs 命名隧道固定域名
    ├── cfpilot.md                   # CFPilot 上游开源面板对接说明
    └── manual-steps.md              # 人工/控制台操作分步指南
```

## 三、软件清单

### 3.1 本机客户端 / 辅助软件

| 组件 | 作用 | 本地监听 / 说明 |
|---|---|---|
| Clash Verge Rev | 主客户端，mihomo 内核 | mixed-port `7890`，TUN 模式，fake-ip |
| Hiddify | Google / Gemini 出口 | SOCKS5 `127.0.0.1:12334`，入站代理密钥占位 `<HIDDIFY_PASSWORD>` |
| usque | WARP（MASQUE）客户端 | HTTP `127.0.0.1:8080`（SOCKS5 1080 曾因 fd/缓冲耗尽崩溃，弃用） |
| sing-box | 本地备用出站（urltest 选 hy2/reality） | mixed `127.0.0.1:18080`，配置见 `local/sing-box/` |
| cloudflared | 内网穿透隧道 | token 模式，LaunchAgent 开机自启 |
| CFPilot | CF 优选节点 provider | http provider，定时拉取，健康检查 |
| cfst（CloudflareSpeedTest） | CF 边缘 IP 优选 | 测速进程与下载域名规则直连，launchd 定时跑一轮 |
| Node.js | 跑本地订阅后端 | 见 `subscription/local-server.js` |

> 本机代理端口全部只监听回环、`allow-lan: false`，局域网/公网不可直连。

### 3.2 服务端软件（VPS）

| 软件 | 职责 | 部署位置 |
|---|---|---|
| xray | vless Reality Vision / WS-TLS / WS-CF 回源 | `/opt/proxy/bin/xray`，配置 `/opt/proxy/conf/xray.json` |
| sing-box | anytls 入站 | `/opt/proxy/bin/sing-box`，配置 `/opt/proxy/conf/singbox.json` |
| hysteria2 | hysteria2 入站 | `/opt/proxy/bin/hysteria`，配置 `/opt/proxy/conf/hy2.yaml` |
| cloudflared | CF 临时隧道回源（ws-cf） | `/opt/proxy/bin/cloudflared` |
| nginx | 443 SNI 分流（香港侧）/ 反代 | 系统包，见 `deploy/hk-vps/` |

> 二进制版本与下载来源以 `deploy/scripts/server-setup.sh` 顶部变量为准；新增服务端软件先在脚本补安装函数。

## 四、客户端配置

模板在 `configs/`：

- **Mac**：`clash-mac.example.yaml`，含 hiddify / usque 本地代理项。
- **iOS**：`clash-ios.example.yaml`，手机无本地进程，去掉 hiddify/usque 项，其余对齐 Mac。

使用方式：复制为正式配置，把占位符替换为真实值，再导入 Clash Verge / 客户端：

```bash
cp configs/clash-mac.example.yaml configs/clash-mac.yaml
# 填入 <HK_SERVER_IP> <US_SERVER_IP> <HK_UUID> <US_UUID> <...密码/密钥> 等
```

占位符对照：

| 占位符 | 含义 |
|---|---|
| `<HK_SERVER_IP>` / `<US_SERVER_IP>` | 香港 / 美国服务端地址 |
| `<HK_UUID>` / `<US_UUID>` | vless UUID |
| `<HK_HY2_PASSWORD>` / `<US_HY2_PASSWORD>` | hysteria2 密码 |
| `<HK_ANYTLS_PASSWORD>` / `<US_ANYTLS_PASSWORD>` | anytls 密码 |
| `<HK_REALITY_PUBLIC_KEY>` / `<US_REALITY_PUBLIC_KEY>` | Reality 公钥（客户端侧） |
| `<US_REALITY_PRIVATE_KEY>` | Reality 私钥（仅服务端） |
| `<HK_REALITY_SHORT_ID>` / `<US_REALITY_SHORT_ID>` | Reality shortId |
| `<WARP_PRIVATE_KEY>` | WARP WireGuard 私钥 |
| `<HIDDIFY_PASSWORD>` | hiddify 入站代理密钥 |
| `<HK_TUNNEL_HOSTNAME>` / `<US_TUNNEL_HOSTNAME>` | CF 隧道域名（临时隧道随机 / 命名隧道固定，见 `docs/tunnel-domain.md`） |
| `<CFPILOT_TOKEN>` / `<CFPILOT_PANEL_DOMAIN>` | CFPilot provider token 与面板域名 |

### 出口编排与探测目标分层

出口业务对齐对应网站探测；聚合/池组用轻量 204，避免把外部站点波动算到节点头上。

| 代理组 | 类型 | 探测目标 | 判死阈值 `max-failed-times` |
|---|---|---|---|
| GPT 出口 | fallback | `https://chatgpt.com` | 3 |
| Muse 出口 | fallback | `https://muse.ai` | 3 |
| Google 出口 | fallback | `https://www.google.com/generate_204` | 3 |
| 美国优选 | fallback | `https://chatgpt.com` | 3 |
| 香港优选 | fallback | `https://www.gstatic.com/generate_204` | 2 |
| 全局线路 | fallback | `https://cp.cloudflare.com/generate_204` | 2 |
| 网站出口 | fallback | `https://cp.cloudflare.com/generate_204` | 2 |
| Cloudflare 出口 | fallback | `https://cp.cloudflare.com/generate_204` | 2 |
| CFPilot | fallback | `https://cp.cloudflare.com/generate_204` | 2 |
| warp 自动 | fallback | `https://cp.cloudflare.com/generate_204` | 2 |
| Hiddify | select | — | — |

- fallback 需**连续失败满阈值**才判死摘除，不是一次超时就切；阈值越小切换越激进。
- 探测目标按业务对齐：GPT 链路探 ChatGPT、Muse 链路探 muse.ai；CF/WARP/池组探 CF 自家 204。

### 分流规则要点

- 苹果 APNs / 服务网段与域名置顶直连，防被代理规则误带。
- cfst 测速进程、下载测速域名直连，保证优选结果不进代理。
- WARP/usque/cloudflared 守护进程与握手流量直连，不能进代理。
- OpenAI / ChatGPT / 相关域走 GPT 出口。

## 五、订阅后端

### 本地 Node（`subscription/local-server.js`）

- 监听 `127.0.0.1:8787`，公网入口由 cloudflared 隧道转发。
- 读同目录 `keys.json`（订阅钥匙，**不入库**）与 `mac.yaml` / `ios.yaml`。
- 钥匙用 `timingSafeEqual` 常量时间比较；按 IP 做错误钥匙限流（60s 内 10 次失败封禁）。
- 路由：`/health`（不带钥匙）、`/mac?key=`、`/ios?key=`，返回 `text/yaml`，`Cache-Control: no-store`。

`keys.json` 结构（本地私密，勿提交）：

```json
{ "keys": { "default": "<SUB_KEY>" } }
```

### CF Worker / Pages Functions（`subscription/worker/`）

- `worker.js`：边缘常驻模板，`CONFIG` / `KEYS` 由构建注入，不手改注入区。
- `build.js`：读取本机 `keys.json`、`mac.yaml`、`ios.yaml`，内嵌进模板，输出：
  - `dist/worker.js`（Worker 形态）
  - `dist/pages/functions/[[catchall]].js`（Pages Functions 形态，导出 `onRequest`）
- 构建：`node worker/build.js`，只打印体积与路由数，不打印钥匙/配置明文。

> 线上 Pages 后端状态以 CF 控制台为准；本仓库只提供源码与模板。

## 六、快速开始（命令行部署）

### 6.1 服务端（VPS，Ubuntu/Debian amd64）

```bash
# 1. 拉取仓库
git clone <REPO_URL> && cd <REPO_DIR>

# 2. 复制变量模板：UUID / 密码 / Reality 密钥对留空即自动生成，想自定义再填
cp .env.example .env
vi .env   # 非凭据项（服务端 IP、域名、端口、目录等）按需填；凭据留空即可

# 3. （可选）手动生成 Reality 密钥对；脚本装完 xray 后会自动生成并在结尾回显公钥
bash deploy/scripts/gen-reality-keypair.sh

# 4a. 美国 AWS 一键部署：装二进制 → 渲染配置 → 自签证书 → 起 systemd → 放行端口
sudo bash deploy/scripts/server-setup.sh

# 4b. 香港一键部署：xray / sing-box anytls / hysteria2 / nginx 443 SNI 分流 / cf-tunnel
sudo bash deploy/scripts/hk-setup.sh

# 5. 核验
systemctl status xray sing-box-anytls hysteria cf-tunnel nginx
ss -lntup | grep -E '443|8443|8444|8445|8446|8447'
```

> 云厂商安全组（AWS 安全组 / 厂商防火墙）需在控制台**另外放行**对应端口，脚本只管本机 ufw / iptables。

### 6.2 客户端（Mac / 手机）

```bash
# Mac：复制模板，填占位符后导入 Clash Verge Rev
cp configs/clash-mac.example.yaml configs/clash-mac.yaml
# 填好 <HK_SERVER_IP> <US_SERVER_IP> <HK_UUID> <US_UUID> 等占位符
```

- iOS：`configs/clash-ios.example.yaml` 另存后填入，导入手机客户端（手机无本地进程项）。
- 本地 sing-box 备用出站：`local/sing-box/config.example.json` 另存为 `config.json` 填占位符。

### 6.3 本地辅助（可选）

- CF 边缘 IP 优选：`local/cfst/refresh-cfst.py`，路径用环境变量覆盖；定时任务见 `local/launchd/cfst-refetch.plist.example`。
- 隧道 / sing-box 自启：把 `local/launchd/*.example` 里的 `<HOME>`、`<TUNNEL_TOKEN>` 替换后放入 `~/Library/LaunchAgents/`。

### 6.4 部署边界（先说清）

**服务端两台 VPS：命令行可闭环。** `clone → cp .env.example .env → 跑对应脚本`，脚本完成：装二进制 → 生成凭据 → 渲染配置 → 自签证书 → 起 systemd → 放行本机 ufw/iptables。

**凭据自动生成**：`.env` 里 UUID、两段密码、Reality shortId、Reality 密钥对留空即由脚本随机生成，部署结尾回显公钥/密码；已填的值不覆盖。

**仍需人工 / 控制台（脚本替代不了），分步操作见 `docs/manual-steps.md`：**

| 环节 | 说明 | 能否命令行 |
|---|---|---|
| 云厂商安全组 | AWS 安全组 / 厂商防火墙放行 TCP/UDP 端口；脚本只管本机 ufw/iptables | ❌ 控制台手动 |
| 固定隧道域名 | 命名隧道要在 CF 账号建隧道、绑自有子域、拿 token；脚本已支持 token 模式，填 `HK/US_TUNNEL_TOKEN` 即切固定域名 | ❌ 建隧道需控制台或带 Zone/DNS 权限的 API；脚本只消费已有 token |
| 客户端导入 | 模板填好占位符后在 Verge / 手机客户端 GUI 导入 | ❌ GUI 手动 |
| 客户端凭据回填 | 服务端脚本回显的 UUID、公钥、密码、shortId 需手工填回客户端 yaml（脚本生成在服务端，不写回客户端模板） | ❌ 手工 |
| WARP 私钥 / Hiddify 密钥 / CFPilot token·域名 | 来自各自独立组件（wgcf 注册、hiddify 入站、CFPilot 面板），未纳入自动生成 | ❌ 外部获取 |

- **隧道域名**：临时 quick tunnel 域名随机、重启就变，只适合调试；长期固定域名需走命名隧道，详见 `docs/tunnel-domain.md`。
- **架构自适应**：脚本按 `uname -m` 自动选 amd64/arm64 下载对应 release 资产；非 x86_64/aarch64 会报错退出。
- **防火墙兜底**：检测到 ufw 则放行并在未启用时 `--force enable`；无 ufw 的系统提示手工放 iptables/nftables。部署结尾自动做端口监听自测（OK/DOWN）。
- **端口联动**：美国站公网端口由 `.env` 的 `PORT_*` 渲染进模板；香港站编排不同，端口以 `hk-vps/conf` 模板为准。内部回源端口（US 8447、HK 10443）固定。
- **未在干净新机实跑**：二进制 latest release 资产名、防火墙实际生效尚未在空白机器完整验证一轮。
- **香港侧** **cf-relay**（20001–20008 中继）、**webring 各 Web vhost**、openvpn 遗留不在一键脚本范围，详见 `deploy/hk-vps/README.md`。

## 七、维护步骤

1. **服务端**：改 `.env` 后重跑 `server-setup.sh`，或手动改 `CONF_DIR` 配置后 `systemctl restart <svc>`。
2. **客户端**：复制 `configs/*.example.yaml`，填占位符，导入 Clash Verge / 手机客户端。
3. **优选 IP**：本机跑 cfst 直连优选 CF 边缘 IP，把可用边缘 IP 落到地区聚合组；CFPilot 面板优选走 `local/cfpilot/auto-scan.sh`（定时见 `local/launchd/cfpilot-scan.plist.example`，流程见 `docs/cfpilot.md`）。
4. **订阅后端**：本地跑 `local-server.js` 调试；边缘常驻用 `build.js` 构建后部署到 CF Worker / Pages Functions。
5. **改动后**：在 Verge 界面重载配置（或重启 Verge），规则与编排才下发到内核。

## 八、安全红线

- 真实 IP、UUID、密码、私钥、订阅 token、隧道域名、SSH 私钥路径**不得**提交仓库。
- 订阅链接不要贴到公开群、仓库、文档；旧 token 作废后立即轮换。
- 服务端凭据轮换后，旧值应在服务端立即失效；本机多份 profile / 合成配置 / sing-box 配置需同步。
- 仓库内 `*.example` 仅为骨架，不含可直接连通的凭据。
