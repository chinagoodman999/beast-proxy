# 美国节点（AWS us-east-2）部署留档

> 服务端部署目录与协议说明。真实 IP、UUID、密码、Reality 密钥、SSH 私钥均以占位符表示，
> 实际值保存在本机私密备份与服务端配置中，不要提交到公开仓库。

## 服务器

- 地域：AWS us-east-2（俄亥俄）
- 登录：`ssh -i <SSH_KEY_PEM> ubuntu@<US_SERVER_IP>`
- 二进制目录：`/opt/proxy/bin/`（xray、sing-box、hysteria、cloudflared）
- 配置目录：`/opt/proxy/conf/`（对应本仓库 `conf/` 下的 `*.example`）
- 证书目录：`/opt/proxy/certs/`（cert.pem / key.pem，本机生成后上传；该机 openssl RSA provider 损坏，不能在本机签证书）
- systemd：`xray` / `hysteria` / `sing-box` / `cloudflared`，均 `enable --now`

## 节点与端口

| 节点 | 协议 | 端口 | 服务端进程 | 配置 |
|---|---|---|---|---|
| US-Hy2 美国 | hysteria2 | UDP 8443 | hysteria | `conf/hy2.example.yaml` |
| US-Reality 美国Vision | vless reality vision | TCP 8444 | xray | `conf/xray.example.json` |
| US-WS 美国直连 | vless ws TLS | TCP 8445 | xray | `conf/xray.example.json` |
| US-AnyTLS 美国 | anytls | TCP 8446 | sing-box | `conf/singbox.example.json` |
| US-CF 美国隧道 | vless ws 无 TLS 回源 | cloudflared → 127.0.0.1:8447 | xray ws-cf | `conf/xray.example.json` |

> 端口避让：nginx 已占 80/443/8081-8084。

## 凭据（占位，部署时替换）

| 项 | 占位符 |
|---|---|
| UUID | `<US_UUID>` |
| Reality 私钥 | `<US_REALITY_PRIVATE_KEY>` |
| Reality 公钥（客户端侧） | `<US_REALITY_PUBLIC_KEY>` |
| Reality shortId | `<US_REALITY_SHORT_ID>` |
| Hy2 密码 | `<US_HY2_PASSWORD>` |
| AnyTLS 密码 | `<US_ANYTLS_PASSWORD>` |

## systemd 单元

见 `systemd/` 目录：

- `xray.service`：`xray run -config /opt/proxy/conf/xray.json`
- `hysteria.service`：`hysteria server -c /opt/proxy/conf/hy2.yaml`
- `sing-box.service`：`sing-box run -c /opt/proxy/conf/singbox.json`
- `cloudflared.service`：临时隧道 `cloudflared tunnel --url http://localhost:8447 --no-autoupdate`

均 `Restart=on-failure`。

## 待办 / 注意

- [ ] AWS 安全组入站放行：TCP 8444/8445/8446、UDP 8443（仅放行 22 时直连节点公网超时，CF 隧道出站可通）。
- [ ] 放行后实测五节点出口 IP。
- [ ] cloudflared 临时隧道域名重启会变，客户端侧需同步更新 `<US_TUNNEL_HOSTNAME>`。
- 上线新节点后，把 `*.example` 复制为服务端真实配置并填入占位符，再 `systemctl restart <service>`。
