# Changelog

## Unreleased

- P2-8: `scripts/e2e-pods.sh` step 7d, `hubctl pod cp` up and back with `diff -r`, modes kept,
  bob refused.

- P2-3, SSH into pods (spec 13 §10.4): `versions.env` `PODTOOLS_VERSION`; dev-up builds
  `gpucloud-podtools:dev` (`make image-load-podtools` in gpucloud-hub; at a `BUILD_REF` without
  `Dockerfile.podtools`, pods get no SSH), loads it into kind and sets `HUB_POD_TOOLS_IMAGE` on
  the hub. compose passes `HUB_POD_TOOLS_IMAGE` (empty = off; `.env.example` and install.md
  say how). ADR 0002 pins alpine 3.23.8 (build stage) and the dropbear 2026.94 source.
  `e2e-pods.sh` steps 7c (`hubctl pod ssh` as root with a new key, host key recorded under
  `hubctl-<podId>` and checked again, key added once, bob refused, `ssh-config`) and 15b (after
  a restart: same host key, key added again).
- P2-2b, browser links to pods (spec 13 §10.2): the gateway gets a second site,
  `<host>:8444` (`GATEWAY_PODS_PORT`), with the same certificate, proxied to the hub's pods
  listener (`HUB_PODS_UPSTREAM`, default `hub:8082`; ticket and token query values redacted
  in the access log). Compose and `dev-up.sh` publish 8444 and set `HUB_PODS_LISTEN_ADDR=:8082`
  and `HUB_PODS_PUBLIC_URL`. `docs/install.md`: 8444 must be reachable like 443. e2e-pods step
  7b: a link through the ticket and cookie jar, then 404 for a used ticket, no cookie, a forged
  cookie, bob's link request, `/p/` on the main origin and `/api` on the pods origin.

- L6 (spec 12): the LiteLLM add-on in `make dev-up` (on by default; `DEV_LITELLM=0` runs MVP-1 mode) and `make dev-down`; the e2e token metering checks (spec 12 §7.1) in `scripts/e2e.sh` and `scripts/e2e-llamacpp.sh`, skipped while the hub has no system status or the add-on is off; the CI e2e job runs with the add-on on, then off. The dev and e2e kind cluster is now `dev-edge-1` (`dev/kind/dev-edge-1.yaml`, context `kind-dev-edge-1`), so it never clashes with a cluster `edge-1` of a real install on the same machine.
- T25: CI e2e job (`.github/workflows/e2e.yaml`): on pushes to main, pull requests, nightly and manual runs; checks out hub, agent, cli and portal at main next to this repo, installs pinned kind and kubectl (checksums verified), runs dev-up, e2e and dev-down, and on failure uploads redacted gateway, hub, portal and agent logs (`scripts/collect-logs.sh`) as the `e2e-logs` artifact. Nothing is pushed. README rewritten: quickstart, connecting a real cluster (VM with compose, or a laptop tunnel via `DEV_AGENT_URL`), security notes, troubleshooting. e2e reuses the admin login and uses fresh viewer and operator names each run, so back-to-back runs stay under the login rate limit. Compose and dev-up set `HUB_INTERNAL_URL` to the gateway over https. ADR 0003 (dev environment); CI pins in ADR 0002.
- T24, AUTH-11: local dev environment and e2e. `make dev-up` / `make dev-down` (`scripts/dev-up.sh`, `scripts/dev-down.sh`): kind cluster `edge-1` (`dev/kind/edge-1.yaml`, pinned node image), Caddy gateway with its internal CA on `https://localhost:8443` (`deploy/gateway/Caddyfile`, modes acme / internal / files; CA exported to `.dev/ca.pem`), hub and portal containers from the T23 images on Docker network `kind`; secrets in `.dev/` (mode 0600). `make e2e` (`scripts/e2e.sh`): spec 09 §11.4 plus the doc 11 §2.5 HTTPS checks and the doc 10 AUTH-11 role checks (viewer, operator, `/k8s` and `/ep` auth, token-name clash, web shell refusals). `make e2e-llamacpp` (llama.cpp on CPU, not in CI). `make demo` = dev-up, e2e, dev-down. `make trust-ca` (run it yourself: it asks for your password). `deploy/compose/` for a single VM (`up.sh`, `.env.example`). Kind node and gateway images pinned in `versions.env` and ADR 0002. CI lint runs `make lint`.
- T01: repo bootstrap.
