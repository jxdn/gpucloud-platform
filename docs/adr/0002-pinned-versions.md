# ADR 0002: Pinned versions

**Status:** living document · **Started:** 2026-11-27

Every version is pinned exactly (spec 09 §0 rule 4). Update this file whenever a pin changes, in the same commit.

## Toolchains

| Tool | Version | Where it is pinned |
|---|---|---|
| Go language version | 1.27.0 | `go` directive in each `go.mod` |
| Go toolchain | go1.27.4 | `toolchain` directive in each `go.mod` (fetched automatically by older local Go) |
| Node.js | 26.13.1 (LTS) | `gpucloud-portal/.nvmrc` |
| golangci-lint | v2.15.0 | CI (`golangci-lint-action` `version:`); local install should match |
| kind | v0.33.0 | local install; dev scripts (T24) will check it |
| shellcheck | preinstalled on `ubuntu-24.04` runners; 0.11.0 locally | gpucloud-platform CI |

## GitHub Actions

| Action | Version |
|---|---|
| actions/checkout | v7.0.1 |
| actions/setup-go | v7.0.0 (v7.1.0 was under two weeks old at pin time) |
| actions/setup-node | v7.1.0 |
| golangci/golangci-lint-action | v9.3.0 |
| Runner image | ubuntu-24.04 |

## Go modules

| Module | Version | Used by |
|---|---|---|
| github.com/spf13/cobra | v1.10.2 (released 2025-12-03) | gpucloud-cli (T09: command tree) |
| k8s.io/apimachinery | v0.37.2 (v0.37.3 was under two weeks old) | gpucloud-api (quantity parsing); gpucloud-agent (T06). Hub and agent use the same minor for client-go and api |
| k8s.io/client-go | v0.37.2 (released 2026-10-28; matches apimachinery) | gpucloud-agent (T06): clientset, discovery, fake clientset in tests. Its own go.mod fixes the indirect versions (golang.org/x/net v0.57.0, golang.org/x/oauth2 v0.36.0, k8s.io/klog/v2 v2.140.0, ...) |
| k8s.io/api | v0.37.2 (released 2026-10-28) | gpucloud-agent (T06): core/v1 types |
| github.com/jxdn/gpucloud-api | v0.3.0 (hub, agent; T07) and v0.2.0 (cli) | gpucloud-hub (v0.1.0 from T03, v0.2.0 from AUTH-01, v0.3.0 from T07); gpucloud-agent (T06, v0.3.0 from T07); gpucloud-cli (T09, v0.2.0). v0.0.1 was withdrawn (same code, rewritten commit metadata) |
| modernc.org/sqlite | v1.62.0 (v1.63.0 was under two weeks old) | gpucloud-hub (pure Go, no CGO) |
| github.com/stretchr/testify | v1.12.1 | gpucloud-hub, gpucloud-agent and gpucloud-cli tests (`require`) |
| github.com/go-chi/chi/v5 | v5.5.0 | gpucloud-hub (HTTP router) |
| golang.org/x/crypto | v0.59.0 (released 2026-11-11) | gpucloud-hub: `argon2` only (password hashing, doc 10 §4.1). Raises the hub's indirect golang.org/x/sys to v0.50.0 (2026-11-06) |
| github.com/coder/websocket | v1.8.15 (released 2026-06-15) | gpucloud-api `tunnel` (T07): WebSocket accept/dial, `NetConn` for yamux; hub and agent through it. Agent tests use it for WebSocket echoes |
| github.com/hashicorp/yamux | v0.1.2 (released 2024-09-06, the latest tag) | gpucloud-api `tunnel` (T07): stream multiplexing over the WebSocket |
| golang.org/x/term | v0.48.0 (released 2026-11-09) | gpucloud-cli: hidden password prompt for `hubctl login` and `hubctl user passwd` (doc 10 §0.1). Requires golang.org/x/sys v0.50.0 (2026-11-06) |

## npm packages (gpucloud-portal)

Exact versions are recorded in `gpucloud-portal/package.json` and `package-lock.json`, installed with
`npm install --save-exact --before=<date two weeks earlier>` so nothing newer than two weeks is pulled in.

## Container images

Pinned by tag and digest (`repo:tag@sha256:...`, the multi-arch index digest).

| Image | Tag | Digest | Released | Used by |
|---|---|---|---|---|
| vllm/vllm-openai | v0.33.0 (v0.34.0, 2026-11-16, was under two weeks old) | `sha256:d825baf9ce4b1b6bfc5ecc7b79880c7e6748c65a72d697ce3d47607aafa84c6e` | 2026-11-02 (image pushed) | gpucloud-hub `internal/desired` (T11): `vllm` runtime. Flags still to verify in T12 |
| ghcr.io/ggml-org/llama.cpp | server-v1.0.0-b12359-b1b770d (llama.cpp v1.0.0, CPU server image; b12375, 2026-11-14, was at the two-week line, so not used) | `sha256:e3032ea0712da96dec820c770626385de4322dd06619fb5829256a504bbc9375` | 2026-11-13 | gpucloud-hub `internal/desired` (T11): `llamacpp` runtime. Flags still to verify in T12 |

## To pin later

kubectl in the hub image, Caddy, base images (`debian:bookworm-slim`, distroless). Pin them in the tasks that introduce them (T11, T12, T23, T24).
