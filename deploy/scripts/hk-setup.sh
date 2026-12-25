#!/usr/bin/env bash
# ============================================================
# 香港 VPS 一键部署（Ubuntu/Debian，root 或 sudo）
# 组件：xray（Reality/WS-TLS/WS-CF）、sing-box anytls、hysteria2、nginx 443 SNI 分流、cf-tunnel 回源。
# 用法：
#   cp .env.example .env   # 填 HK_* 变量
#   sudo bash deploy/scripts/hk-setup.sh
# 说明：本脚本只部署代理节点；机器上若另有 webring/relay 等 Web 业务，不在本脚本范围。
# ============================================================
set -euo pipefail

ENV_FILE="${ENV_FILE:-.env}"
if [[ ! -f "$ENV_FILE" ]]; then
  echo "未找到 $ENV_FILE：先 cp .env.example .env 并填好凭据" >&2; exit 1
fi
# shellcheck disable=SC1090
source "$ENV_FILE"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
HK="$REPO_ROOT/deploy/hk-vps"

[[ "$(id -u)" -eq 0 ]] && SUDO="" || SUDO="sudo"

# ---------- 凭据空值自动生成（已填的不覆盖；Reality 私钥待装完 xray 再生成）----------
gen_uuid() { cat /proc/sys/kernel/random/uuid; }
gen_pw() { openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 24; }
gen_shortid() { openssl rand -hex 8; }
HK_UUID="${HK_UUID:-$(gen_uuid)}"
HK_HY2_PASSWORD="${HK_HY2_PASSWORD:-$(gen_pw)}"
HK_ANYTLS_PASSWORD="${HK_ANYTLS_PASSWORD:-$(gen_pw)}"
HK_REALITY_SHORT_ID="${HK_REALITY_SHORT_ID:-$(gen_shortid)}"
HK_REALITY_PRIVATE_KEY="${HK_REALITY_PRIVATE_KEY:-}"
HK_REALITY_PUBLIC_KEY="${HK_REALITY_PUBLIC_KEY:-}"

# ---------- 1. 依赖 ----------
echo "==> 安装基础依赖"
$SUDO apt-get update -y
$SUDO apt-get install -y curl tar unzip openssl nginx jq

# ---------- 2. 二进制到 /usr/local/bin ----------
case "$(uname -m)" in
  x86_64|amd64) ARCH="amd64";;
  aarch64|arm64) ARCH="arm64";;
  *) echo "!! 不支持的架构 $(uname -m)，请改脚本 ARCH" >&2; exit 1;;
esac
echo "==> 准备二进制（架构 $ARCH）"
install_xray() {
  if command -v xray >/dev/null 2>&1; then return; fi
  local t; t="$(mktemp -d)"
  curl -fsSL -o "$t/xray.zip" "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-$ARCH.zip"
  unzip -o "$t/xray.zip" -d "$t" xray
  $SUDO install -m 0755 "$t/xray" /usr/local/bin/xray
}
install_singbox() {
  if [[ -x /usr/local/bin/sing-box ]]; then return; fi
  local ver="${SINGBOX_VERSION:-1.14.9}" t; t="$(mktemp -d)"
  curl -fsSL -o "$t/sb.tar.gz" "https://github.com/SagerNet/sing-box/releases/download/v$ver/sing-box-$ver-linux-$ARCH.tar.gz"
  tar -xzf "$t/sb.tar.gz" -C "$t"
  $SUDO install -m 0755 "$t/sing-box-$ver-linux-$ARCH/sing-box" /usr/local/bin/sing-box
}
install_hysteria() {
  if [[ -x /usr/local/bin/hysteria ]]; then return; fi
  curl -fsSL -o /usr/local/bin/hysteria \
    "https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-$ARCH"
  $SUDO chmod +x /usr/local/bin/hysteria
}
install_cloudflared() {
  if [[ -x /usr/local/bin/cloudflared ]]; then return; fi
  curl -fsSL -o /usr/local/bin/cloudflared \
    "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$ARCH"
  $SUDO chmod +x /usr/local/bin/cloudflared
}
install_xray; install_singbox; install_hysteria; install_cloudflared

# ---------- 2.5 生成 Reality 密钥对（未填则自动）----------
if [[ -z "$HK_REALITY_PRIVATE_KEY" ]]; then
  KV="$(/usr/local/bin/xray x25519 2>/dev/null || true)"
  HK_REALITY_PRIVATE_KEY="$(echo "$KV" | sed -nE 's/.*Private[ _]?[Kk]ey:[[:space:]]*//p' | head -1)"
  HK_REALITY_PUBLIC_KEY="$(echo "$KV" | sed -nE 's/.*Public[ _]?[Kk]ey:[[:space:]]*//p' | head -1)"
  if [[ -z "$HK_REALITY_PRIVATE_KEY" || -z "$HK_REALITY_PUBLIC_KEY" ]]; then
    echo "!! Reality 密钥对生成失败，请手动运行 /usr/local/bin/xray x25519 并填回 .env"; exit 1
  fi
fi

# ---------- 3. 证书 ----------
echo "==> 准备证书"
$SUDO mkdir -p /root/certs /etc/hysteria /usr/local/etc/xray /etc/sing-box
if [[ ! -f /root/certs/cert.pem ]]; then
  $SUDO openssl ecparam -genkey -name prime256v9 -out /root/certs/key.pem
  $SUDO openssl req -new -x509 -days 3650 -key /root/certs/key.pem \
    -out /root/certs/cert.pem -subj "/CN=hk.local"
fi
$SUDO cp -n /root/certs/cert.pem /etc/hysteria/server.crt
$SUDO cp -n /root/certs/key.pem  /etc/hysteria/server.key
$SUDO mkdir -p /var/log/xray

# ---------- 4. 渲染配置 ----------
echo "==> 渲染服务端配置"
render() { # <模板> <目标>
  $SUDO cp "$HK/conf/$1" "$2"
  $SUDO sed -i \
    -e "s#<HK_UUID>#${HK_UUID}#g" \
    -e "s#<HK_REALITY_PRIVATE_KEY>#${HK_REALITY_PRIVATE_KEY}#g" \
    -e "s#<HK_REALITY_SHORT_ID>#${HK_REALITY_SHORT_ID}#g" \
    -e "s#<HK_HY2_PASSWORD>#${HK_HY2_PASSWORD}#g" \
    -e "s#<HK_ANYTLS_PASSWORD>#${HK_ANYTLS_PASSWORD}#g" \
    "$2"
}
render xray.example.json    /usr/local/etc/xray/config.json
render singbox.example.json /etc/sing-box/config.json
render hy2.example.yaml     /etc/hysteria/config.yaml

# nginx SNI 分流：有 Web 域名才挂 web_entry 分支；留空则纯代理，default 全走 xray
$SUDO mkdir -p /etc/nginx/stream.d
if [[ -n "${WEB_DOMAIN_1:-}" || -n "${WEB_DOMAIN_2:-}" ]]; then
  $SUDO cp "$HK/nginx/sni443.conf.example" /etc/nginx/stream.d/sni443.conf
  $SUDO sed -i \
    -e "s#<WEB_DOMAIN_1>#${WEB_DOMAIN_1:-}#g" \
    -e "s#<WEB_DOMAIN_2>#${WEB_DOMAIN_2:-}#g" \
    /etc/nginx/stream.d/sni443.conf
else
  $SUDO tee /etc/nginx/stream.d/sni443.conf >/dev/null <<'EOF'
upstream xray_reality { server 127.0.0.1:10443; }
server {
    listen 443;
    listen [::]:443;
    ssl_preread on;
    proxy_pass http://xray_reality;
    proxy_protocol on;
    proxy_connect_timeout 5s;
    proxy_timeout 12h;
    proxy_socket_keepalive on;
}
EOF
fi

# 确保 nginx.conf 顶层引入 stream.d（幂等，已存在则不重复追加）
NGINX_CONF=/etc/nginx/nginx.conf
if ! $SUDO grep -q 'include /etc/nginx/stream.d/\*.conf;' "$NGINX_CONF"; then
  $SUDO tee -a "$NGINX_CONF" >/dev/null <<'EOF'

stream {
    include /etc/nginx/stream.d/*.conf;
}
EOF
fi

# ---------- 5. systemd ----------
echo "==> 安装并启用 systemd 服务"
for u in xray sing-box-anytls hysteria xray-iptables hysteria-iptables; do
  $SUDO cp "$HK/systemd/$u.service" "/etc/systemd/system/$u.service"
done

# 隧道：填了 HK_TUNNEL_TOKEN 走命名隧道（固定域名），否则临时 quick tunnel（域名随机）
if [[ -n "${HK_TUNNEL_TOKEN:-}" ]]; then
  $SUDO mkdir -p /etc/cloudflared
  $SUDO tee /etc/cloudflared/tunnel.env >/dev/null <<EOF
TUNNEL_TOKEN=${HK_TUNNEL_TOKEN}
EOF
  $SUDO chmod 600 /etc/cloudflared/tunnel.env
  $SUDO cp "$HK/systemd/cf-tunnel-named.service" /etc/systemd/system/cf-tunnel.service
  echo "==> 隧道：命名隧道（token 模式，固定域名）"
else
  $SUDO cp "$HK/systemd/cf-tunnel.service" /etc/systemd/system/cf-tunnel.service
  echo "==> 隧道：临时 quick tunnel（域名随机、重启即变；填 HK_TUNNEL_TOKEN 即固定域名）"
fi

$SUDO systemctl daemon-reload
for u in xray sing-box-anytls hysteria cf-tunnel; do
  $SUDO systemctl enable --now "$u"
done
for u in xray-iptables hysteria-iptables; do
  $SUDO systemctl enable --now "$u" || true
done

# ---------- 5.5 防火墙兜底 ----------
# xray-iptables / hysteria-iptables 已放行 TCP 443、UDP 8443；anytls 8445 TCP 补放行。
if command -v ufw >/dev/null 2>&1; then
  $SUDO ufw allow 443/tcp  || true
  $SUDO ufw allow 8443/udp || true
  $SUDO ufw allow 8445/tcp || true
  $SUDO ufw status | grep -q "Status: active" || $SUDO ufw --force enable || true
else
  $SUDO iptables -C INPUT -p tcp --dport 8445 -j ACCEPT 2>/dev/null || $SUDO iptables -A INPUT -p tcp --dport 8445 -j ACCEPT
fi

# ---------- 6. nginx 校验重载 ----------
echo "==> 校验并重载 nginx"
$SUDO nginx -t
$SUDO systemctl reload nginx || $SUDO systemctl restart nginx

# ---------- 6.5 端口监听自测 ----------
echo "==> 端口监听自测"
probe_port() { # <端口> <协议> <说明>
  local p="$1" proto="$2" label="$3"
  if ss -lntu 2>/dev/null | grep -q ":${p}\b"; then
    echo "  [OK]   ${label} :${p}/${proto}"
  else
    echo "  [DOWN] ${label} :${p}/${proto}（检查 systemctl 状态与日志）"
  fi
}
probe_port 443   tcp "nginx(SNI)"
probe_port 8443  udp "hysteria2"
probe_port 8445  tcp "anytls"
probe_port 10443 tcp "reality(回源)"

echo "==> 完成。核验："
echo "  systemctl status xray sing-box-anytls hysteria cf-tunnel nginx"
echo "  ss -lntup | grep -E '443|8443|8444|8445'; ss -lnudp | grep 8443"
echo "提示：云厂商安全组需另放行 TCP 443/8445、UDP 8443。"

echo
echo "==> 凭据回显（客户端配置需要填，妥善保存；私钥只在服务端）"
echo "  UUID            = $HK_UUID"
echo "  Reality 公钥    = $HK_REALITY_PUBLIC_KEY"
echo "  Reality shortId = $HK_REALITY_SHORT_ID"
echo "  hy2 密码        = $HK_HY2_PASSWORD"
echo "  anytls 密码     = $HK_ANYTLS_PASSWORD"
