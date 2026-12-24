#!/usr/bin/env bash
# 生成 Reality x25519 密钥对。
# 优先用本机 xray；若没有 xray，可先 `bash server-setup.sh` 装二进制，或用 sing-box 等价命令。
set -euo pipefail

if command -v xray >/dev/null 2>&1; then
  xray x25519
elif command -v sing-box >/dev/null 2>&1; then
  # sing-box 等价命令（版本不同子命令可能有差异）
  sing-box generate reality-keypair
else
  echo "未找到 xray / sing-box，请先安装其中一个后再运行本脚本。" >&2
  exit 1
fi

cat <<'NOTE'

把输出的 PrivateKey 填到服务端配置（.env 的 REALITY_PRIVATE_KEY），
PublicKey 填到客户端节点（.env 的 REALITY_PUBLIC_KEY）。
NOTE
