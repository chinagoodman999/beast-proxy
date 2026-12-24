# 人工操作分步指南（脚本替代不了的部分）

> 服务端脚本自动完成的部分见 README「6.1 服务端」。本文只列**必须人去控制台 / 客户端 / 外部组件**操作的环节，按部署顺序排列。
> 标注 ❗ 的是外部组件，其部署不在本仓库自动化范围，取值按各组件自身文档。

## 1. 云厂商安全组放行端口（控制台）

脚本只放行本机 ufw / iptables，**云厂商外层安全组必须单独加规则**，否则公网直连节点超时。

### 香港 VPS 入站放行

| 协议 | 端口 | 用途 |
|---|---|---|
| TCP | 443 | nginx SNI 分流（Reality 回源） |
| TCP | 8443 | WS-TLS |
| TCP | 8445 | anytls |
| UDP | 8443 | hysteria2 |

### 美国 AWS 入站放行

| 协议 | 端口 | 用途 |
|---|---|---|
| TCP | 8444 | vless Reality Vision |
| TCP | 8445 | WS-TLS |
| TCP | 8446 | anytls |
| UDP | 8443 | hysteria2 |
| TCP | 22 | SSH（别把自己锁在外面） |

### AWS 控制台步骤

1. EC2 → 选中实例 → 安全组 → 编辑入站规则。
2. 按上表逐条新增：类型选「自定义 TCP / 自定义 UDP」，填端口范围，源 `0.0.0.0/0`（或按需收紧）。
3. 保存后规则即时生效；其它云厂商（阿里云 / 腾讯云 / 雨云等）在控制台「防火墙 / 安全组」入站规则同理。

## 2. 服务端回显凭据回填客户端

部署脚本结尾会回显生成的凭据，按下表填进客户端模板占位符（HK / US 各一套）：

| 脚本回显项 | 客户端占位符 |
|---|---|
| UUID | `<HK_UUID>` / `<US_UUID>` |
| Reality 公钥 | `<HK_REALITY_PUBLIC_KEY>` / `<US_REALITY_PUBLIC_KEY>` |
| Reality shortId | `<HK_REALITY_SHORT_ID>` / `<US_REALITY_SHORT_ID>` |
| hy2 密码 | `<HK_HY2_PASSWORD>` / `<US_HY2_PASSWORD>` |
| anytls 密码 | `<HK_ANYTLS_PASSWORD>` / `<US_ANYTLS_PASSWORD>` |

另外两项要自己填（不是脚本生成的）：

| 占位符 | 取值 |
|---|---|
| `<HK_SERVER_IP>` / `<US_SERVER_IP>` | 两台 VPS 的公网 IP |
| `<HK_TUNNEL_HOSTNAME>` / `<US_TUNNEL_HOSTNAME>` | 隧道绑定的子域（命名隧道固定；临时隧道从隧道日志取随机名） |

## 3. Mac 客户端导入（Clash Verge Rev）

1. `cp configs/clash-mac.example.yaml configs/clash-mac.yaml`，按第 2 节填好所有占位符。
2. 打开 Verge Rev → 订阅页 → 导入本地文件（或新建订阅选本地文件），选中 `clash-mac.yaml`。
3. 在「代理」页手动选一个节点，验证连通性与出口 IP。
4. 之后每次改配置，在 Verge 里**重载配置**（或重启 Verge），规则与编排才下发到内核。

## 4. iOS 客户端导入

1. 复制 `configs/clash-ios.example.yaml` 填占位符；iOS 无本地进程，模板已去掉 hiddify / usque 项。
2. 在手机客户端（Shadowrocket / mihomo / Stash 等）导入：扫码、粘贴订阅链接或选本地文件。
3. 首次连接允许 VPN / 隧道权限，选节点验证连通。

## 5. ❗ WARP 私钥（外部组件）

- 模板里 5 条 `warp` 节点**只需填 `private-key`**；`public-key`、endpoint `server`、IPv4/IPv6 地址都是 Cloudflare 公共值，已在模板写死。
- 私钥来源：用 `wgcf` 注册 WARP 身份生成 WireGuard 配置，取其中的 `private_key`；或从 WARP 官方客户端导出。
- 需要多独立身份时，每条 warp 节点填各自的私钥。
- WARP 注册与身份管理不在本仓库脚本范围内。

## 6. ❗ Hiddify 入站密钥（外部组件）

- 模板 `hiddify` 节点：SOCKS5 `127.0.0.1:12334`，username `hiddify`，password 占位 `<HIDDIFY_PASSWORD>`。
- 密钥从 Hiddify 服务端入站配置 / 客户端认证信息里取；Hiddify 本体部署不在本仓库范围。

## 7. ❗ CFPilot provider 接入

- 客户端 `proxy-providers` 段地址：
  ```
  https://<CFPILOT_PANEL_DOMAIN>/sub/<CFPILOT_TOKEN>?target=clash
  ```
- 面板域名与订阅 token 来自 CFPilot 部署后的面板；CFPilot 部署步骤见 `docs/cfpilot.md`。
- 把占位替换成真实域名与 token 即可，Verge 会自动拉取该 provider 节点。

## 8. 命名隧道（固定域名）

建隧道、绑子域、拿 token 的完整控制台步骤见 `docs/tunnel-domain.md`；脚本只负责消费 token 起固定域名服务。
