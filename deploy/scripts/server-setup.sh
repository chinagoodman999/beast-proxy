#!/usr/bin/env bash
# ============================================================
# 服务端一键部署（Ubuntu/Debian，root 或 sudo）
# 流程：读 .env -> 建目录 -> 装二进制 -> 渲染配置 -> 自签证书 -> 装 systemd -> 起服务 -> 放行端口
# 用法：
#   cp .env.example .env &&  # 填好凭据
#   sudo bash deploy/scripts/server-setup.sh
# 说明：脚本以本仓库 us-aws 这套协议（xray / sing-box / hysteria2 / cloudflared）为基线；
#       下载链接取官方 latest release，若发行版架构不同请改顶部变量。
# ============================================================
set -euo pipefail

# ---------- 1. 读取变量 ----------
ENV_FILE="${ENV_FILE:-.env}"
if [[ ! -f "$ENV_FILE" ]]; then
  echo "未找到 $ENV_FILE：先 cp .env.example .env 并填好凭据" >&2; exit 1
fi
# shellcheck disable=SC1090
source "$ENV_FILE"

DEPLOY_REGION="${DEPLOY_REGION:-us}"
BIN_DIR="${BIN_DIR:-/opt/proxy/bin}"
CONF_DIR="${CONF_DIR:-/opt/proxy/conf}"
CERT_DIR="${CERT_DIR:-/opt/proxy/certs}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

need_sudo() { [[ "$(id -u)" -eq 0 ]] && sudo="" || sudo="sudo"; }
need_sudo

# ---------- 凭据空值自动生成（已填的不覆盖）----------
gen_uuid() { cat /proc/sys/kernel/random/uuid; }
gen_pw() { openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 24; }
gen_shortid() { openssl rand -hex 8; }

UUID="${UUID:-$(gen_uuid)}"
HY2_PASSWORD="${HY2_PASSWORD:-$(gen_pw)}"
ANYTLS_PASSWORD="${ANYTLS_PASSWORD:-$(gen_pw)}"
REALITY_SHORT_ID="${REALITY_SHORT_ID:-$(gen_shortid)}"
# Reality 私钥/公钥依赖已安装的 xray/sing-box，装完二进制后再生成（见下文）。

echo "==> 部署凭据（未在 .env 填写的已自动生成，结尾会回显）"

# ---------- 2. 依赖 ----------
echo "==> 安装基础依赖"
$sudo apt-get update -y
$sudo apt-get install -y curl tar unzip openssl ufw jq

$sudo mkdir -p "$BIN_DIR" "$CONF_DIR" "$CERT_DIR"

# ---------- 3. 下载二进制 ----------
case "$(uname -m)" in
  x86_64|amd64) ARCH="amd64";;
  aarch64|arm64) ARCH="arm64";;
  *) echo "!! 不支持的架构 $(uname -m)，请改脚本顶部 ARCH" >&2; exit 1;;
esac
echo "==> 准备二进制到 $BIN_DIR（架构 $ARCH）"

install_xray() {
  if command -v xray >/dev/null 2>&1; then return; fi
  local tmp; tmp="$(mktemp -d)"
  curl -fsSL -o "$tmp/xray.zip" "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-$ARCH.zip"
  unzip -o "$tmp/xray.zip" -d "$tmp" xray
  $sudo install -m 0755 "$tmp/xray" "$BIN_DIR/xray"
}

install_singbox() {
  if [[ -x "$BIN_DIR/sing-box" ]]; then return; fi
  local ver="${SINGBOX_VERSION:-1.14.9}"
  local tmp; tmp="$(mktemp -d)"
  curl -fsSL -o "$tmp/sb.tar.gz" \
    "https://github.com/SagerNet/sing-box/releases/download/v$ver/sing-box-$ver-linux-$ARCH.tar.gz"
  tar -xzf "$tmp/sb.tar.gz" -C "$tmp"
  $sudo install -m 0755 "$tmp/sing-box-$ver-linux-$ARCH/sing-box" "$BIN_DIR/sing-box"
}

install_hysteria() {
  if [[ -x "$BIN_DIR/hysteria" ]]; then return; fi
  curl -fsSL -o "$BIN_DIR/hysteria" \
    "https://github.com/apernet/hysteria/releases/latest/download/hysteria-linux-$ARCH"
  $sudo chmod +x "$BIN_DIR/hysteria"
}

install_cloudflared() {
  if [[ -x "$BIN_DIR/cloudflared" ]]; then return; fi
  curl -fsSL -o "$BIN_DIR/cloudflared" \
    "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$ARCH"
  $sudo chmod +x "$BIN_DIR/cloudflared"
}

install_xray; install_singbox; install_hysteria; install_cloudflared

# ---------- 3.5 生成 Reality 密钥对（未填则自动，xray x25519）----------
if [[ -z "${REALITY_PRIVATE_KEY:-}" ]]; then
  KV="$("$BIN_DIR/xray" x25519 2>/dev/null || true)"
  REALITY_PRIVATE_KEY="$(echo "$KV" | sed -nE 's/.*Private[ _]?[Kk]ey:[[:space:]]*//p' | head -1)"
  REALITY_PUBLIC_KEY="$(echo "$KV" | sed -nE 's/.*Public[ _]?[Kk]ey:[[:space:]]*//p' | head -1)"
  if [[ -z "$REALITY_PRIVATE_KEY" || -z "$REALITY_PUBLIC_KEY" ]]; then
    echo "!! Reality 密钥对生成失败，请手动运行 $BIN_DIR/xray x25519 并填回 .env"; exit 1
  fi
fi
REALITY_PUBLIC_KEY="${REALITY_PUBLIC_KEY:-}"

# ---------- 4. 自签证书（WS-TLS / anytls 用）----------
echo "==> 生成自签证书到 $CERT_DIR"
if [[ ! -f "$CERT_DIR/cert.pem" ]]; then
  $sudo openssl ecparam -genkey -name prime256v9 -out "$CERT_DIR/key.pem"
  $sudo openssl req -new -x509 -days 3650 -key "$CERT_DIR/key.pem" \
    -out "$CERT_DIR/cert.pem" -subj "/CN=${CERT_CN:-us.local}"
fi
$sudo mkdir -p /var/log/xray

# 端口默认值（与 .env.example 一致；内部回源端口 8447 固定，不经 .env）
PORT_HY2="${PORT_HY2:-8443}"
PORT_REALITY="${PORT_REALITY:-8444}"
PORT_WS_TLS="${PORT_WS_TLS:-8445}"
PORT_ANYTLS="${PORT_ANYTLS:-8446}"
PORT_WS_CF="${PORT_WS_CF:-8447}"

# ---------- 5. 渲染服务端配置（占位符 -> 环境变量）----------
echo "==> 渲染配置到 $CONF_DIR"
render() { # <模板> <目标>
  $sudo cp "$REPO_ROOT/deploy/us-aws/conf/$1" "$CONF_DIR/$2"
  $sudo sed -i \
    -e "s#<US_UUID>#${UUID}#g" \
    -e "s#<US_REALITY_PRIVATE_KEY>#${REALITY_PRIVATE_KEY}#g" \
    -e "s#<US_REALITY_SHORT_ID>#${REALITY_SHORT_ID}#g" \
    -e "s#<US_HY2_PASSWORD>#${HY2_PASSWORD}#g" \
    -e "s#<US_ANYTLS_PASSWORD>#${ANYTLS_PASSWORD}#g" \
    -e "s#<PORT_HY2>#${PORT_HY2}#g" \
    -e "s#<PORT_REALITY>#${PORT_REALITY}#g" \
    -e "s#<PORT_WS_TLS>#${PORT_WS_TLS}#g" \
    -e "s#<PORT_ANYTLS>#${PORT_ANYTLS}#g" \
    -e "s#<PORT_WS_CF>#${PORT_WS_CF}#g" \
    -e "s#us.local#${CERT_CN:-us.local}#g" \
    "$CONF_DIR/$2"
}
render xray.example.json    xray.json
render singbox.example.json singbox.json
render hy2.example.yaml     hy2.yaml

# ---------- 6. 安装 systemd 单元 ----------
echo "==> 安装 systemd 服务"
for svc in xray hysteria sing-box; do
  $sudo cp "$REPO_ROOT/deploy/us-aws/systemd/$svc.service" "/etc/systemd/system/$svc.service"
done

# 隧道：填了 US_TUNNEL_TOKEN 走命名隧道（固定域名），否则临时 quick tunnel（域名随机）
if [[ -n "${US_TUNNEL_TOKEN:-}" ]]; then
  $sudo mkdir -p /etc/cloudflared
  $sudo tee /etc/cloudflared/tunnel.env >/dev/null <<EOF
TUNNEL_TOKEN=${US_TUNNEL_TOKEN}
EOF
  $sudo chmod 600 /etc/cloudflared/tunnel.env
  $sudo cp "$REPO_ROOT/deploy/us-aws/systemd/cloudflared-named.service" /etc/systemd/system/cloudflared.service
  echo "==> 隧道：命名隧道（token 模式，固定域名）"
else
  $sudo cp "$REPO_ROOT/deploy/us-aws/systemd/cloudflared.service" /etc/systemd/system/cloudflared.service
  echo "==> 隧道：临时 quick tunnel（域名随机、重启即变；填 US_TUNNEL_TOKEN 即固定域名）"
fi

$sudo systemctl daemon-reload
for svc in xray hysteria sing-box cloudflared; do
  $sudo systemctl enable --now "$svc"
done

# ---------- 7. 放行端口 ----------
echo "==> 防火墙放行端口"
if command -v ufw >/dev/null 2>&1; then
  $sudo ufw allow "${PORT_HY2}/udp"   || true
  $sudo ufw allow "${PORT_REALITY}/tcp" || true
  $sudo ufw allow "${PORT_WS_TLS}/tcp"  || true
  $sudo ufw allow "${PORT_ANYTLS}/tcp" || true
  # ufw 未启用时顺带启用；已有规则不被覆盖。非交互避免卡在确认。
  $sudo ufw status | grep -q "Status: active" || $sudo ufw --force enable || true
else
  echo "!! 未检测到 ufw；若系统用 iptables/nftables，请手工放行上述 TCP/UDP 端口"
fi

# ---------- 8. 部署后端口自测 ----------
echo "==> 端口监听自测"
probe_port() { # <端口> <协议> <说明>
  local p="$1" proto="$2" label="$3"
  if ss -lntu 2>/dev/null | grep -q ":${p}\b"; then
    echo "  [OK]   ${label} :${p}/${proto}"
  else
    echo "  [DOWN] ${label} :${p}/${proto}（检查 systemctl 状态与日志）"
  fi
}
probe_port "$PORT_HY2"    udp "hysteria2"
probe_port "$PORT_REALITY" tcp "reality"
probe_port "$PORT_WS_TLS"  tcp "ws-tls"
probe_port "$PORT_ANYTLS" tcp "anytls"
probe_port "$PORT_WS_CF"   tcp "ws-cf(回源)"

echo "==> 完成。查看状态："
echo "  systemctl status xray hysteria sing-box cloudflared"
echo "  ss -lntup | grep -E '${PORT_HY2}|${PORT_REALITY}|${PORT_WS_TLS}|${PORT_ANYTLS}|${PORT_WS_CF}'"
echo "提示：云厂商安全组（AWS 安全组 / 厂商防火墙）还需在控制台同步放行上述端口。"

echo
echo "==> 凭据回显（客户端配置需要填，妥善保存；私钥只在服务端）"
echo "  UUID                = $UUID"
echo "  Reality 公钥        = $REALITY_PUBLIC_KEY"
echo "  Reality shortId     = $REALITY_SHORT_ID"
echo "  hy2 密码            = $HY2_PASSWORD"
echo "  anytls 密码         = $ANYTLS_PASSWORD"
