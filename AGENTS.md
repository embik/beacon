# Beacon Agent & Engineering Guidelines

## Core Principles

- **Secure by default:** Beacon must serve traffic safely out of the box and minimize the security knowledge an operator needs to have.
  - Emit safe default HTTP response headers on every response (`X-Content-Type-Options: nosniff`, `Referrer-Policy: strict-origin-when-cross-origin`, `X-Frame-Options: DENY`, and `Strict-Transport-Security: max-age=31536000; includeSubDomains` over TLS).
  - Default `Cache-Control` to `public, max-age=0, must-revalidate` with `ETag` / `Last-Modified` (`304 Not Modified`) so content stays fresh unless explicitly opted into long-lived caching via `[[static.cache]]`.
  - Enforce lexical path confinement against traversal (`..`, NUL bytes, backslashes) and never serve directory listings by default.
  - Prefer TLS 1.3 with modern cipher suites and curves (`X25519`, `P-256`).
- **Honest benchmarks:** Never disable access logging or add unconfigured RAM caches solely to inflate benchmark scores.

## Build, Check, and Benchmark

- `make check` — typecheck `packages/acme` and `packages/server`
- `make` — build optimized native `./beacon` (`--opt-level 2`, `CINCH_BASE_ARTIFACT=0`)
- `make debug` — fast unoptimized build
- `make bench` — run `./bench/h2-vs-caddy.sh` against pinned static Caddy
