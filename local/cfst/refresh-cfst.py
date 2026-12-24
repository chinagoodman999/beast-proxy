#!/usr/bin/env python3
# cfst 优选：cfst 生成候选 -> curl 直连二次校验下载 -> 取前 3 个可用 CF 边缘 IP -> 刷新优选节点。
# 背景：多隧道 / TUN 常开环境下 cfst 下载测速常全 0、部分 CF 段被本地代理劫持成假延迟（0.x ms、HTTP 不通），
# 因此入选以 curl 真实下载校验为准：HTTP 200 且下载字节达标，按下载速度排序；被劫持/不通的 IP 自动淘汰。
#
# 路径可由环境变量覆盖（无需改脚本）：
#   CFST_BIN    cfst 二进制路径
#   CFOPT_DIR   候选 IP / 结果目录
#   MAC_YAML    本地主 Clash 配置（含优选节点段）
#   VERGE_PROFILE  Clash Verge profile 路径（留空则只改 MAC_YAML）
#   RESTART_VERGE  1=跑完重启 Clash Verge 下发；0=不重启（默认 1）
import csv, re, subprocess, sys, os, time
from concurrent.futures import ThreadPoolExecutor

CFST = os.environ.get("CFST_BIN", os.path.expanduser("~/.local/bin/cfst"))
CFDIR = os.environ.get("CFOPT_DIR", os.path.expanduser("~/.local/share/cfopt"))
MAC = os.environ.get("MAC_YAML", "")
PROFILE = os.environ.get("VERGE_PROFILE", "")
RESTART_VERGE = os.environ.get("RESTART_VERGE", "1") == "1"

TRACE_HOST = "speed.cloudflare.com"
DOWN_URL = f"https://{TRACE_HOST}/__down?bytes=1000000"
MIN_BYTES = 500_000      # 校验至少下到 0.5MB
CANDIDATE_N = 50         # 从 cfst 结果取延迟最低前 N 个做二次校验

if not MAC:
    print("[cfst] 未设置 MAC_YAML，无法回写节点配置", file=sys.stderr)
    sys.exit(2)

# 1) 跑一轮 cfst 延迟测速（下载列本机不可靠，仅用来生成候选池）
subprocess.run([CFST, "-n", "100", "-t", "3", "-dn", "3", "-dt", "5", "-p", "6",
                "-f", f"{CFDIR}/ip.txt", "-url",
                f"https://{TRACE_HOST}/__down?bytes=1000000"],
               cwd=CFDIR, check=False)

# 2) 读候选：丢包率 ≤0.33；下载>0 优先按速度，否则按延迟升序，取前 CANDIDATE_N
rows = []
with open(f"{CFDIR}/result.csv") as f:
    for row in csv.DictReader(f):
        try:
            rows.append((row["IP 地址"], float(row["下载速度(MB/s)"]),
                         float(row["丢包率"]), float(row["平均延迟"])))
        except (ValueError, KeyError):
            pass

pool = [r for r in rows if r[2] <= 0.33]
fast = sorted([r for r in pool if r[1] > 0], key=lambda r: r[1], reverse=True)
zero = sorted([r for r in pool if r[1] == 0], key=lambda r: (r[2], r[3]))
candidates = [r[0] for r in (fast + zero)[:CANDIDATE_N]]

# 3) curl 直连二次校验：真实下载 1MB，HTTP 200 且字节达标才算可用
def check_ip(ip):
    cmd = ["/usr/bin/curl", "-s", "--noproxy", "*",
           "--resolve", f"{TRACE_HOST}:443:{ip}",
           "-o", "/dev/null",
           "-w", "%{http_code} %{size_download} %{time_total}",
           "--max-time", "8", DOWN_URL]
    p = subprocess.run(cmd, capture_output=True, text=True)
    parts = p.stdout.split()
    if len(parts) != 3:
        return None
    code, size, tt = parts
    try:
        size_i, tt_f = int(size), max(float(tt), 0.001)
    except ValueError:
        return None
    if code == "200" and size_i >= MIN_BYTES:
        return (ip, size_i / tt_f, tt_f)   # ip, 字节/秒, 耗时
    return None

valid = []
with ThreadPoolExecutor(max_workers=6) as ex:
    for r in ex.map(check_ip, candidates):
        if r:
            valid.append(r)

valid.sort(key=lambda x: x[1], reverse=True)
ips = [v[0] for v in valid[:3]]

if len(ips) < 3:
    print(f"[cfst] 二次校验可用 IP 不足 3 个（通过 {len(valid)}），保留现有节点，不覆盖。")
    for v in valid:
        print("  可用:", v[0], f"{v[1]/1e6:.2f} MB/s", f"{v[2]:.2f}s")
    sys.exit(0)

print("[cfst] 入选（curl 下载校验通过，按速度排序）：")
for v in valid[:3]:
    print("  ", v[0], f"{v[1]/1e6:.2f} MB/s", f"{v[2]:.2f}s")

NODES = ["HK-CF 优选①", "HK-CF 优选②", "HK-CF 优选③",
         "US-CF 优选①", "US-CF 优选②", "US-CF 优选③"]

def patch(path, ips):
    if not path or not os.path.exists(path):
        print(f"[cfst] 配置不存在，跳过 {path}")
        return
    txt = open(path).read()
    for i, node in enumerate(NODES):
        ip = ips[i % 3]
        pat = re.compile(
            r'(- name: "' + re.escape(node) + r'"\n(?:    .*\n)*?    server: )[^\n]+')
        new_txt, n = pat.subn(lambda m: m.group(1) + ip, txt, count=1)
        if n == 0:
            print(f"[cfst] 未找到节点 {node}，跳过")
            continue
        txt = new_txt
    open(path, "w").write(txt)

patch(MAC, ips)
patch(PROFILE, ips)
print("[cfst] 节点 server 已刷新：", MAC)
if PROFILE:
    print("[cfst] 节点 server 已刷新：", PROFILE)

# 4) 重启 Verge 让新 server 下发生效（内核 service 独立，代理仅瞬断）
if RESTART_VERGE:
    time.sleep(1)
    subprocess.run(["pkill", "-f", "Clash Verge"], check=False)
    time.sleep(2)
    subprocess.run(["open", "-a", "Clash Verge"], check=False)
    print("[cfst] 已重启 Clash Verge 下发新优选 IP")
