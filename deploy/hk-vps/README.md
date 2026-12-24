# 香港节点 VPS 部署留档

> 服务端协议、端口、配置路径与 systemd 单元。真实 IP、UUID、密码、Reality 密钥以占位符表示；
> 本仓库只保留代理节点相关配置，Web 中继 / webring 等业务不在范围内。

## 服务端组件（实机核对）

| 软件 | 职责 | 监听 | 配置 / 二进制 |
|---|---|---|---|
| xray | vless Reality Vision | `127.0.0.1:10443`（nginx 443 SNI 回源，PROXY 协议） | `/usr/local/etc/xray/config.json`，`/usr/local/bin/xray` |
| xray | vless WS-TLS | `0.0.0.0:8443` | 同上 |
| xray | vless WS（CF 隧道回源） | `127.0.0.1:8444` | 同上 |
| sing-box | anytls | `:8445` | `/etc/sing-box/config.json`，`/usr/local/bin/sing-box` |
| hysteria2 | hysteria2 | UDP `8443` | `/etc/hysteria/config.yaml`，`/usr/local/bin/hysteria` |
| nginx (stream) | 443 SNI 分流 | `:443` | `/etc/nginx/stream.d/sni443.conf` |
| cloudflared | 临时隧道回源 WS 8444 | 出站隧道 | `cf-tunnel.service` |

## 凭据占位

| 占位符 | 含义 |
|---|---|
| `<HK_UUID>` | vless UUID |
| `<HK_REALITY_PRIVATE_KEY>` | Reality 私钥（服务端） |
| `<HK_REALITY_PUBLIC_KEY>` | Reality 公钥（客户端侧） |
| `<HK_REALITY_SHORT_ID>` | Reality shortId |
| `<HK_HY2_PASSWORD>` | hysteria2 密码 |
| `<HK_ANYTLS_PASSWORD>` | anytls 密码 |

## 仓库对应文件

- 配置模板：`conf/xray.example.json`、`conf/singbox.example.json`、`conf/hy2.example.yaml`
- nginx 分流：`nginx/sni443.conf.example`（stream 模块，`ssl_preread` 按 SNI 分流）
- systemd 单元：`systemd/`（xray、sing-box-anytls、hysteria、cf-tunnel、xray-iptables、hysteria-iptables）
- 一键部署：`deploy/scripts/hk-setup.sh`（读 `.env` 的 `HK_*` 变量）

## 端口与放行

- TCP：443（SNI 分流）、8443（WS-TLS）、8445（anytls）
- UDP：8443（hysteria2）
- 机内 iptables 由 `xray-iptables.service` / `hysteria-iptables.service`（oneshot）放行；
  云厂商安全组需在控制台另放上述端口。

## 排障要点

- **Reality 节点 Timeout**：根因常是 mihomo 内核默认不在 ClientHello 带 X25519MLKEM768 key share，
  被服务端 xray（≥26.9.9）Reality 前置校验静默回落。客户端 `reality-opts` 加
  `support-x25519mlkem768: true`（sing-box 同参数可通）。
- 服务端版本：Xray 26.11.9、sing-box 1.14.9、nginx 1.20.1。

## 不在本仓库范围

- **cf-relay**（20001–20008 多地区中继）：出站连上游 CF Worker / proxyip，属另一套中继业务，配置与上游凭据未纳入。
- **webring 各 vhost**（go/backup/report/nav/control/ip/risk 等域名反代到本机 Node 端口）：Web 业务，未纳入。
- openvpn（UDP 1194，遗留，无在线客户端）、Komari 远程控制、doh、crowdsec 等：不在代理体系内。
