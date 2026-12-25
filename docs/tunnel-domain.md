# 隧道域名：随机（临时）vs 固定（命名隧道）

> 对应服务端 `cf-tunnel` 单元。回答两个问题：域名能不能随机？能不能脚本自动固定？

## 两种隧道形态

### 1. 临时 Quick Tunnel（域名随机）

```bash
cloudflared tunnel --url http://127.0.0.1:8444
```

- 域名形如 `<random>-<random>.trycloudflare.com`，由 CF 侧随机分配。
- **每次启动 / 重启 / 断线重连都会换一个新域名**，不保留。
- 无需 CF 账号、无需自有域名，零配置即可用。
- 缺点：客户端配置里的 server 域名每次都要跟着改；隧道一重启，旧域名立刻失效。
- 适用：一次性测试、临时回源演示、调试，**不适合长期运行**。

### 2. 命名隧道 Named Tunnel（域名固定）

在 CF 账号下创建一条**固定**隧道，绑定自有域名的子域，用 token 模式启动。

- 域名永久不变，客户端配置写死一次即可，重启隧道不换名。
- 前提：有一个托管在该 Cloudflare 账号下的域名（如 `example.com`）。

创建步骤（CF 控制台）：

1. **Zero Trust → Networks → Tunnels → 创建隧道**，记下隧道 token。
2. **绑定公共主机名**：子域（如 `ws1.example.com`）→ 回源 `http://127.0.0.1:8444`。
3. 服务端 systemd 单元把临时 `--url` 换成 token 模式：
   ```bash
   cloudflared tunnel run --token <TUNNEL_TOKEN>
   ```
4. 把该子域填进客户端模板的 `<*_TUNNEL_HOSTNAME>` 占位。

## 本仓库现状

- 两台 VPS 的隧道单元支持两种形态，按 `.env` 是否填 token 自动切换：
  - **留空 token**：临时 quick tunnel（`--url http://127.0.0.1:8444/8447`），域名随机、重启即变。
  - **填了 token**：命名隧道（`tunnel run --token <TOKEN>`），域名固定；脚本把 token 写入 `/etc/cloudflared/tunnel.env`（权限 600），systemd 单元通过 `EnvironmentFile` 读取。
- 客户端模板里的 `<HK_TUNNEL_HOSTNAME>` / `<US_TUNNEL_HOSTNAME>`：
  - 临时隧道：服务端起来后从隧道日志取新域名，**手工回填**；
  - 命名隧道：一次填好，之后不再动。

### 命名隧道落地步骤（本仓库）

1. CF 控制台 **Zero Trust → Networks → Tunnels → 创建隧道**，复制隧道 token。
2. 填入 `.env`：香港 `HK_TUNNEL_TOKEN=<token>`，美国 `US_TUNNEL_TOKEN=<token>`。
3. 在隧道公共主机名绑定子域（如 `ws1.example.com`）→ 回源 `http://127.0.0.1:8444`（HK）/ `8447`（US）。
4. 重跑对应部署脚本，隧道单元即切换为 token 模式；客户端模板的隧道域名填绑定好的子域。

## 脚本自动化边界（为什么建隧道仍要控制台）

- Quick tunnel 的域名是 CF 侧分配的临时名，脚本拿不到稳定值，也无法保留——这是形态决定的。
- 命名隧道的 token 与主机名需要在 CF 控制台（或带 Zone/DNS 权限的 CF API）创建；部署脚本只能**消费**已有的 token 起服务，不能替你在 CF 账号里凭空建隧道。
- 结论：要长期用，就走命名隧道；临时隧道只留作调试退路。

## 从临时域名切到固定域名：踩坑清单

临时隧道换命名隧道，坑不在服务端起隧道，而在**旧域名残留**和**两套路由打架**。逐项核对：

### 1. 旧临时域名要全链路清掉，不能只改服务端

`*.trycloudflare.com` 旧域名散落在多处，只改 VPS 服务端不会生效，需同步：

- 客户端 / 订阅模板里的 `server` 域名；
- 订阅生成脚本（mac.yaml / ios.yaml 一类）里的隧道域名引用；
- `fake-ip-filter` 与分流规则里写死的旧域名；
- 对外订阅链接 / 二维码里引用的后端域名；
- 面板 / 上游组件配置里填的回源域名。

漏一处，那条线路仍指向已失效的旧域名，表现为节点超时 `000`。

### 2. token 模式不要和本地 ingress config.yml 混用

- 命名隧道走 **token 模式**，路由（公共主机名 → 回源端口）在 CF 控制台管理，本地不再维护 `config.yml` 的 ingress；
- 若同时保留旧的本地 ingress 配置，两套路由可能打架，回源落到错误端口；
- 迁移后确认 token 模式生效，再删旧的本地隧道配置与旧 plist。

### 3. 换账号 / 迁移后清旧凭据残留

- 旧账号隧道的 `cert.pem`、授权证书、旧 token、旧自启 plist 残留，可能导致新隧道回源鉴权失败；
- token 模式不读旧文件；确认无需回滚后，清理 `~/.cloudflared/` 下旧隧道残留（先备份）。

### 4. DNS 与权限前提

- 绑定子域的域名，其 NS 必须托管在同一个 CF 账号下；跨账号域名无法直接绑到本账号隧道；
- 建隧道 / 绑 DNS 的 API Token 需带 **Tunnel 写权限**与 **Zone.DNS 编辑权限**；只有 Workers 权限不够。

### 5. 切换后下发与防劫持

- 客户端侧改完域名要**重载配置或重启 Verge/客户端**，规则与节点才下发到内核；
- 新域名加入 `fake-ip-filter`，避免被 fake-ip 劫持；本站域名分流走 DIRECT。

### 6. 端口与防火墙不受影响

域名切换不改服务端监听端口、本机 iptables/ufw 与云厂商安全组；这些沿用原有放行规则即可。

### 切换核对清单

- [ ] CF 控制台建好命名隧道，复制 token；
- [ ] 公共主机名绑定子域 → 正确回源端口；
- [ ] `.env` 填入对应 `*_TUNNEL_TOKEN`，重跑部署脚本切 token 模式；
- [ ] 客户端 / 订阅模板 / 生成脚本 / fake-ip-filter / 规则里的旧域名全部替换；
- [ ] 重载客户端配置，逐条节点验证回源正常；
- [ ] 旧临时隧道、旧凭据、旧 ingress 配置备份后清理。
