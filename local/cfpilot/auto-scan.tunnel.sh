#!/usr/bin/env bash
# CFPilot 自动优选【隧道静态回写变体 · 结果优先 + 失败兜底】
# 编排（串在运行版 cfpilot-auto-scan.sh 6:00 之后，本脚本 6:05 触发）：
#   ① 运行版本轮节流跳过（未满 3 天）→ 本脚本跟随退出，不扫/不推/不回写；
#   ② A 成功：运行版本轮已成功产出 last-results.txt → 直接复用，只做隧道静态回写
#      + 重建 Worker + 发布 + 同步本机；不重新 scan、不覆盖 d1 池、不关代理栈；
#   ③ 兜底：到期日运行版未成功产出（scan 失败/异常/未被拉起）且进程已退出 →
#      本脚本关代理自扫一轮（判据与运行版一致，overwrite 回填 d1 池），再回写/发布/同步。
#   运行版仍在跑（等待超时）时不并发，直接退出告警。
# 隧道节点默认不做直连探活（A 路径代理未关，TUN 会劫持探活），回写后用 mihomo API 实测延迟；
# 仅当 TUNNEL_PROBE=1 且本轮已关代理（兜底路径）才做 --resolve 直连探活。
# 开关：DO_PUBLISH=0 / DO_SYNC_LOCAL=0 / DO_APPLY_TUNNEL=0 / TUNNEL_PROBE=1；DRY_RUN=1 只打印不落地。
# ⚠️ 运行版 cfpilot-auto-scan.sh 与其 plist 全程不改；本脚本独立日志 run.tunnel.log、独立 STATE（仅审计）。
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
SPEED_MIN=2.0                            # 结果层速度门槛（MB/s）：低于此值直接剔除；不足 TOP 条留实际条数（与运行版一致，无延迟闸/repeat）
PUSH_MODE="overwrite"                     # overwrite=清空池写 topN；incremental=保留已有补新（仅兜底自扫时推送）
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
LOG="$DIR/run.tunnel.log"                # 变体独立日志，不与运行版 run.log 混写
ERRL="$DIR/run.tunnel.err.log"
JAR="$DIR/.panel.cookies"
PRIMARY_LOG="$DIR/run.log"               # 运行版日志（只读，用于判定本轮是节流跳过还是真扫）
PRIMARY_STATE="$DIR/.last_success"       # 运行版成功标记（只读；scan RC=0 才 touch）
STATE="$DIR/.last_success_tunnel"        # 变体审计标记：最近一次成功回写时间；不再参与节流（节奏跟随运行版）
RESULTS="$DIR/last-results.txt"        # 运行版/兜底本轮优选结果落盘（回写输入；兜底失败时供补回填）
SCAN_OUT="$DIR/.scan.raw"              # scan 原始输出（仅兜底自扫时写；提取结果 / 判定回填是否成功）
INTERVAL_DAYS=3   # 仅参考：运行版节流周期；变体是否动作以运行版本轮日志/结果为准，不自行计时
WAIT_AFTER_SHUTDOWN=5  # 关代理后等待秒数，让 TUN 路由/DNS 稳定后再直连
PRECHECK_RETRY=3       # 跑前面板直连预检重试次数
TUN_RETRY=3            # 恢复 TUN 的 PATCH 重试次数
NEED_BACKFILL=0        # 标记 scan 内回填是否失败，需恢复后兜底补写
SHUTDOWN=0             # 本轮是否真正退出过代理栈；节流跳过等未关闭场景，恢复段直接跳过
CFPILOT="$(command -v cfpilot || true)"
[ -z "$CFPILOT" ] && CFPILOT="/opt/homebrew/bin/cfpilot"
: "${DRY_RUN:=0}"

# ── 隧道形态静态优选自动回写（新增层；默认回写 yaml + 重建产物 + 发布 Pages + 同步本机，可用开关关闭）──
: "${PUB_SUB:="$HOME/pub-sub"}"  # 订阅产物目录（mac.yaml/ios.yaml/worker）；可用环境变量 PUB_SUB 覆盖
MAC_YAML="$PUB_SUB/mac.yaml"
IOS_YAML="$PUB_SUB/ios.yaml"
WORKER_DIR="$PUB_SUB/worker"
NODE_BIN="/opt/homebrew/bin/node"
: "${VERGE_PROFILE:="$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev/profiles/<PROFILE_ID>.yaml"}"  # Verge 当前订阅 profile（profiles.yaml 的 current 对应文件）；可用环境变量覆盖
RT_CONFIG="/Library/Application Support/clash-verge-service/users/501/runtime/config.yaml"  # root 合成件（SAFE_PATHS 唯一放行目录）
VERGE_MIXED_PORT=7897   # Verge 全局 verge_mixed_port，payload 重载时覆写 profile 内 7890
# 三字母 colo → 自有隧道分组：HKG 配香港隧道(HK_ORIGIN)，LAX/SJC 配美国隧道(US_ORIGIN)
HK_COLOS="HKG"
US_COLOS="LAX,SJC"
TUNNEL_TOP=3                              # 每组回填条数（对应优选①②③）
# 开关（环境变量可覆盖）
: "${DO_APPLY_TUNNEL:=1}"                 # 选优 + 回写两份 yaml 的静态优选 server
: "${DO_BUILD_WORKER:=1}"                 # 回写后重建 Worker dist 产物
: "${DO_PUBLISH:=1}"                      # 代理恢复后自动 wrangler 发布线上 Pages
: "${DO_SYNC_LOCAL:=1}"                   # 自动同步本机 Verge profile 并尝试重载内核
: "${TUNNEL_PROBE:=0}"                    # 1=回写前直连探活自有隧道后端；仅在已关代理(兜底)时可信，A 路径代理未关会自动跳过。默认 0，靠回写后内核实测
# 隧道后端域名（仅 TUNNEL_PROBE=1 且代理已关时直连探活，400/2xx 即回源在听；502/超时剔除）
HK_ORIGIN="<HK_TUNNEL_ORIGIN>"
US_ORIGIN="<US_TUNNEL_ORIGIN>"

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

# ── 编排：串在运行版优选之后；等运行版进程退出再延迟静置，避免两个脚本并发关代理栈 ──
: "${PRIMARY_SCRIPT:=auto-scan\.sh}"  # 运行版进程匹配正则（点转义）：auto-scan.sh 同时命中 cfpilot-auto-scan.sh，且不匹配本变体 auto-scan.tunnel.sh；运行版改名可用环境变量覆盖
: "${WAIT_FOR_PRIMARY:=1}"
: "${SETTLE_DELAY:=300}"                # 运行版退出后再静置秒数（5 分钟，等其代理恢复/内核稳定）
: "${PRIMARY_MAX_WAIT:=2400}"           # 最长等待运行版秒数（40 分钟）
PRIMARY_BUSY=0      # 等待超时：运行版仍在跑，本轮不并发兜底，直接退出
PRIMARY_SKIPPED=0   # 运行版本轮节流跳过（未满 3 天），变体跟随退出

# 运行版今天这次调度是否打印了“节流跳过”（日志行带 [YYYY-MM-DD HH:MM:SS] 前缀）
primary_today_skipped() {
  [ -f "$PRIMARY_LOG" ] || return 1
  local today
  today=$(date +%F)
  grep -F "[$today" "$PRIMARY_LOG" 2>/dev/null | grep -q "跳过本轮"
}

# 运行版本轮是否已成功产出结果：成功标记 .last_success 与结果文件都在今天更新，且结果非空
primary_result_ready() {
  [ -s "$RESULTS" ] || return 1
  local today0 rm sm
  today0=$(date -j -f "%Y-%m-%d %H:%M:%S" "$(date +%F) 00:00:00" +%s 2>/dev/null || echo 0)
  rm=$(stat -f %m "$RESULTS" 2>/dev/null || echo 0)
  sm=$(stat -f %m "$PRIMARY_STATE" 2>/dev/null || echo 0)
  [ "$today0" -gt 0 ] || return 1
  [ "$rm" -ge "$today0" ] && [ "$sm" -ge "$today0" ]
}

wait_for_primary() {
  PRIMARY_BUSY=0; PRIMARY_SKIPPED=0
  if [ "$WAIT_FOR_PRIMARY" = "1" ] && [ "${FORCE:-0}" != "1" ] && [ "$DRY_RUN" != "1" ]; then
    local waited=0
    while pgrep -f "$PRIMARY_SCRIPT" >/dev/null 2>&1; do
      log "等待运行版优选脚本退出…（已等 ${waited}s）"
      sleep 30; waited=$((waited+30))
      if [ "$waited" -ge "$PRIMARY_MAX_WAIT" ]; then
        log "WARN: 等待运行版超时 ${PRIMARY_MAX_WAIT}s，其可能仍在运行；为避免并发关代理，本变体本轮退出，等下一轮"
        PRIMARY_BUSY=1
        return 0
      fi
    done
  fi

  # 运行版已退出（或跳过等待）：节流日直接跟随退出，不白等静置
  if [ "${FORCE:-0}" != "1" ] && primary_today_skipped; then
    PRIMARY_SKIPPED=1
    log "运行版本轮为节流跳过（未满 ${INTERVAL_DAYS} 天），变体跟随退出，不扫描/不回写/不发布"
    return 0
  fi

  if [ "$WAIT_FOR_PRIMARY" = "1" ] && [ "${FORCE:-0}" != "1" ] && [ "$DRY_RUN" != "1" ]; then
    log "运行版已退出，静置 ${SETTLE_DELAY}s 等待代理栈/内核稳定"
    sleep "$SETTLE_DELAY"
  fi
}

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
  # 匹配 ip:port#备注（优选节点输出行），结果层按国家清单 + 速度门槛收口（与运行版一致）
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

# ---------- 隧道形态静态优选：按 colo 分组选优、探活、回写两份 yaml（新增层） ----------
# 注意：scan 探针校验的是上游数据面后端；回写自有隧道前这里再直连探 HK/US 隧道后端，
# 400/2xx/401/403 算回源在听，502/超时剔除。进组后仍由 fallback health-check 兜底淘汰。
sync_tunnel_static() {
  [ "$DO_APPLY_TUNNEL" = "1" ] || { log "隧道静态回写层已关闭（DO_APPLY_TUNNEL=0）"; return 0; }
  TUNNEL_CHANGED=0
  if [ ! -s "$RESULTS" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      log "DRY: 无本轮结果样例；正式跑时 HKG 前 ${TUNNEL_TOP} 回写 HK-CF 优选①②③(${HK_ORIGIN})，LAX/SJC 前 ${TUNNEL_TOP} 回写 US-CF 优选①②③(${US_ORIGIN})，回写后重建产物（DO_PUBLISH=${DO_PUBLISH} DO_SYNC_LOCAL=${DO_SYNC_LOCAL}）"
    else
      log "本轮结果为空，跳过隧道静态回写"
    fi
    return 0
  fi

  local PICK="$DIR/.tunnel_pick.env"
  : > "$PICK"

  # 1) 选优：组内按 TCP 升序、速度降序，输出 grp|序号|IP
  local SEL="$DIR/.tunnel_sel.txt"
  python3 - "$RESULTS" "$HK_COLOS" "$US_COLOS" "$TUNNEL_TOP" > "$SEL" <<'PY'
import sys, re
res, hk_s, us_s, top_s = sys.argv[1:5]
hk, us, top = set(hk_s.split(',')), set(us_s.split(',')), int(top_s)
pat = re.compile(r'^(\d+\.\d+\.\d+\.\d+):\d+#IPv[46]_([A-Z]{3})[^_]*_(\d+)_([0-9.]+)')
groups = {'hk': [], 'us': []}
for line in open(res, encoding='utf-8', errors='ignore'):
    m = pat.search(line)
    if not m: continue
    ip, colo, tcp, spd = m.group(1), m.group(2), int(m.group(3)), float(m.group(4))
    if colo in hk: groups['hk'].append((tcp, -spd, ip))
    elif colo in us: groups['us'].append((tcp, -spd, ip))
for grp in ('hk', 'us'):
    groups[grp].sort()
    for i, (_, _, ip) in enumerate(groups[grp][:top]):
        print(f"{grp}|{i+1}|{ip}")
PY
  [ -s "$SEL" ] || { log "无匹配 HKG/LAX/SJC 候选，跳过回写"; return 0; }

  # 2) 选 IP 写入 PICK。默认不做直连探活（A 路径代理/TUN 未关，env -u 绕不开 TUN，探活会被劫持误判）；
  #    仅当 TUNNEL_PROBE=1 且本轮确实关闭了代理栈（兜底路径 SHUTDOWN=1）才 --resolve 直连探活。
  local circles=(① ② ③) grp idx ip origin pname code
  local do_probe=0
  if [ "$TUNNEL_PROBE" = "1" ] && [ "$SHUTDOWN" = "1" ]; then do_probe=1; fi
  while IFS='|' read -r grp idx ip; do
    [ -z "$ip" ] && continue
    case "$grp" in
      hk) origin="$HK_ORIGIN"; pname="HK-CF 优选";;
      us) origin="$US_ORIGIN"; pname="US-CF 优选";;
      *) continue;;
    esac
    local label="${pname}${circles[$((idx-1))]}"
    if [ "$DRY_RUN" = "1" ]; then
      log "DRY: $label <- $ip ($grp)$([ "$do_probe" = "1" ] && echo ' [探活]' || echo ' [跳过探活,内核实测]')"
      echo "$label=$ip" >> "$PICK"
      continue
    fi
    if [ "$do_probe" != "1" ]; then
      log "$label <- ${ip}（跳过直连探活，回写后由内核 delay 实测）"
      echo "$label=$ip" >> "$PICK"
      continue
    fi
    code=$(env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY \
      curl -s -k --resolve "$origin:443:$ip" "https://$origin/ray" -o /dev/null -w "%{http_code}" --max-time 8)
    case "$code" in
      2*|400|401|403) log "$label $ip 探活 $code 可达"; echo "$label=$ip" >> "$PICK";;
      *) log "$label $ip 探活 $code 不可达，剔除";;
    esac
  done < "$SEL"

  [ -s "$PICK" ] || { log "探活后无可用候选，yaml 不动"; return 0; }

  # 3) 备份两份 yaml 并回写（仅替换目标节点块内的 server 行，其余原样保留）
  local ts=$(date +%Y%m%d-%H%M%S)
  if [ "$DRY_RUN" = "1" ]; then
    # DRY 只读：不备份、不写文件，仅预览将替换的映射
    TUNNEL_CHANGED=1
    log "DRY: 将回写 ${MAC_YAML} 与 ${IOS_YAML}，映射预览："
    while IFS='=' read -r k v; do [ -n "$k" ] && log "DRY:   $k -> $v"; done < "$PICK"
  else
    local before_md5 after_md5
    before_md5=$(md5 -q "$MAC_YAML" 2>/dev/null; md5 -q "$IOS_YAML" 2>/dev/null)
    cp -p "$MAC_YAML" "$MAC_YAML.bak-tunnel-auto-$ts"
    cp -p "$IOS_YAML" "$IOS_YAML.bak-tunnel-auto-$ts"
    for yf in "$MAC_YAML" "$IOS_YAML"; do
      python3 - "$yf" "$PICK" <<'PY'
import sys, re
path, pick = sys.argv[1], sys.argv[2]
mapping = {}
for line in open(pick, encoding='utf-8'):
    if '=' in line:
        k, v = line.strip().split('=', 1)
        mapping[k] = v
if not mapping: sys.exit(0)
lines = open(path, encoding='utf-8').read().splitlines(keepends=True)
out, target, replaced = [], None, set()
name_re = re.compile(r'^\s*-?\s*name:\s*"([^"]+)"')
for ln in lines:
    m = name_re.search(ln)
    if m:
        target = m.group(1); out.append(ln); continue
    if target in mapping:
        sm = re.match(r'^(\s*server:\s*).*$', ln)
        if sm:
            out.append(f"{sm.group(1)}{mapping[target]}\n")
            replaced.add(target); target = None; continue
    out.append(ln)
open(path, 'w', encoding='utf-8').write(''.join(out))
print('回写 ' + path.split('/')[-1] + ': ' + ', '.join(sorted(replaced)))
PY
    done
    after_md5=$(md5 -q "$MAC_YAML" 2>/dev/null; md5 -q "$IOS_YAML" 2>/dev/null)
    if [ "$before_md5" != "$after_md5" ]; then TUNNEL_CHANGED=1; fi
  fi

  # 4) 重建 Worker 内嵌产物（仅 yaml 确有变化时；DRY 只预览，绝不写 dist）
  if [ "$DO_BUILD_WORKER" = "1" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      log "DRY: 将重建 Worker 产物：$NODE_BIN $WORKER_DIR/build.js"
    elif [ "$TUNNEL_CHANGED" = "1" ]; then
      log "重建 Worker 产物：$NODE_BIN $WORKER_DIR/build.js"
      run "$NODE_BIN" "$WORKER_DIR/build.js"
    else
      log "yaml 无实际变化，跳过 Worker 产物重建"
    fi
  fi
}

# ---------- 线上发布（代理恢复后；默认开启，DO_PUBLISH=0 关闭；仅在 yaml 有变化时由 finalize 调用） ----------
publish_worker() {
  [ "$DO_PUBLISH" = "1" ] || { log "线上发布未开启（DO_PUBLISH=0），产物仅本地重建"; return 0; }
  [ "$DRY_RUN" = "1" ] && { log "DRY: wrangler pages deploy sub-portal"; return 0; }
  local tok acc
  tok=$(python3 -c "import json;print(json.load(open('$SECRETS'))['profiles'][0]['cfToken'])")
  acc=$(python3 -c "import json;print(json.load(open('$SECRETS'))['profiles'][0]['accountId'])")
  ( cd "$WORKER_DIR" && \
    CLOUDFLARE_API_TOKEN="$tok" CLOUDFLARE_ACCOUNT_ID="$acc" \
    https_proxy="$PROXY_HTTP" http_proxy="$PROXY_HTTP" HTTPS_PROXY="$PROXY_HTTP" HTTP_PROXY="$PROXY_HTTP" \
    npx --yes wrangler@4.177.0 pages deploy dist/pages --project-name sub-portal --branch main --commit-dirty )
}

# ---------- 本机 Verge 同步（默认开）：覆盖 profile 源 + 尝试重载内核 ----------
sync_local_profile() {
  [ "$DO_SYNC_LOCAL" = "1" ] || { log "本机 Verge 同步未开启（DO_SYNC_LOCAL=0）"; return 0; }
  if [ "$DRY_RUN" = "1" ]; then
    log "DRY: 将覆盖 Verge profile：${VERGE_PROFILE}"
  else
    cp -p "$MAC_YAML" "$VERGE_PROFILE"
    log "本机 Verge profile 已覆盖：${VERGE_PROFILE}"
  fi
  [ "$DRY_RUN" = "1" ] && { log "DRY: 重载内核并校验优选节点"; return 0; }
  [ -S "$MIHOMO_SOCK" ] || { log "WARN: 内核 socket 不可用，本机内核未重载（在 Verge 重新激活订阅即可）"; return 0; }

  # 优先 payload 直载：用 profile 文本，端口覆写为 Verge 全局 mixed-port，绕过 SAFE_PATHS 目录校验
  local payload code
  payload=$(python3 - "$MAC_YAML" "$VERGE_MIXED_PORT" <<'PY'
import sys, re, json
p, port = sys.argv[1], sys.argv[2]
t = open(p, encoding='utf-8').read()
t = re.sub(r'^mixed-port:\s*\d+', f'mixed-port: {port}', t, flags=re.M)
print(json.dumps({"payload": t, "force": True}))
PY
)
  code=$(curl -s --unix-socket "$MIHOMO_SOCK" -X PUT "http://localhost/configs?force=true" \
    -H 'Content-Type: application/json' -d "$payload" -o /dev/null -w "%{http_code}" -m 15)
  log "内核 payload 重载 HTTP=$code"
  if [ "$code" != "204" ] && [ "$code" != "200" ]; then
    # 回退：重载 SAFE_PATHS 放行的 runtime 合成件（旧内容，仅保证内核不悬空）
    code=$(curl -s --unix-socket "$MIHOMO_SOCK" -X PUT "http://localhost/configs?force=true" \
      -H 'Content-Type: application/json' -d "{\"path\":\"$RT_CONFIG\",\"payload\":\"\"}" -o /dev/null -w "%{http_code}" -m 15)
    log "回退 runtime 重载 HTTP=$code"
  fi
  sleep 3
  # 重拉动态 provider（cfpilot 池），静态节点以本次重载为准
  if [ -S "$MIHOMO_SOCK" ]; then
    local pn pcode=0
    for pn in 1 2 3; do
      pcode=$(curl -s --unix-socket "$MIHOMO_SOCK" -X PUT "http://localhost/providers/proxies/$PROVIDER" -o /dev/null -w "%{http_code}")
      log "本机重拉 provider 第 ${pn} 次 HTTP=${pcode}"
      [ "$pcode" = "204" ] && break
      sleep 3
    done
  fi
  log "本机同步完成；若静态优选节点未生效，在 Verge 订阅页点一次「重新激活」重新合成 runtime"
  probe_tunnel_nodes
}

# ---------- 回写后用 mihomo 内核 API 实测本次 6 条隧道优选节点延迟（A1：替代直连探活） ----------
probe_tunnel_nodes() {
  [ "$DO_APPLY_TUNNEL" = "1" ] || return 0
  [ "$DO_SYNC_LOCAL" = "1" ] || return 0
  [ "$DRY_RUN" = "1" ] && { log "DRY: 内核实测本次回写的隧道优选节点延迟"; return 0; }
  [ -S "$MIHOMO_SOCK" ] || { log "WARN: 内核 socket 不可用，跳过隧道节点内核实测"; return 0; }
  local pick="$DIR/.tunnel_pick.env"
  [ -s "$pick" ] || { log "无本次回写映射，跳过内核实测"; return 0; }
  log "== 内核实测本次回写的隧道优选节点（gstatic 204，timeout 5s；仅观测不自动剔除） =="
  local name ip enc out d
  while IFS='=' read -r name ip; do
    [ -z "$name" ] && continue
    enc=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1], safe=""))' "$name" 2>/dev/null)
    out=$(curl -s --unix-socket "$MIHOMO_SOCK" --get "http://localhost/proxies/$enc/delay" \
      --data-urlencode "timeout=5000" \
      --data-urlencode "url=http://www.gstatic.com/generate_204" -m 8 2>/dev/null)
    d=$(printf '%s' "$out" | python3 -c "import sys,json
try:
    v=json.load(sys.stdin).get('delay')
    print(v if v else 'ERR')
except Exception:
    print('ERR')" 2>/dev/null)
    if [ "$d" = "ERR" ] || [ -z "$d" ]; then
      log "  $name ($ip): 超时/不可达（请关注，fallback 组会自动跳过）"
    else
      log "  $name ($ip): ${d}ms"
    fi
  done < "$pick"
}

# ---------- 统一收尾：线上发布 + 本机同步（A 路径显式调用；兜底路径在代理恢复后由 restore 调用） ----------
finalize() {
  publish_worker
  sync_local_profile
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
  # 代理恢复后再做线上发布 / 本机同步（A 路径 SHUTDOWN=0 会在上方提前 return，由 main 显式 finalize，不重复）
  finalize
  log "恢复完成"
}
trap restore_proxies EXIT

# ---------- 主流程 ----------
main() {
  log "########## CFPilot 隧道回写变体开始（DRY_RUN=${DRY_RUN} FORCE=${FORCE:-0}） ##########"

  # 编排：等运行版退出、判定节流、必要时静置（避免并发关代理栈）
  wait_for_primary

  # 运行版等待超时仍在跑：不并发、不兜底，直接退出（SHUTDOWN=0，trap restore 安全跳过）
  if [ "$PRIMARY_BUSY" = "1" ]; then
    log "########## 变体退出：运行版仍在运行，本轮不动作 ##########"
    exit 0
  fi

  # 分支①：运行版本轮节流跳过（未满 3 天），变体跟随退出；FORCE=1 手动强制时不拦截
  if [ "${FORCE:-0}" != "1" ] && [ "$PRIMARY_SKIPPED" = "1" ]; then
    log "########## 变体退出：运行版节流中，结果未更新，无需回写/发布 ##########"
    exit 0
  fi

  # 分支② A：运行版本轮已成功产出结果 → 直接复用；不重新扫描、不覆盖 d1 池、不关代理栈
  if primary_result_ready; then
    log "== A 路径：复用运行版本轮结果 ${RESULTS}；仅隧道回写 + 重建 + 发布 + 本机同步 =="
    sync_tunnel_static
    if [ "$TUNNEL_CHANGED" = "1" ]; then
      finalize
    else
      log "两份 yaml 无实际变化，跳过线上发布与本机重载（d1 池已由运行版自行重拉）"
    fi
    [ "$DRY_RUN" != "1" ] && touch "$STATE"
    log "########## 变体结束（A 复用运行版结果） ##########"
    return 0
  fi

  # 分支③ 兜底：到期日运行版未成功产出（scan 失败/异常/未被拉起）且进程已退出 → 自扫一轮
  log "== 兜底路径：运行版本轮无有效新结果，变体自行扫描（push=${PUSH_MODE}，判据与运行版一致） =="
  read_panel_config
  sync_pool
  shutdown_proxies
  precheck_panel

  log "== 执行 cfpilot scan（纯直连，top=${TOP}, push=${PUSH_MODE}，sample=${SAMPLE}, family=${FAMILY}；速度门槛 ${SPEED_MIN}MB/s） =="
  if [ "$DRY_RUN" = "1" ]; then
    log "DRY: $CFPILOT scan --host ${HOST} --panel ${PANEL} --top ${TOP} --push-mode ${PUSH_MODE} --sample ${SAMPLE} --family ${FAMILY}（探针默认 /__edge_probe，三阶校验；国家过滤在结果层按清单 ${COUNTRIES} 收口）"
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

  # 隧道回写（兜底时代理仍关闭，TUNNEL_PROBE=1 可直连探活）；main 返回后 EXIT 触发 restore：
  # 恢复代理栈 → 兜底补回填 → finalize（发布 + 本机同步 + 内核实测）
  sync_tunnel_static

  log "########## 变体结束（兜底自扫） ##########"
}

main "$@"
