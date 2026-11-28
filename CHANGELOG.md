# Changelog

## Unreleased

- T24, AUTH-11: local dev environment and e2e. `make dev-up` / `make dev-down` (`scripts/dev-up.sh`, `scripts/dev-down.sh`): kind cluster `edge-1` (`dev/kind/edge-1.yaml`, pinned node image), Caddy gateway with its internal CA on `https://localhost:8443` (`deploy/gateway/Caddyfile`, modes acme / internal / files; CA exported to `.dev/ca.pem`), hub and portal containers from the T23 images on Docker network `kind`; secrets in `.dev/` (mode 0600). `make e2e` (`scripts/e2e.sh`): spec 09 §11.4 plus the doc 11 §2.5 HTTPS checks and the doc 10 AUTH-11 role checks (viewer, operator, `/k8s` and `/ep` auth, token-name clash, web shell refusals). `make e2e-llamacpp` (llama.cpp on CPU, not in CI). `make demo` = dev-up, e2e, dev-down. `make trust-ca` (run it yourself: it asks for your password). `deploy/compose/` for a single VM (`up.sh`, `.env.example`). Kind node and gateway images pinned in `versions.env` and ADR 0002. CI lint runs `make lint`.
- T01: repo bootstrap.
