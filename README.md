# Beacon

> [!WARNING]
> **Do not deploy this anywhere.** Beacon is a vibecoded experimental prototype written in [Cinch](https://github.com/iand675/cinch), a pre-alpha programming language. It exists purely for learning and experimentation and must never be exposed to real traffic or production workloads.

A static file HTTP/1.1 and HTTP/2 (TLS 1.3) server written in Cinch, structured as a multi-package workspace alongside a stubbed `beacon/acme` library package.

## What's Implemented

- **Event loop:** Multi-worker Linux `io_uring` (`SO_REUSEPORT`, multishot accept, async recv/send/close) bounded by `server.workers` and `server.max_connections`.
- **Protocols:** Plain HTTP/1.1 and TLS 1.3 (`Net.Tls.Fast`) with ALPN negotiation (`h2` with RFC 9113 flow-control windows + `http/1.1` fallback).
- **Static serving & headers:** Lexical path confinement, `ETag` + `Last-Modified` (`304 Not Modified`), per-path `[[static.cache]]` `Cache-Control` rules, font MIME types, and secure-by-default headers (`X-Content-Type-Options`, `Referrer-Policy`, `X-Frame-Options`, `Strict-Transport-Security` on TLS).
- **Formal verification:** Connection lifecycle transitions live in a sans-I/O kernel (`beacon/conn-kernel.cinch`) wired into `beacon/uring.cinch` and checked uncapped by Cinch's built-in `machine` model checker (`ConnLifecycleMachine`: 6 safety/deadlock-freedom invariants).
- **ACME (`packages/acme/`):** Domain types and client stub (not yet implemented).

## Layout

- `packages/server/` (`beacon/server`): `io_uring` server, TOML config loader, static handler, and verified connection kernel
- `packages/acme/` (`beacon/acme`): RFC 8555 ACME client library stub
- `beacon.toml`: Server configuration file (TOML)
- `bench/h2-vs-caddy.sh`: Sustained HTTP/2 + TLS 1.3 benchmark against pinned static Caddy
- `public/`: Sample static assets

## Build, Check, and Run

Requires the stage0 seed compiler for `cinch` (with `CINCH_BASE` pointing at Cinch's stdlib) and `clang`. Given how fast `cinch` is evolving, there's a good chance these make targets won't work for you, sorry!

```sh
make check   # typecheck + uncapped ConnLifecycleMachine model check
make         # build optimized native ./beacon (--opt-level 2)
./beacon --config beacon.toml
```

## Benchmark (`make bench`)

> [!NOTE]
> This benchmark is just an exercise for fun and is not meant to claim that Beacon is faster or better than Caddy. Caddy is a production-hardened, feature-rich web server that this project greatly admires; Beacon implements only a tiny fraction of what Caddy does (no `Range`, on-the-fly compression, middleware, reverse proxying, or working ACME automation).

Interleaved 5-round benchmark (`5s` + `1s` warmup per scenario, `2s` cooldown, `h2load -t 4`, strict 64 KiB `-w 16 -W 16` flow-control gate, disjoint physical cores `0,1,8,9` vs `2-7,10-15`, governor: `powersave`, access logging enabled, no in-memory file cache, `failed=0`), reporting **median [min..max]** req/s:

| Server | 1k (`c=64,m=16`) req/s | 10k (`c=32,m=16`) req/s | 100k (`c=16,m=16`) req/s | Peak RSS (median) |
| --- | ---: | ---: | ---: | ---: |
| `beacon` (4w, `io_uring`) | 217,261 [217,021..217,606] | 175,876 [173,433..177,837] | 35,675 [34,858..37,768] | 72.2 MB |
| `caddy v2.11.9` (`GOMAXPROCS=4`) | 42,853 [41,995..44,412] | 38,697 [37,877..39,262] | 18,464 [18,195..18,550] | 321.8 MB |
