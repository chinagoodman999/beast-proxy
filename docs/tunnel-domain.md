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

- 两台 VPS 的 `cf-tunnel` 单元当前是**临时 quick tunnel**（`--url http://127.0.0.1:8444`），域名随机。
- 客户端模板里的 `<HK_TUNNEL_HOSTNAME>` / `<US_TUNNEL_HOSTNAME>`：
  - 临时隧道：服务端起来后从隧道日志取新域名，**手工回填**；
  - 命名隧道：一次填好，之后不再动。

## 脚本自动化边界（为什么域名不能"随机固定"）

- Quick tunnel 的域名是 CF 侧分配的临时名，脚本拿不到稳定值，也无法保留——这是形态决定的，不是脚本没写。
- 命名隧道的 token 与主机名需要在 CF 控制台（或带 Zone/DNS 权限的 CF API）创建；部署脚本只能**消费**已有的 token 起服务，不能替你在 CF 账号里凭空建一条固定隧道。
- 结论：要长期用，就走命名隧道；临时隧道只留作调试退路。
