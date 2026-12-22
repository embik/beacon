# Beacon

Static file HTTP server written in Cinch, structured as a multi-package workspace with a dedicated `beacon/acme` library package for future ACME (RFC 8555) TLS certificate automation.

## Layout

- `packages/server/` (`beacon/server`): HTTP/1.1 static file server and TOML configuration loader
- `packages/acme/` (`beacon/acme`): ACME client library (Milestone 2 stub)
- `beacon.toml`: Server configuration standard (schema v1)
- `public/`: Sample static root

## Build and Run

```sh
export CINCH_BASE=/home/embik/Workspace/github.com/iand675/cinch/packages/stdlib
export PATH="/usr/lib/llvm/22/bin:$PATH"

cinch build packages/server/src/main.cinch -o beacon
./beacon --config beacon.toml
```

## Milestones

1. Bare HTTP/1.1 static file server with `beacon.toml` configuration standard.
2. ACME (RFC 8555) client in `packages/acme` + TLS 1.3 serving via `Effect.Http.Server`.
