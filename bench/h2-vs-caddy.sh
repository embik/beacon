#!/usr/bin/env bash
# Repeatable, physically isolated HTTP/2 + TLS 1.3 static file benchmark: beacon vs Caddy.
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
DURATION="${DURATION:-5}"
WARMUP="${WARMUP:-1}"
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

run_h2load_dur() {
  local url="$1" conns="$2" streams="$3"
  local out rps bw failed
  out="$(taskset -c "$CLIENT_CPUS" h2load -D "$DURATION" --warm-up-time="$WARMUP" -c "$conns" -m "$streams" -t "$CLIENT_THREADS" "$url" 2>&1)"
  rps="$(awk '/finished in/{gsub(/,/,""); print $4}' <<<"$out")"
  bw="$(awk '/finished in/{print $6}' <<<"$out")"
  failed="$(awk '/requests:/{print $10}' <<<"$out")"
  printf "%s req/s (%s, failed=%s)" "${rps:-err}" "${bw:-?}" "${failed:-?}"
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
  echo "${total} kB"
}

bench_server() {
  local label="$1" port="$2"
  shift 2
  taskset -c "$SERVER_CPUS" "$@" >/dev/null 2>&1 &
  SERVER_PID=$!
  sleep 1
  verify_flow_control "$label" "https://127.0.0.1:${port}/100k.js"
  local r1 r10 r100 rss
  r1="$(run_h2load_dur "https://127.0.0.1:${port}/1k.json" 64 16)"
  r10="$(run_h2load_dur "https://127.0.0.1:${port}/10k.html" 32 16)"
  r100="$(run_h2load_dur "https://127.0.0.1:${port}/100k.js" 16 16)"
  rss="$(sum_rss_kb "$SERVER_PID")"
  pkill -TERM -P "$SERVER_PID" 2>/dev/null || true
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
  printf "| %s | %s | %s | %s | %s |\n" "$label" "$r1" "$r10" "$r100" "$rss"
}

echo
echo "HTTP/2 + TLS 1.3 Sustained Benchmark (${DURATION}s + ${WARMUP}s warmup, server CPUs: $SERVER_CPUS, client CPUs: $CLIENT_CPUS, h2load -t $CLIENT_THREADS)"
echo
echo "| Server | 1k (c=64,m=16) | 10k (c=32,m=16) | 100k (c=16,m=16) | Total Peak RSS |"
echo "| --- | --- | --- | --- | --- |"
bench_server "beacon (${SERVER_THREADS}w, uring)" "$BEACON_PORT" "$BENCH_DIR/beacon" --config "$BENCH_DIR/beacon.toml"
bench_server "caddy v${CADDY_VERSION} (P=${SERVER_THREADS})" "$CADDY_PORT" env "GOMAXPROCS=$SERVER_THREADS" "$CADDY_BIN" run --config "$BENCH_DIR/Caddyfile" --adapter caddyfile
if [[ -n "$NGINX_BIN" && -x "$NGINX_BIN" ]]; then
  NGINX_VER="$("$NGINX_BIN" -v 2>&1 | sed 's/.*nginx\///')"
  bench_server "nginx ${NGINX_VER} (${SERVER_THREADS}w)" "$NGINX_PORT" "$NGINX_BIN" -p "$BENCH_DIR/nginx" -c "$BENCH_DIR/nginx/nginx.conf"
else
  echo "| nginx | skipped (install www-servers/nginx or set NGINX_BIN) | - | - | - |"
fi
