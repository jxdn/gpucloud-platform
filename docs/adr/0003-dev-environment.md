# ADR 0003: Dev environment and e2e on kind

**Status:** accepted · **Date:** 2026-11-29 (T24, T25)

## Context

Spec 09 §11.3 asks to record whether pods in the kind cluster can reach the hub by its container name, or whether
the dev scripts need the IP fallback. Spec 11 §2.5 puts a TLS gateway in front of the hub in every environment.

## Decisions

| Topic | Decision |
|---|---|
| Name resolution | The agent dials `https://gateway:8443`. Pods resolve the container name `gateway` through the kind node's Docker DNS, because the gateway, hub, portal and kind node share the Docker network `kind`. Verified with colima (Docker 27, arm64); the e2e CI job on `ubuntu-24.04` checks it on every run (not yet run when this was written). The IP fallback is not built in: `DEV_AGENT_URL` and `DEV_GATEWAY_NAMES` let a user point agents at the gateway's IP by hand (README troubleshooting) |
| One gateway config | `deploy/gateway/Caddyfile` serves dev (`GATEWAY_TLS=internal`, `localhost`, `gateway`, `127.0.0.1` on 8443) and the single-VM compose deployment (acme / internal / files). There is no separate `dev/Caddyfile.dev`, so dev tests the production routing. `default_sni` is `GATEWAY_HOST`, so clients that send no SNI (IP URLs) get a certificate |
| Containers | `scripts/dev-up.sh` uses plain `docker` (spec 11 §2.5 steps) and copies files in with `docker cp`, so it works with any Docker host without bind mounts. Only the gateway is published, on `127.0.0.1:8443` |
| Web shell kubeconfig | kubectl v1.37 sends no bearer token to an `http://` server, so the web shell's kubeconfig must use an `https://` `HUB_INTERNAL_URL`. dev-up sets `https://gateway:8443`, compose `https://${GATEWAY_HOST}` (a network alias keeps it on the VM); the hub verifies it with `HUB_AGENT_CA_FILE` |
| Trusted proxies | `HUB_TRUSTED_PROXIES` is the subnet of the gateway's Docker network (`kind` in dev, a fixed subnet in compose) |
| Secrets | Generated in `.dev/` (mode 0600, gitignored): admin password, hub env file, kind kubeconfig, e2e logins. Scripts never print them; CI masks the admin password as well, and the log collector filters token and session patterns |
| e2e logins | The hub allows 5 login attempts per user and IP per minute. e2e reuses the admin token and session between runs and creates viewer and operator users with new names each run |
| CI | `.github/workflows/e2e.yaml` runs `make demo` (as dev-up, e2e, dev-down steps) on pushes to main, pull requests, nightly and by hand, with the other repos checked out at `main`. Component repos are covered by the nightly run instead of cross-repo triggers, which would need a token in each repo. Images are built and loaded locally, never pushed |
