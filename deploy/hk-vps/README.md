# 香港节点 VPS 部署留档

> 服务端协议、端口与配置路径说明。真实 IP、UUID、密码、Reality 密钥以占位符表示，
> 服务端配置原件保留在 VPS 本机，本仓库不提供可直接连通的服务端凭据。

## 服务器

- 地址：`<HK_SERVER_IP>`
- 客户端侧 UUID：`<HK_UUID>`；Hy2 密码 `<HK_HY2_PASSWORD>`；AnyTLS 密码 `<HK_ANYTLS_PASSWORD>`
- Reality 公钥 `<HK_REALITY_PUBLIC_KEY>`、shortId `<HK_REALITY_SHORT_ID>`

## 入站协议与端口

| 协议 | 监听 / 端口 | 服务端配置文件 | 说明 |
|---|---|---|---|
| vless Reality | 127.0.0.1:10443 | `/usr/local/etc/xray/config.json` | nginx 443 SNI 分流回源 |
| vless WS-TLS | 0.0.0.0:8443 | 同上 | 直连 WS |
| vless WS（CF 隧道回源） | 127.0.0.1:8444 | 同上 | 仅隧道回源 |
| vless TLS ×8（cf-relay） | 20001–20008 | `/root/cfrelay/config.json` | 出站回上游 Worker |
| anytls | 8445 | `/etc/sing-box/config.json` | |
| hysteria2 | UDP 8443 | `/etc/hysteria/config.yaml`、`/etc/hysteria/password` | |
| openvpn（遗留） | UDP 1194 | `/etc/openvpn/server/server.conf` | 无在线客户端在用，证书体系待后续处理 |

## 排障要点

- **Reality 节点 Timeout**：根因通常不是凭据或端口，而是 mihomo 内核默认不在 Reality ClientHello
  里带 X25519MLKEM768 key share，被服务端 xray（≥26.9.9）的 Reality 前置校验静默回落。
  客户端侧 `reality-opts` 需加 `support-x25519mlkem768: true`（本机 sing-box 同参数可通）。
- 凭据轮换后，服务端旧凭据在 `.bak-20261224` 目录备份；本机 Verge profile / 合成配置 / 旧 profile、
  sing-box 配置同步留有 `.bak-credrot-20261224`。

## 安全注意

- 别人拿凭据直接连远端服务端，不经过本机；服务端凭据轮换后旧值立即失效。
- 上游 CF Worker 出站若复用旧 uuid，需在 CF 后台同步更换 Worker 端鉴权。
