# Cloudflare Tunnel 内网穿透迁移留档

> 隧道由旧账号 / 旧域名迁移到新账号 / 新域名的记录。隧道 ID、账号 ID、token、旧域名均占位化。

## 当前生效配置

| 项 | 值 |
| --- | --- |
| 公网入口 | `https://<YOUR_DOMAIN>/<PATH>` |
| 回源地址 | `http://127.0.0.1:<LOCAL_PORT>`（本地服务，自带 Bearer 鉴权） |
| 隧道类型 | cloudflared，**token 模式**（路由在 CF 控制台管理，本地不用 ingress config.yml） |
| 本机进程 | `cloudflared tunnel run`（TUNNEL_TOKEN 环境变量注入） |
| 开机自启 | LaunchAgent（KeepAlive、RunAtLoad） |
| Token 备份 | `~/.cloudflared/<tunnel>.token`（权限 600） |

## 验证

- 本地源站未带鉴权 → 401（正常鉴权响应）；公网访问同样 401，响应体与本地一致，链路通：
  CF 边缘 → 新隧道 → 本机回源端口。
- 隧道连接多条 `Registered tunnel connection`，控制台状态 Healthy。

## 旧隧道（已停用，保留备份以便回滚）

- 旧账号隧道凭据、授权证书、旧本地 ingress 配置、旧自启 plist 均在备份目录保留。
- 新隧道为 token 模式，不读取旧文件；确认无需回滚后可清理 `~/.cloudflared/` 下旧残留。

## 常用维护命令

```bash
# 查看隧道日志
tail -f ~/Library/Logs/cloudflared-new.log

# 重启隧道自启
launchctl unload ~/Library/LaunchAgents/<tunnel>.plist
launchctl load   ~/Library/LaunchAgents/<tunnel>.plist

# 手动临时跑（调试用）
cloudflared tunnel run --token "$(cat ~/.cloudflared/<tunnel>.token)"
```

## 分流规则

- 本站域名走 DIRECT（本机访问直连 CF 边缘，不走代理）。
- fake-ip-filter 加入本站域名，避免被 fake-ip 劫持。
- 规则改动后在 Verge 界面重载一次配置或重启 Verge 才生效。
