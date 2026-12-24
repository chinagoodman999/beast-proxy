# 代理防蹭与加固留档

> 记录本机 / 隧道 / 远端服务端的暴露面排查与凭据轮换结论。敏感值已占位化。

## 一、排查结论

### 本机 / 隧道侧（未对外暴露，安全）

- 本地代理端口（usque HTTP 8080 / SOCKS5 1080、mihomo 7897/64853、hiddify 12334、CFPilot 19726）
  全部只监听 `127.0.0.1`，`allow-lan: false`，局域网与公网都连不上本机代理。
- cloudflared 隧道只把本站域名反代到本机服务（自带鉴权），未把代理端口挂到公网，兜底 404。
- 公开代码 / 仓库不出现 uuid、订阅域名、密码。
- CFPilot 订阅链接匿名访问返回 404。

### 真正可能被蹭的远端服务端

别人直接拿凭据连远端服务端，不经过本机。两台自有 VPS 的入站凭据见 `deploy/hk-vps/`、`deploy/us-aws/`。

## 二、凭据轮换（香港 VPS）

- vless uuid、anytls 密码、hysteria2 密码均已轮换；旧值在服务端失效。
- 服务端各配置同目录 `.bak-20261224` 备份；本机 Verge profile / 合成配置 / 旧 profile、sing-box 配置
  留有 `.bak-credrot-20261224`。
- 复测：四服务 `xray / cf-relay / sing-box-anytls / hysteria` 全部 active，端口监听正常；
  旧 uuid 连接被服务端拒绝（`invalid request user id`）。

### 遗留 / 待办

1. 上游 CF Worker 凭据：cfrelay 出站与本地出站连上游 Worker 仍用旧 uuid，需在 CF 后台同步更换 Worker 端鉴权。
2. Reality Timeout：已通过客户端 `support-x25519mlkem768: true` 修复（详见 hk-vps 排障要点）。
3. openvpn 证书：无客户端在用，需要时再吊销旧证书并重签。
4. 白名单、关闭多余端口等收口动作按需执行。

## 三、CFPilot 面板（自建 CF Pages/Workers）

- 现状：两个后端项目可能离线或被删，匿名访问 404。
- 若继续使用：登 CF 控制台恢复对应 Pages/Workers，重置订阅 token / 节点 uuid，旧链接作废；
  订阅链接不要贴到公开群、仓库、文档。
- 若不再使用：在 Clash Verge 中移除 cfpilot provider，避免旧缓存节点被误选；CF 后台删除或停用对应项目。
