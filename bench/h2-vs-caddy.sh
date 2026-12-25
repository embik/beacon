#!/usr/bin/env bash
# Repeatable, physically isolated, interleaved HTTP/2 + TLS 1.3 static benchmark.
# Runs interleaved rounds across servers and reports median [min..max] to reduce
# laptop turbo-boost/thermal bias and outlier skew.
# Requires: cinch-seed (or CINCH_BIN), h2load, openssl, python3, taskset, curl.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BENCH_DIR="${BENCH_DIR:-/var/tmp/beacon-bench}"
CADDY_VERSION="${CADDY_VERSION:-2.11.9}"
CADDY_BIN="${CADDY_BIN:-$BENCH_DIR/bin/caddy-$CADDY_VERSION}"
CINCH_BIN="${CINCH_BIN:-cinch-seed}"
CINCH_BASE="${CINCH_BASE:-/usr/share/cinch/stdlib}"
# Isolate whole physical cores (on 8C/16T: cores 0-1 = CPUs 0,1,8,9; cores 2-7 = CPUs 2-7,10-15).
SERVER_CPUS="${SERVER_CPUS:-0,1,8,9}"
CLIENT_CPUS="${CLIENT_CPUS:-2-7,10-15}"
SERVER_THREADS="${SERVER_THREADS:-4}"
CLIENT_THREADS="${CLIENT_THREADS:-4}"
RUNS="${RUNS:-5}"
DURATION="${DURATION:-5}"
WARMUP="${WARMUP:-1}"
COOLDOWN="${COOLDOWN:-2}"
BEACON_PORT="${BEACON_PORT:-19443}"
CADDY_PORT="${CADDY_PORT:-19444}"
NGINX_PORT="${NGINX_PORT:-19445}"
NGINX_BIN="${NGINX_BIN:-$(command -v nginx 2>/dev/null || ([ -x /usr/sbin/nginx ] && echo /usr/sbin/nginx) || true)}"

mkdir -p "$BENCH_DIR/bin" "$BENCH_DIR/www" "$BENCH_DIR/tls" "$BENCH_DIR/nginx"

SERVER_PID=""
cleanup() {
  if [[ -n "$SERVER_PID" ]]; then
    pkill -TERM -P "$SERVER_PID" 2>/dev/null || true
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

for cmd in "$CINCH_BIN" h2load openssl python3 taskset curl; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "missing required tool: $cmd" >&2; exit 1; }
done

# 1. Fetch pinned static Caddy release once into $BENCH_DIR/bin.
if [[ ! -x "$CADDY_BIN" ]]; then
  echo "Downloading Caddy v${CADDY_VERSION}..." >&2
  curl -sSL \
    "https://github.com/caddyserver/caddy/releases/download/v${CADDY_VERSION}/caddy_${CADDY_VERSION}_linux_amd64.tar.gz" \
    -o "$BENCH_DIR/caddy.tar.gz"
  tar -xzf "$BENCH_DIR/caddy.tar.gz" -C "$BENCH_DIR/bin" caddy
  mv "$BENCH_DIR/bin/caddy" "$CADDY_BIN"
  chmod +x "$CADDY_BIN"
  rm -f "$BENCH_DIR/caddy.tar.gz"
fi

# 2. Generate deterministic static assets and ECDSA P-256 test certificate.
python3 - <<PY
open("$BENCH_DIR/www/1k.json", "wb").write(b'{"msg":"' + b'a'*1000 + b'"}')
open("$BENCH_DIR/www/10k.html", "wb").write(b'<html><body>' + b'x'*10214 + b'</body></html>')
open("$BENCH_DIR/www/100k.js", "wb").write(b'// ' + b'y'*102397)
PY

if [[ ! -f "$BENCH_DIR/tls/cert.pem" || ! -f "$BENCH_DIR/tls/key.pem" ]]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -sha256 \
    -keyout "$BENCH_DIR/tls/key.pem" -out "$BENCH_DIR/tls/cert.pem" \
    -days 1 -nodes -subj "/CN=localhost" \
    -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null
fi

# 3. Build beacon with optimizations enabled (prefer newest LLVM slot).
for llvm_dir in /usr/lib/llvm/22/bin /usr/lib/llvm/23/bin; do
  [[ -d "$llvm_dir" ]] && export PATH="$llvm_dir:$PATH"
done
export CINCH_BASE
export CINCH_SHARED_CACHE="${CINCH_SHARED_CACHE:-$BENCH_DIR/cinch-cache}"
export CINCH_BASE_ARTIFACT="${CINCH_BASE_ARTIFACT:-0}"
export CINCH_BASE_CACHE="${CINCH_BASE_CACHE:-0}"
export TMPDIR="${TMPDIR:-$BENCH_DIR/tmp}"
mkdir -p "$CINCH_SHARED_CACHE" "$TMPDIR"

echo "Building beacon (--opt-level 2)..." >&2
(cd "$REPO_ROOT" && "$CINCH_BIN" build --opt-level 2 packages/server/src/main.cinch -o "$BENCH_DIR/beacon")

cat <<EOF > "$BENCH_DIR/beacon.toml"
[server]
host = "127.0.0.1"
port = $BEACON_PORT
workers = ${BEACON_WORKERS:-$SERVER_THREADS}
max_connections = ${BEACON_MAX_CONNS:-1024}

[static]
root = "$BENCH_DIR/www"
index = "10k.html"

[tls]
enabled = true
cert = "$BENCH_DIR/tls/cert.pem"
key = "$BENCH_DIR/tls/key.pem"
EOF

cat <<EOF > "$BENCH_DIR/Caddyfile"
{
	admin off
	auto_https disable_redirects
}

https://127.0.0.1:$CADDY_PORT {
	tls $BENCH_DIR/tls/cert.pem $BENCH_DIR/tls/key.pem
	root * $BENCH_DIR/www
	file_server
}
EOF

cat <<EOF > "$BENCH_DIR/nginx/nginx.conf"
worker_processes $SERVER_THREADS;
daemon off;
pid $BENCH_DIR/nginx/nginx.pid;
error_log /dev/null crit;

events {
    worker_connections 1024;
}

http {
    default_type application/octet-stream;
    types {
        text/html html;
        application/json json;
        text/javascript js;
    }
    access_log off;
    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    client_body_temp_path $BENCH_DIR/nginx/body;
    proxy_temp_path $BENCH_DIR/nginx/proxy;
    fastcgi_temp_path $BENCH_DIR/nginx/fastcgi;
    uwsgi_temp_path $BENCH_DIR/nginx/uwsgi;
    scgi_temp_path $BENCH_DIR/nginx/scgi;

    server {
        listen 127.0.0.1:$NGINX_PORT ssl reuseport;
        http2 on;
        ssl_certificate $BENCH_DIR/tls/cert.pem;
        ssl_certificate_key $BENCH_DIR/tls/key.pem;
        ssl_protocols TLSv1.3;
        root $BENCH_DIR/www;
        location / {
            try_files \$uri =404;
        }
    }
}
EOF

RESULTS_CSV="$BENCH_DIR/results.csv"
echo "round,server,scenario,rps,failed,rss_kb" > "$RESULTS_CSV"

verify_flow_control() {
  local label="$1" url="$2"
  local out failed
  out="$(taskset -c "$CLIENT_CPUS" h2load -w 16 -W 16 -n 100 -c 4 -m 8 -t 2 "$url" 2>&1)"
  failed="$(awk '/requests:/{print $10}' <<<"$out")"
  if [[ "${failed:-1}" != "0" ]]; then
    echo "FAIL: $label failed strict 64 KiB H2 flow-control check (failed=${failed:-?})" >&2
    exit 1
  fi
}

run_h2load_csv() {
  local round="$1" label="$2" scenario="$3" url="$4" conns="$5" streams="$6"
  local out rps failed
  out="$(taskset -c "$CLIENT_CPUS" h2load -D "$DURATION" --warm-up-time="$WARMUP" -c "$conns" -m "$streams" -t "$CLIENT_THREADS" "$url" 2>&1)"
  rps="$(awk '/finished in/{gsub(/,/,""); print $4}' <<<"$out")"
  failed="$(awk '/requests:/{print $10}' <<<"$out")"
  printf '"%s","%s","%s",%s,%s,0\n' "$round" "$label" "$scenario" "${rps:-0}" "${failed:-1}" >> "$RESULTS_CSV"
}

sum_rss_kb() {
  local root_pid="$1"
  local pids="$root_pid $(pgrep -P "$root_pid" 2>/dev/null || true)"
  local total=0
  for p in $pids; do
    local v
    v="$(awk '/VmHWM/{print $2}' "/proc/$p/status" 2>/dev/null || echo 0)"
    total=$((total + v))
  done
  echo "$total"
}

bench_round() {
  local round="$1" label="$2" port="$3" check_fc="$4"
  shift 4
  taskset -c "$SERVER_CPUS" "$@" >/dev/null 2>&1 &
  SERVER_PID=$!
  sleep 1
  if [[ "$check_fc" == "1" ]]; then
    verify_flow_control "$label" "https://127.0.0.1:${port}/100k.js"
  fi
  run_h2load_csv "$round" "$label" "1k"   "https://127.0.0.1:${port}/1k.json"  64 16
  run_h2load_csv "$round" "$label" "10k"  "https://127.0.0.1:${port}/10k.html" 32 16
  run_h2load_csv "$round" "$label" "100k" "https://127.0.0.1:${port}/100k.js"  16 16
  local rss
  rss="$(sum_rss_kb "$SERVER_PID")"
  printf '"%s","%s","rss",0,0,%s\n' "$round" "$label" "$rss" >> "$RESULTS_CSV"
  pkill -TERM -P "$SERVER_PID" 2>/dev/null || true
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
  sleep "$COOLDOWN"
}

BEACON_LABEL="beacon (${SERVER_THREADS}w, uring)"
CADDY_LABEL="caddy v${CADDY_VERSION} (P=${SERVER_THREADS})"
NGINX_LABEL=""
if [[ -n "$NGINX_BIN" && -x "$NGINX_BIN" ]]; then
  NGINX_VER="$("$NGINX_BIN" -v 2>&1 | sed 's/.*nginx\///')"
  NGINX_LABEL="nginx ${NGINX_VER} (${SERVER_THREADS}w)"
fi

for ((r = 1; r <= RUNS; r++)); do
  echo "Round ${r}/${RUNS}..." >&2
  fc="$([[ "$r" -eq 1 ]] && echo 1 || echo 0)"
  bench_round "$r" "$BEACON_LABEL" "$BEACON_PORT" "$fc" \
    "$BENCH_DIR/beacon" --config "$BENCH_DIR/beacon.toml"
  bench_round "$r" "$CADDY_LABEL" "$CADDY_PORT" "$fc" \
    env "GOMAXPROCS=$SERVER_THREADS" "$CADDY_BIN" run --config "$BENCH_DIR/Caddyfile" --adapter caddyfile
  if [[ -n "$NGINX_LABEL" ]]; then
    bench_round "$r" "$NGINX_LABEL" "$NGINX_PORT" "$fc" \
      "$NGINX_BIN" -p "$BENCH_DIR/nginx" -c "$BENCH_DIR/nginx/nginx.conf"
  fi
done

GOV="$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)"
echo
echo "HTTP/2 + TLS 1.3 Interleaved Benchmark (runs: ${RUNS}, ${DURATION}s + ${WARMUP}s warmup, cooldown: ${COOLDOWN}s, governor: ${GOV})"
echo "Server CPUs: ${SERVER_CPUS} | Client CPUs: ${CLIENT_CPUS} | h2load -t ${CLIENT_THREADS}"
echo

python3 - "$RESULTS_CSV" "$NGINX_LABEL" <<'PY'
import csv, statistics, sys
from collections import defaultdict

csv_path, nginx_label = sys.argv[1], sys.argv[2]
rps_map = defaultdict(list)
fail_map = defaultdict(int)
rss_map = defaultdict(list)
servers = []

with open(csv_path) as f:
    for row in csv.DictReader(f):
        srv = row["server"]
        if srv not in servers:
            servers.append(srv)
        sc = row["scenario"]
        if sc == "rss":
            rss_map[srv].append(int(row["rss_kb"]))
        else:
            rps_map[(srv, sc)].append(float(row["rps"]))
            fail_map[(srv, sc)] += int(row["failed"])

def fmt_rps(vals, fails):
    med = statistics.median(vals)
    lo, hi = min(vals), max(vals)
    suffix = f", failed={fails}" if fails else ""
    return f"{med:,.0f} [{lo:,.0f}..{hi:,.0f}]{suffix}"

print("| Server | 1k (c=64,m=16) req/s | 10k (c=32,m=16) req/s | 100k (c=16,m=16) req/s | Peak RSS (median) |")
print("| --- | --- | --- | --- | --- |")
for srv in servers:
    c1 = fmt_rps(rps_map[(srv, "1k")], fail_map[(srv, "1k")])
    c10 = fmt_rps(rps_map[(srv, "10k")], fail_map[(srv, "10k")])
    c100 = fmt_rps(rps_map[(srv, "100k")], fail_map[(srv, "100k")])
    rss_med = statistics.median(rss_map[srv]) / 1024.0
    print(f"| {srv} | {c1} | {c10} | {c100} | {rss_med:.1f} MB |")
if not nginx_label:
    print("| nginx | skipped (install www-servers/nginx or set NGINX_BIN) | - | - | - |")
PY
