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

: "${HK_UUID:?缺 HK_UUID}"
: "${HK_REALITY_PRIVATE_KEY:?缺 HK_REALITY_PRIVATE_KEY}"
: "${HK_REALITY_SHORT_ID:?缺 HK_REALITY_SHORT_ID}"
: "${HK_HY2_PASSWORD:?缺 HK_HY2_PASSWORD}"
: "${HK_ANYTLS_PASSWORD:?缺 HK_ANYTLS_PASSWORD}"

# ---------- 1. 依赖 ----------
echo "==> 安装基础依赖"
$SUDO apt-get update -y
$SUDO apt-get install -y curl tar unzip openssl nginx jq

# ---------- 2. 二进制到 /usr/local/bin ----------
echo "==> 准备二进制"
ARCH="amd64"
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

# nginx SNI 分流（Web 域名占位；纯代理时留空，模板 default 已走 xray）
$SUDO mkdir -p /etc/nginx/stream.d
$SUDO cp "$HK/nginx/sni443.conf.example" /etc/nginx/stream.d/sni443.conf
$SUDO sed -i \
  -e "s#<WEB_DOMAIN_1>#${WEB_DOMAIN_1:-_}#g" \
  -e "s#<WEB_DOMAIN_2>#${WEB_DOMAIN_2:-_}#g" \
  /etc/nginx/stream.d/sni443.conf

# ---------- 5. systemd ----------
echo "==> 安装并启用 systemd 服务"
for u in xray sing-box-anytls hysteria cf-tunnel xray-iptables hysteria-iptables; do
  $SUDO cp "$HK/systemd/$u.service" "/etc/systemd/system/$u.service"
done
$SUDO systemctl daemon-reload
for u in xray sing-box-anytls hysteria cf-tunnel; do
  $SUDO systemctl enable --now "$u"
done
for u in xray-iptables hysteria-iptables; do
  $SUDO systemctl enable --now "$u" || true
done

# ---------- 6. nginx 校验重载 ----------
echo "==> 校验并重载 nginx"
$SUDO nginx -t
$SUDO systemctl reload nginx || $SUDO systemctl restart nginx

echo "==> 完成。核验："
echo "  systemctl status xray sing-box-anytls hysteria cf-tunnel nginx"
echo "  ss -lntup | grep -E '443|8443|8444|8445'; ss -lnudp | grep 8443"
echo "提示：云厂商安全组需另放行 TCP 443/8443/8445、UDP 8443。"
