#!/usr/bin/env bash
set -Eeuo pipefail

# CFST 优选 IP 测速，并通过 Worker 的 /ip-pool/update 接口更新 D1。
# 不再通过 Cloudflare API 修改 Worker 变量/重新部署。
# 支持 --config / --dry-run / --check-only。

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="${BASE_DIR:-$SCRIPT_DIR}"
CONFIG_FILE="${CONFIG_FILE:-$BASE_DIR/config.conf}"
LOG_FILE="${LOG_FILE:-$BASE_DIR/update.log}"
DRY_RUN=false
CHECK_ONLY=false

usage() {
  cat <<'EOF'
Usage: update_proxyip.sh [options]
Options:
  --config FILE        指定配置文件路径 (默认: ./config.conf)
  --dry-run            仅测速并生成 payload，不调用更新接口
  --check-only         仅检查配置，不测速、不更新
  --log FILE           指定日志文件
  --help               显示帮助
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) [[ $# -ge 2 ]] || { echo "缺少配置文件参数" >&2; exit 1; }; CONFIG_FILE="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --check-only) CHECK_ONLY=true; shift ;;
    --log) [[ $# -ge 2 ]] || { echo "缺少日志文件参数" >&2; exit 1; }; LOG_FILE="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage >&2; exit 1 ;;
  esac
done

# 环境变量（GitHub Secrets）优先于配置文件中的占位值。
_env_NODE_HEALTH_SECRET="${NODE_HEALTH_SECRET:-}"
_env_CLOUDFLARE_API_TOKEN="${CLOUDFLARE_API_TOKEN:-}"
_env_CLOUDFLARE_ACCOUNT_ID="${CLOUDFLARE_ACCOUNT_ID:-}"
if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi
[[ -n "$_env_NODE_HEALTH_SECRET" ]] && NODE_HEALTH_SECRET="$_env_NODE_HEALTH_SECRET"
[[ -n "$_env_CLOUDFLARE_API_TOKEN" ]] && CLOUDFLARE_API_TOKEN="$_env_CLOUDFLARE_API_TOKEN"
[[ -n "$_env_CLOUDFLARE_ACCOUNT_ID" ]] && CLOUDFLARE_ACCOUNT_ID="$_env_CLOUDFLARE_ACCOUNT_ID"

PROXYIP_API_URL="${PROXYIP_API_URL:-https://xiluobo1.dpdns.org/ip-pool/update}"
PROXYIP_COUNT="${PROXYIP_COUNT:-20}"
WORKER_NAME="${WORKER_NAME:-cf-worker-quota}"
# 扩大来源：top400 扫描列表 + 原有来源。旧的 best-cf-ip-collected.txt 已被上游移除。
PROXY_SOURCE_URLS="${PROXY_SOURCE_URLS:-https://raw.githubusercontent.com/LancelotRar/best-cf-ips/main/best-cf-ip-scanned-top400.txt https://raw.githubusercontent.com/LancelotRar/best-cf-ips/main/best-cf-ip-scanned-top100.txt}"
CFST_BIN="${CFST_BIN:-$BASE_DIR/cfst}"
NODE_HEALTH_SECRET="${NODE_HEALTH_SECRET:-}"
CLOUDFLARE_API_TOKEN="${CLOUDFLARE_API_TOKEN:-}"
CLOUDFLARE_ACCOUNT_ID="${CLOUDFLARE_ACCOUNT_ID:-}"

log() { echo "[$(date '+%F %T')] $*" | tee -a "$LOG_FILE"; }

if [[ "$CHECK_ONLY" == true ]]; then
  [[ -n "$NODE_HEALTH_SECRET" ]] || { echo "NODE_HEALTH_SECRET 未设置" >&2; exit 1; }
  echo "配置检查通过: api=$PROXYIP_API_URL count=$PROXYIP_COUNT worker=$WORKER_NAME"
  exit 0
fi

[[ -n "$NODE_HEALTH_SECRET" ]] || { echo "NODE_HEALTH_SECRET 未设置" >&2; exit 1; }
cd "$BASE_DIR"
mkdir -p "$(dirname -- "$LOG_FILE")"

if [[ ! -x "$CFST_BIN" ]]; then
  log "下载 CloudflareSpeedTest"
  tmp_tar="$(mktemp)"
  curl -fsSL -o "$tmp_tar" "https://github.com/XIU2/CloudflareSpeedTest/releases/latest/download/cfst_linux_amd64.tar.gz"
  tar -xzf "$tmp_tar" -C "$BASE_DIR"
  chmod +x "$BASE_DIR/cfst" 2>/dev/null || true; rm -f "$tmp_tar"
  CFST_BIN="$(find "$BASE_DIR" -maxdepth 3 -type f \( -name cfst -o -name CloudflareST \) | head -n 1)"; ls -la "$BASE_DIR"; chmod +x "$CFST_BIN" 2>/dev/null || true
fi
[[ -x "$CFST_BIN" ]] || { echo "cfst 不可执行: $CFST_BIN" >&2; exit 1; }

log "下载 IP 来源"
: > candidates.raw
for url in $PROXY_SOURCE_URLS; do
  log "来源: $url"
  curl -fsSL --max-time 60 "$url" >> candidates.raw || log "警告: 来源下载失败: $url"
  echo >> candidates.raw
done

python3 - <<'PY'
import re
seen = {}
for line in open('candidates.raw', encoding='utf-8', errors='ignore'):
    line = line.strip()
    m = re.match(r'^(\d{1,3}(?:\.\d{1,3}){3})(?::(\d+))?(?:#([A-Za-z]{2}))?', line)
    if not m:
        continue
    host, port, country = m.group(1), m.group(2) or '443', (m.group(3) or '').upper()
    if host not in seen:
        seen[host] = (port, country)
    if len(seen) >= 600:
        break
with open('candidates.tsv', 'w') as f:
    for host, (port, country) in seen.items():
        f.write(f"{host}\t{port}\t{country}\n")
with open('ip.txt', 'w') as f:
    for host in seen:
        f.write(host + '\n')
print(f"候选 IP: {len(seen)}")
PY
[[ -s ip.txt ]] || { echo "没有可用候选 IP" >&2; exit 1; }

rm -f result.csv
log "开始测速（不做 CFCOLO 过滤）"
# 不传 -cfcolo：GitHub runner 出口 colo 不在 TPE/KHH，过滤会导致可用数为 0。
"$CFST_BIN" -f ip.txt -o result.csv -n 200 -t 4 -tp 443 -httping -dn "$PROXYIP_COUNT" -dt 10 -tl 1000 -tll 0 -sl 0 || log "警告: cfst 退出码非 0，将尝试回退"

PROXYIP_COUNT="$PROXYIP_COUNT" WORKER_NAME="$WORKER_NAME" \
CLOUDFLARE_API_TOKEN="$CLOUDFLARE_API_TOKEN" CLOUDFLARE_ACCOUNT_ID="$CLOUDFLARE_ACCOUNT_ID" \
python3 - <<'PY'
import csv, json, os, re, urllib.request

count = int(os.environ.get('PROXYIP_COUNT', '20'))
candidates = {}
for line in open('candidates.tsv'):
    parts = line.rstrip('\n').split('\t')
    if len(parts) == 3:
        candidates[parts[0]] = {'country': parts[2], 'port': 443}

selected = []
if os.path.exists('result.csv'):
    with open('result.csv', newline='') as f:
        for row in csv.reader(f):
            if not row or not re.match(r'^\d{1,3}(?:\.\d{1,3}){3}$', row[0].strip()):
                continue
            host = row[0].strip()
            if host not in selected:
                selected.append(host)
            if len(selected) >= count:
                break

if not selected:
    print('测速结果为空，回退到现有 PROXYIP 变量')
    token = os.environ.get('CLOUDFLARE_API_TOKEN', '')
    account = os.environ.get('CLOUDFLARE_ACCOUNT_ID', '')
    worker = os.environ.get('WORKER_NAME', 'cf-worker-quota')
    if token and account:
        req = urllib.request.Request(
            f'https://api.cloudflare.com/client/v4/accounts/{account}/workers/scripts/{worker}/settings',
            headers={'Authorization': f'Bearer {token}'})
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                data = json.load(resp)
            for b in data.get('result', {}).get('bindings', []):
                if b.get('name') == 'PROXYIP' and b.get('text'):
                    for item in re.split(r'[,\n]', b['text']):
                        m = re.match(r'^\s*(\d{1,3}(?:\.\d{1,3}){3})(?::(\d+))?(?:#([A-Za-z]{2}))?', item)
                        if m and m.group(1) not in selected:
                            selected.append(m.group(1))
                            candidates.setdefault(m.group(1), {'country': (m.group(3) or '').upper(), 'port': 443})
                        if len(selected) >= count:
                            break
        except Exception as e:
            print(f'读取现有 PROXYIP 失败: {e}')
if not selected:
    print('回退到候选列表前若干个 IP')
    selected = list(candidates)[:count]
if not selected:
    raise SystemExit('没有可提交的 IP')

proxy = []
for host in selected[:count]:
    info = candidates.get(host, {'country': '', 'port': 443})
    proxy.append({'country': info['country'] or 'US', 'host': host, 'port': 443})
with open('payload.json', 'w') as f:
    json.dump({'proxy': proxy}, f)
print(f"将提交 {len(proxy)} 个 proxy IP: " + ', '.join(p['host'] for p in proxy))
PY

if [[ "$DRY_RUN" == true ]]; then
  log "dry-run: payload 已生成，未调用更新接口"
  cat payload.json; echo
  exit 0
fi

log "调用 $PROXYIP_API_URL 更新 D1"
http_code="$(curl -sS -o response.json -w '%{http_code}' --max-time 60 -X POST "$PROXYIP_API_URL" \
  -H "Authorization: Bearer $NODE_HEALTH_SECRET" \
  -H 'Content-Type: application/json' \
  --data @payload.json)"
log "接口响应 HTTP $http_code: $(cat response.json)"
[[ "$http_code" == "200" ]] || { echo "更新失败，HTTP $http_code" >&2; exit 1; }
log "更新成功"
