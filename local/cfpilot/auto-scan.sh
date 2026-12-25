#!/usr/bin/env bash
# CFPilot 自动优选：关闭本地代理栈 -> 纯直连优选 topN 回填面板 -> 兜底恢复 Usque / Clash Verge
# 由 LaunchAgent 定时触发（脚本内 INTERVAL_DAYS 节流）；也可手动跑。
#   DRY_RUN=1 只打印将执行的动作，不真正关闭/改动；FORCE=1 绕过天数节流。
# 占位：<DATA_HOST> 数据面域名、<PANEL_HOST> 控制面域名，部署时替换为自有值；其余路径可用环境变量覆盖。
set -u
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# ---------------- 配置 ----------------
DIR="$HOME/.local/share/cfpilot-scan"
SECRETS="$HOME/.cfpilot-gui/secrets.json"
MIHOMO_SOCK="/var/run/clash-verge-service/users/501/verge-mihomo.sock"
PROVIDER="cfpilot"
HOST="<DATA_HOST>"                 # 数据面域名（客户端实际连的）
PANEL="<PANEL_HOST>"           # 控制面域名
TOP=20                                   # 回填优选条数
SPEED_MIN=2.0                            # 结果层速度门槛（MB/s）：低于此值直接剔除；不足 TOP 条留实际条数
PUSH_MODE="overwrite"                     # overwrite=清空池写 topN；incremental=保留已有补新
# 地区白名单（ISO2 码，逗号分隔；留空=不限地区）
# 交集口径：OpenAI 与 Gemini 均开放的主流地区（核心 + 邻近放大地区）；HK 按用户要求保留
# （香港链路就近，注意 HK 不解锁 GPT）。已排除 MO/CN/RU/IR 等封锁地区；清单可按需增删。
COUNTRIES="US,CA,JP,KR,TW,SG,IN,TH,MY,ID,PH,VN,GB,DE,FR,NL,IE,ES,IT,CH,SE,BE,AT,DK,FI,PL,NO,CZ,PT,GR,HU,RO,EE,LT,LV,SK,SI,HR,AU,NZ,AE,IL,TR,BR,MX,CL,CO,AR,SA,QA,HK"
POOL_FILE="$HOME/.cfpilot/external-candidates.json"   # 本地积累池（source sync 后台积累；路线 A 本轮不从池取样）
SAMPLE=6556                              # --sample 官方网段采样数（不走池时生效，上限 23000）
FAMILY="auto"                            # --family：auto 先 v6 预检、不通退回 v4；v4/v6/both 可选
POOL_SOURCE="panel"                      # 并入池的现有面板节点来源标记
PROXY_HTTP="http://127.0.0.1:8080"       # 关闭前仅用于读面板配置/候选、同步池
CAND="$DIR/candidates.txt"
LOG="$DIR/run.log"
ERRL="$DIR/run.err.log"
JAR="$DIR/.panel.cookies"
STATE="$DIR/.last_success"
RESULTS="$DIR/last-results.txt"        # 本轮优选结果落盘（回填失败时供恢复后补写）
SCAN_OUT="$DIR/.scan.raw"              # scan 原始输出（提取结果 / 判定回填是否成功）
INTERVAL_DAYS=3   # 每 3 天跑一轮（LaunchAgent 每天唤醒，脚本内节流）
WAIT_AFTER_SHUTDOWN=5  # 关代理后等待秒数，让 TUN 路由/DNS 稳定后再直连
PRECHECK_RETRY=3       # 跑前面板直连预检重试次数
TUN_RETRY=3            # 恢复 TUN 的 PATCH 重试次数
NEED_BACKFILL=0        # 标记 scan 内回填是否失败，需恢复后兜底补写
SHUTDOWN=0             # 本轮是否真正退出过代理栈；节流跳过等未关闭场景，恢复段直接跳过
CFPILOT="$(command -v cfpilot || true)"
[ -z "$CFPILOT" ] && CFPILOT="/opt/homebrew/bin/cfpilot"
: "${DRY_RUN:=0}"

# 跑前退出的代理 / 相关 GUI（按 bundle id；cloudflared 是内网穿透隧道，不在关闭清单）
QUIT_BUNDLES=(
  "com.cloudflare.1dot1dot1dot1.macos"   # Cloudflare WARP
  "io.residentialvpn.app"                 # Residential VPN
  "apple.hiddify.com"                    # Hiddify
  "io.github.georgexie2333.usque"        # Usque
  "io.github.clash-verge-rev.clash-verge-rev"  # Clash Verge
  "com.xmwengxing.cfpilot"              # CFPilot
)
# 上面各 GUI 的可执行进程名（普通用户进程；AppleScript quit 退不掉时按名补杀）
# root 特权 Helper（clash-verge-service / verge-mihomo / usque-agent / root Hiddify）不在此列，不杀
QUIT_PROCS=(
  "Cloudflare WARP"
  "residential_vpn"
  "Hiddify"
  "Usque"
  "clash-verge"
  "CFPilot"
)
# 注：usque-engine / usque-agent / verge-mihomo 为本地引擎或特权 Helper，不补杀；
# 8080 数据面需保持存活供兜底补回填使用，裸 socket 扫描已 unset 代理 env，不受其影响。
# 跑完只恢复启动这两个（应用名）
RESTORE_APPS=("Usque" "Clash Verge")

mkdir -p "$DIR"
log()  { echo "[$(date '+%F %T')] $*" | tee -a "$LOG"; }
run()  { if [ "$DRY_RUN" = "1" ]; then log "DRY: $*"; else "$@"; fi; }

TUN_WAS=true   # 记录跑前 TUN 状态，恢复时按原值回
RESTORED=0

# ---------- 读凭据 / 面板配置（关闭代理前，仍走代理） ----------
read_panel_config() {
  PW=$(python3 -c "import json;d=json.load(open('$SECRETS'));print(d['profiles'][0]['panelPassword'])" 2>/dev/null)
  if [ -z "$PW" ]; then log "ERROR: 读取面板密码失败（${SECRETS}）"; exit 1; fi

  curl -s --max-time 10 -x "$PROXY_HTTP" -c "$JAR" \
    -X POST "https://$PANEL/api/v1/login" -H 'Content-Type: application/json' \
    -d "{\"password\":\"$PW\"}" -o /dev/null

  # 现有优选 IP 作为候选（带上现有 cfp 节点一起测）
  curl -s --max-time 10 -x "$PROXY_HTTP" -b "$JAR" "https://$PANEL/api/v1/nodes" \
    | python3 -c "
import sys,json,re
d=json.load(sys.stdin)
ipre=re.compile(r'^(\d{1,3}\.){3}\d{1,3}$')
for n in d.get('nodes',[]):
    ip=n.get('ip','')
    if ipre.match(ip): print(ip)
" | sort -u > "$CAND"
  log "现有候选 IP：$(wc -l < "$CAND" | tr -d ' ') 条 -> $CAND"
}

# ---------- 同步本地积累池（关闭代理前，走代理拉取；并入面板现有节点） ----------
sync_pool() {
  log "== 同步外部候选池（source sync） =="
  # source sync 拉 GitHub 清单 / RIPEstat，需走代理；入池不做 light 校验（TUN 下探活口径失真），死 IP 交给 scan 严格校验淘汰
  if [ "$DRY_RUN" = "1" ]; then
    log "DRY: HTTPS_PROXY=${PROXY_HTTP} HTTP_PROXY=${PROXY_HTTP} $CFPILOT source sync"
  else
    HTTPS_PROXY="$PROXY_HTTP" HTTP_PROXY="$PROXY_HTTP" ALL_PROXY= \
      "$CFPILOT" source sync 2>&1 | tee -a "$LOG"
  fi

  # 把面板现有节点并入本地池（--from-pool 与 --ip-file 互斥，现有节点必须进池才不丢）
  log "== 并入面板现有节点到积累池 =="
  if [ "$DRY_RUN" = "1" ]; then
    log "DRY: 并入 $(wc -l < "$CAND" | tr -d ' ') 条现有节点到 $POOL_FILE"
  else
    POOL_FILE="$POOL_FILE" CAND="$CAND" POOL_SOURCE="$POOL_SOURCE" python3 - <<'PY'
import json, os, re, time, tempfile, sys
pool_file = os.environ["POOL_FILE"]
cand = os.environ["CAND"]
source_tag = os.environ["POOL_SOURCE"]
ipre = re.compile(r'^(\d{1,3}\.){3}\d{1,3}$')
ips = [l.strip() for l in open(cand) if ipre.match(l.strip())]
ips = sorted(set(ips))

try:
    pool = json.load(open(pool_file))
    if not isinstance(pool.get("candidates"), list):
        raise ValueError("bad pool")
except Exception:
    pool = {"schema": 1, "updatedAt": 0, "candidates": []}

now = int(time.time() * 1000)
by_key = {c["key"]: c for c in pool["candidates"]}
added = 0
for ip in ips:
    key = f"{ip}:443"
    if key in by_key:
        c = by_key[key]
        if source_tag not in c.get("sources", []):
            c.setdefault("sources", []).append(source_tag)
        continue
    by_key[key] = {
        "candidateType": "entry_ip",
        "failCount": 0,
        "firstSeen": now,
        "fullTest": None,
        "ip": ip,
        "ipVersion": 4,
        "key": key,
        "lastSeen": now,
        "lightCheck": None,
        "port": 443,
        "sources": [source_tag],
        "status": "pending",
        "successCount": 0,
    }
    pool["candidates"].append(by_key[key])
    added += 1

pool["updatedAt"] = now
os.makedirs(os.path.dirname(pool_file), exist_ok=True)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(pool_file), prefix=".pool.", suffix=".tmp")
with os.fdopen(fd, "w") as f:
    json.dump(pool, f, ensure_ascii=False, indent=2)
os.replace(tmp, pool_file)
print(f"并入现有节点 {added} 条，池内合计 {len(pool['candidates'])} 条")
PY
  fi
}

# ---------- 关闭本地代理栈 ----------
shutdown_proxies() {
  log "== 关闭本地代理栈 =="
  # 记录跑前 TUN 状态
  if [ -S "$MIHOMO_SOCK" ]; then
    TUN_WAS=$(curl -s --unix-socket "$MIHOMO_SOCK" http://localhost/configs \
      | python3 -c "import sys,json;print(str(bool(json.load(sys.stdin)['tun']['enable'])).lower())" 2>/dev/null)
    [ -z "$TUN_WAS" ] && TUN_WAS=true
  fi

  # 先关 mihomo TUN 网卡层（此时内核还在，PATCH 才有效）
  if [ -S "$MIHOMO_SOCK" ] && [ "$DRY_RUN" != "1" ]; then
    curl -s --unix-socket "$MIHOMO_SOCK" -X PATCH http://localhost/configs \
      -H 'Content-Type: application/json' -d '{"tun":{"enable":false}}' -o /dev/null -w "关 TUN HTTP=%{http_code}\n"
  fi

  # 1) 优雅退出（AppleScript quit）
  for bid in "${QUIT_BUNDLES[@]}"; do
    log "退出 GUI: $bid"
    if [ "$DRY_RUN" = "1" ]; then :; else
      osascript -e "tell id \"$bid\" to quit" 2>/dev/null
      sleep 1
    fi
  done

  # 2) 复检补杀：Electron/托盘应用可能把 quit 拦成隐藏，残留普通用户进程按名 TERM → KILL
  if [ "$DRY_RUN" != "1" ]; then
    sleep 2
    for p in "${QUIT_PROCS[@]}"; do
      if pgrep -x "$p" >/dev/null 2>&1; then
        log "补杀残留 GUI: $p (TERM)"
        pkill -x "$p" 2>/dev/null
      fi
    done
    sleep 2
    for p in "${QUIT_PROCS[@]}"; do
      if pgrep -x "$p" >/dev/null 2>&1; then
        log "补杀残留 GUI: $p (KILL)"
        pkill -9 -x "$p" 2>/dev/null
      fi
    done
  fi

  # 说明：Hiddify / verge-mihomo / usque-agent 是特权 Helper（PPID=1，KeepAlive），
  # 普通权限 pkill 报 Operation not permitted，杀掉也会被 launchd 拉起，故不硬杀；
  # 只要 TUN 关闭、系统代理关闭、路由不指向 utun，裸 socket 探活即走 en0 直连，内核挂着不影响。
  # cloudflared 内网穿透隧道不在关闭清单。

  # 清掉本进程代理环境变量，确保纯直连
  unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy

  # 等待 TUN 路由/DNS 释放稳定，避免 scan 启动瞬间握手瞬时失败
  [ "$DRY_RUN" = "1" ] || sleep "$WAIT_AFTER_SHUTDOWN"

  # 校验 TUN 路由残留（仅记录提示，不强制清理）
  if [ "$DRY_RUN" != "1" ]; then
    if netstat -rn -f inet 2>/dev/null | grep -q "utun1024"; then
      log "WARN: utun1024 路由仍有残留（fake-IP 段），探活口径可能失真，建议检查 TUN 是否真正关闭"
    else
      log "TUN 路由已释放，默认走物理网卡"
    fi
  fi
  SHUTDOWN=1
  log "代理栈已关闭，进入纯直连"
}

# ---------- 跑前面板直连预检（纯直连，重试若干次） ----------
precheck_panel() {
  [ "$DRY_RUN" = "1" ] && { log "DRY: 面板直连预检（重试 $PRECHECK_RETRY 次）"; return 0; }
  log "== 跑前面板直连预检 =="
  local i code
  for i in $(seq 1 "$PRECHECK_RETRY"); do
    code=$(curl -s --noproxy '*' --max-time 8 -o /dev/null -w "%{http_code}" \
      -X POST "https://$PANEL/api/v1/login" -H 'Content-Type: application/json' \
      -d "{\"password\":\"$PW\"}")
    log "预检第 $i/$PRECHECK_RETRY 次 HTTP=$code"
    [ "$code" = "200" ] && { log "面板直连可达"; return 0; }
    sleep 2
  done
  log "WARN: 面板直连预检未通过，仍继续纯直连扫描；结果将走兜底补回填"
  return 1
}

# ---------- 从 scan 原始输出提取本轮优选结果落盘 ----------
save_results() {
  [ "$DRY_RUN" = "1" ] && { log "DRY: 提取本轮优选结果 -> $RESULTS"; return 0; }
  [ -f "$SCAN_OUT" ] || return 0
  # 匹配 ip:port#备注（优选节点输出行），结果层按国家清单 + 速度门槛收口
  python3 - "$SCAN_OUT" "$RESULTS" "$TOP" "$COUNTRIES" "$DIR/colo2country.json" "$SPEED_MIN" <<'PY'
import sys, re, json, os
src, dst, top_s, countries, colomap, speed_s = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]
top = int(top_s)
speed_min = float(speed_s)
wl = set(countries.split(','))
cm = json.load(open(colomap, encoding='utf-8')) if os.path.exists(colomap) else {}
pat = re.compile(r'(\d{1,3}(?:\.\d{1,3}){3}:\d+#[^\s]+)')
colop = re.compile(r'#IPv[46]_([A-Z]{3})')
spdp = re.compile(r'_([0-9]+(?:\.[0-9]+)?)$')
seen, kept, drop_country, drop_slow, unk = set(), [], [], [], []
for line in open(src, encoding='utf-8', errors='ignore'):
    m = pat.search(line)
    if not m:
        continue
    item = m.group(1)
    if item in seen:
        continue
    seen.add(item)
    cmo = colop.search(item)
    if not cmo:
        kept.append(item); unk.append(item); continue
    colo = cmo.group(1)
    cc = cm.get(colo)
    if cc is None:
        kept.append(item); unk.append(item)      # 源码映射缺失，保守保留不误删
        continue
    if cc not in wl:
        drop_country.append(f"{item} ({colo}/{cc})"); continue
    sm = spdp.search(item)
    if sm and float(sm.group(1)) < speed_min:
        drop_slow.append(f"{item} ({sm.group(1)} MB/s)"); continue
    kept.append(item)
open(dst, 'w').write('\n'.join(kept[:top]) + ('\n' if kept else ''))
print(f"收口：保留 {len(kept[:top])} 条；剔除非清单 {len(drop_country)}；速度<{speed_min} MB/s {len(drop_slow)}；国家未识别 {len(unk)}")
for d in drop_country:
    print("  剔除(国家):", d)
for d in drop_slow:
    print("  剔除(慢速):", d)
PY
  # 判定 scan 内回填是否失败（只认明确的回填/令牌失败标记，避免裸状态码误判）
  if grep -qE "跳过回填|未提供 --token|fetch failed|scanner-token (失败|error|fail)|scanner token.*fail|回填失败|preferred-ips.*fail" "$SCAN_OUT"; then
    NEED_BACKFILL=1
    log "检测到 scan 内回填可能失败，标记恢复后兜底补回填"
  fi
}

# ---------- 兜底补回填：恢复代理后，把落盘结果写回面板 ----------
backfill_results() {
  [ "$DRY_RUN" = "1" ] && { log "DRY: 兜底补回填 $RESULTS"; return 0; }
  [ "$NEED_BACKFILL" = "1" ] || return 0
  [ -s "$RESULTS" ] || { log "无需补回填（结果为空）"; return 0; }

  log "== 兜底补回填面板 =="
  # 1) 登录拿会话 cookie（走代理）
  local code
  code=$(curl -s --max-time 10 -x "$PROXY_HTTP" -c "$JAR" -o /dev/null -w "%{http_code}" \
    -X POST "https://$PANEL/api/v1/login" -H 'Content-Type: application/json' \
    -d "{\"password\":\"$PW\"}")
  log "补回填 login HTTP=$code"
  [ "$code" = "200" ] || { log "WARN: 补回填登录失败，结果留存在 $RESULTS 待手动补写"; return 1; }

  # 2) 拿 scanner-token（Bearer，10min 有效）
  local TOKEN
  TOKEN=$(curl -s --max-time 10 -x "$PROXY_HTTP" -b "$JAR" \
    -X POST "https://$PANEL/api/v1/scanner-token" \
    | python3 -c "import sys,json;print(json.load(sys.stdin).get('token',''))" 2>/dev/null)
  if [ -z "$TOKEN" ]; then
    log "WARN: 补回填取 token 失败，结果留存在 $RESULTS 待手动补写"; return 1
  fi

  # 3) 组装 body 并写回（replace 模式）
  local BODY
  BODY=$(python3 - "$RESULTS" "$PUSH_MODE" <<'PY'
import sys, json
res_file, mode = sys.argv[1], sys.argv[2]
ips = [l.strip() for l in open(res_file) if l.strip()]
print(json.dumps({"ips": ips, "mode": mode}, ensure_ascii=False))
PY
  )
  code=$(curl -s --max-time 15 -x "$PROXY_HTTP" -b "$JAR" \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -X POST "https://$PANEL/api/v1/preferred-ips" -d "$BODY" \
    -w "\n%{http_code}" | tail -1)
  log "补回填 preferred-ips HTTP=$code"
  if [ "$code" = "200" ]; then
    log "补回填成功，清空落盘结果（备份留存 .bak）"
    cp "$RESULTS" "$RESULTS.bak" 2>/dev/null || true
    : > "$RESULTS"
  else
    log "WARN: 补回填未成功，结果仍留存 $RESULTS"
  fi
}

# ---------- 兜底恢复（无论成功/失败都执行） ----------
restore_proxies() {
  [ "$RESTORED" = "1" ] && return
  RESTORED=1
  [ "$SHUTDOWN" = "0" ] && { log "本轮未退出代理栈，跳过恢复"; return; }
  log "== 兜底恢复代理 =="
  for app in "${RESTORE_APPS[@]}"; do
    log "启动 GUI: $app"
    run open -a "$app"
  done
  # 等内核起来
  if [ "$DRY_RUN" != "1" ]; then
    for _ in 1 2 3 4 5 6 7 8; do
      [ -S "$MIHOMO_SOCK" ] && break
      sleep 2
    done
    # 恢复 TUN 原状态：PATCH 后读回确认，被前端覆盖则重试
    if [ "$TUN_WAS" = "true" ] && [ -S "$MIHOMO_SOCK" ]; then
      local n=""; tun_ok=""
      for n in $(seq 1 "$TUN_RETRY"); do
        curl -s --unix-socket "$MIHOMO_SOCK" -X PATCH http://localhost/configs \
          -H 'Content-Type: application/json' -d '{"tun":{"enable":true}}' -o /dev/null -w "开回 TUN 第 ${n} 次 HTTP=%{http_code}\n"
        sleep 3
        tun_ok=$(curl -s --unix-socket "$MIHOMO_SOCK" http://localhost/configs \
          | python3 -c "import sys,json;print(str(bool(json.load(sys.stdin)['tun']['enable'])).lower())" 2>/dev/null)
        if [ "$tun_ok" = "true" ]; then log "TUN 已读回 enable=true（第 ${n} 次）"; tun_ok=1; break; fi
        log "WARN: TUN 读回仍为 ${tun_ok:-}，重试 ${n}/${TUN_RETRY}"
      done
      [ "${tun_ok:-0}" != "1" ] && log "WARN: TUN 未能恢复为 true，请手动在 Verge 里检查"
    fi
    sleep 3
    # 强制重拉 provider，让新优选节点下发；内核刚起后端偶发 503，重试若干次
    if [ -S "$MIHOMO_SOCK" ]; then
      local pn=0 pcode=0
      for pn in $(seq 1 "$TUN_RETRY"); do
        pcode=$(curl -s --unix-socket "$MIHOMO_SOCK" -X PUT "http://localhost/providers/proxies/$PROVIDER" -o /dev/null -w "%{http_code}")
        log "重拉 provider 第 ${pn} 次 HTTP=${pcode}"
        [ "$pcode" = "204" ] && break
        sleep 3
      done
      [ "$pcode" != "204" ] && log "WARN: provider 重拉未成功（HTTP=${pcode}），可稍后在 Verge 手动刷新"
    fi
    # 校验默认路由回到物理网卡（macOS 路由表：$1=目的 $2=网关 $3=标志 $4=接口）
    local def_if
    def_if=$(netstat -rn -f inet 2>/dev/null | awk '/^default/{print $4; exit}')
    log "恢复后默认路由出口接口=${def_if:-未知}"
  fi

  # 兜底补回填（scan 内回填失败时，走已恢复的代理把结果写回面板）
  backfill_results
  log "恢复完成"
}
trap restore_proxies EXIT

# ---------- 主流程 ----------
main() {
  log "########## CFPilot 自动优选开始（DRY_RUN=${DRY_RUN}） ##########"

  # 节流：距上次成功不足 INTERVAL_DAYS 天则跳过（不关代理、不触发恢复）；FORCE=1 强制绕过
  if [ "${FORCE:-0}" != "1" ] && [ "$DRY_RUN" != "1" ] && [ -f "$STATE" ]; then
    now=$(date +%s); last=$(stat -f %m "$STATE" 2>/dev/null || echo 0)
    age=$(( (now - last) / 86400 ))
    if [ "$age" -lt "$INTERVAL_DAYS" ]; then
      log "距上次成功仅 ${age} 天，未到 ${INTERVAL_DAYS} 天，跳过本轮"
      exit 0
    fi
  fi

  read_panel_config
  sync_pool
  shutdown_proxies
  precheck_panel

  log "== 执行 cfpilot scan（纯直连，top=${TOP}, push=${PUSH_MODE}，官方网段采样 sample=${SAMPLE}, family=${FAMILY}，不按国家海选） =="
  if [ "$DRY_RUN" = "1" ]; then
    log "DRY: $CFPILOT scan --host ${HOST} --panel ${PANEL} --top ${TOP} --push-mode ${PUSH_MODE} --sample ${SAMPLE} --family ${FAMILY}（探针默认 /__edge_probe，三阶校验，不做 UUID 隧道校验；国家过滤在结果层按清单 ${COUNTRIES} 收口）"
  else
    : > "$SCAN_OUT"
    env -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \
      "$CFPILOT" scan \
        --host "$HOST" \
        --panel "$PANEL" \
        --panel-password "$PW" \
        --sample "$SAMPLE" \
        --family "$FAMILY" \
        --top "$TOP" \
        --push-mode "$PUSH_MODE" 2>&1 | tee "$SCAN_OUT" | tee -a "$LOG"
    SCAN_RC=${PIPESTATUS[0]}
    log "scan 退出码=${SCAN_RC:-0}"
    save_results
    if [ "${SCAN_RC:-1}" = "0" ]; then touch "$STATE"; fi
  fi

  log "########## 优选结束 ##########"
}

main "$@"
