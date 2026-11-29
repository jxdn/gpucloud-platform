# 11: Repository Structure (multi-repo)

**Audience:** the human and the implementing AI.
**Status:** decided 2026-11-27. The human asked for separate repos instead of one monorepo.
**Relationship:** this document **overrides the single-repo layout in doc 09 §4** and the repo-related parts of doc 09 tasks T01, T04, T19 and T23–T25. Everything else in docs 09 and 10 (behaviour, API, data model, task order) is unchanged. Doc 09 §4 is kept as the directory reference; §3 below maps each of its paths to a repo.

Product: **NUS-IT GPU Cloud** (renamed from "NGC" on 2026-11-27 to avoid confusion with NVIDIA NGC). Repos use the `gpucloud-` prefix. Code and binary names keep the doc 09 placeholders (`hub`, `agent`, `hubctl`, `mockllm`) until the human picks technical names. Don't use `ngc` for anything, because NVIDIA's NGC CLI already uses that name.

---

## 1. The repos

Six **public, open-source** repos on the human's GitHub account **`github.com/jxdn`** (decided 2026-11-27). License: **Apache-2.0** in every repo. Container images are public on `ghcr.io/jxdn/...`.

| Repo | What it is | Language | Produces | Depends on |
|---|---|---|---|---|
| **gpucloud-api** | The shared contract: JSON types, validation, IDs, version helper, and the **tunnel library** (both ends of WebSocket + yamux) | Go library | Go module `github.com/jxdn/gpucloud-api` (tags `v0.x.y`) | none |
| **gpucloud-hub** | Control plane: REST API, auth (doc 10), store, desired-state rendering, install manifest, proxies, web shell | Go | Image `ghcr.io/jxdn/gpucloud-hub` | gpucloud-api |
| **gpucloud-agent** | In-cluster agent, plus `mockllm` (the test inference server that also runs in clusters) | Go | Images `gpucloud-agent`, `gpucloud-mockllm` | gpucloud-api |
| **gpucloud-cli** | `hubctl` | Go | Binaries for macOS/Linux, amd64/arm64, on GitHub Releases | gpucloud-api |
| **gpucloud-portal** | Web UI | React + Vite + TS | Image `gpucloud-portal` (static files only) | gpucloud-api (generated TS types) |
| **gpucloud-platform** | How it all runs together: deployment (compose + gateway), dev environment, **e2e tests**, the **version pin file**, the specs (09, 10, 11) and shared ADRs | YAML, bash, Markdown | Platform releases = a tested set of component versions | all images + CLI |

```mermaid
flowchart LR
  API[gpucloud-api<br/>types, validation, tunnel lib]
  HUB[gpucloud-hub]
  AG[gpucloud-agent<br/>+ mockllm]
  CLI[gpucloud-cli]
  POR[gpucloud-portal]
  PLAT[gpucloud-platform<br/>deploy, e2e, specs, versions]
  API --> HUB
  API --> AG
  API --> CLI
  API -. tygo TS types .-> POR
  HUB --> PLAT
  AG --> PLAT
  CLI --> PLAT
  POR --> PLAT
```

**Why this split and not more:** each repo is something that ships on its own (a library, an image or a binary), plus one repo that wires them together and tests the whole. Splitting further (separate auth service, separate shell service, separate docs repo) would add release and versioning work without benefit for a two-person team.

**Specs in public repos.** Docs 09, 10 and 11 live in `gpucloud-platform/docs/specs/`. Internal planning notes are not published. No repo may contain scraped third-party content, third-party code (other than properly attributed open-source code) or third-party trademarks.

---

## 2. Key consequences of splitting

### 2.1 The tunnel moves into gpucloud-api
Hub and agent are now in different repos, but the tunnel must be tested end to end. So the **whole tunnel protocol lives in `gpucloud-api/tunnel`**:
- `tunnel.Serve(w, r, opts) (*Session, error)`: hub side (WebSocket accept → `yamux.Client`), plus `Session.Transport() http.RoundTripper`.
- `tunnel.Dial(ctx, url, headers, handler http.Handler, opts)`: agent side (WebSocket dial → `yamux.Server` → serves `handler` on the streams), with the reconnect loop and backoff.
- The tunnel tests from doc 09 T07 (connect, request through the session, SSE not buffered, upgrade/101 works, reconnect) run **inside gpucloud-api** with stub handlers.

Hub and agent each wire the library in. Hub tests use a **fake agent** (`tunnel.Dial` with a stub handler). Agent tests call its handler directly with `httptest`. The real hub + real agent combination is tested by the e2e suite in gpucloud-platform.

### 2.2 The portal is its own image, behind a gateway
The portal is **no longer embedded in the hub binary** (no `go:embed`, no `portal/dist` placeholder, no `spa.go` in the hub). Instead:
- `gpucloud-portal` builds a small static image: Caddy serving `/srv` with SPA fallback to `index.html`.
- `gpucloud-platform` runs a **gateway** (Caddy) in front of everything, on one origin:
  - `/api/*`, `/agent/*`, `/k8s/*`, `/ep/*`, `/healthz`, `/readyz` → `hub:8080` (with `flush_interval -1` and WebSocket support)
  - everything else → `portal:80`
  - The gateway terminates **HTTPS in every environment**, including local dev (§2.5).
- Because everything stays **same-origin**, the doc 10 session cookie and CSRF `Origin` check work unchanged. `HUB_PUBLIC_URL` is the gateway URL.
- The hub's unknown-path behaviour becomes: unknown `/api/v1/*` → JSON 404; anything else → plain 404 (the gateway never sends it there).

### 2.3 TypeScript types without a package registry
`gpucloud-portal` contains a file `GPUCLOUD_API_VERSION` (e.g. `v0.3.0`). `make gen` runs tygo against that module version (`go run` with the module downloaded via the public Go proxy) and writes `src/api/types.ts`, which is committed. CI regenerates and fails if the file is stale. No npm registry or publishing step is needed.

### 2.4 Public modules and images (open source)
- Go modules are fetched through the normal Go proxy. **No** `GOPRIVATE`, no read tokens, no pull secrets.
- GHCR packages start private even for public repos. After the first push, set each package (`gpucloud-hub`, `gpucloud-agent`, `gpucloud-mockllm`, `gpucloud-portal`) to **public** in GitHub's package settings, once. Connected clusters can then pull without credentials. Local dev still uses `kind load`, so no registry is needed.
- Because the code is public, **secrets must never reach a commit**. Enable GitHub secret scanning and push protection on every repo. Every repo `.gitignore`s `.dev/`, `*.pem`, `*.key`, `.env` and kubeconfigs.
- Open-source hygiene files in every repo (T01): `LICENSE` (Apache-2.0), `SECURITY.md` (how to report vulnerabilities privately, using GitHub private vulnerability reporting), `CONTRIBUTING.md` (short), and a README badge row (CI, license).

### 2.5 HTTPS everywhere, including local dev (decided 2026-11-27)

The human decided that **every environment uses HTTPS**, including local development. Plain HTTP is allowed only inside Go unit and integration tests. The hub process itself still speaks plain HTTP on its container port; **the gateway terminates TLS** in every environment.

#### Certificates per environment

| Environment | Hostname | Certificate | Who must trust a CA |
|---|---|---|---|
| **Local dev** (Mac + kind) | Browser and `hubctl`: `https://localhost:8443`. Agent in kind: `https://gateway:8443` (Docker network name) | Caddy **internal CA** (`tls internal`), one leaf certificate for `localhost`, `127.0.0.1` and `gateway` | Agent (via the install manifest), `hubctl` and e2e (`.dev/ca.pem`), browser (optional `make trust-ca`, or click through the warning) |
| **Staging, public IP**, ports 80 + 443 reachable from the internet | `https://<a-b-c-d>.sslip.io` (sslip.io resolves the name to the IP inside it, so no DNS record is needed) | **Let's Encrypt**, automatic in Caddy | Nobody: publicly trusted |
| **Staging, private / internal IP** | `https://<a-b-c-d>.sslip.io` (or the bare IP) | Caddy **internal CA** (Let's Encrypt can't reach a private IP) | Agent (via install manifest), `hubctl` (`--ca-file`), browsers (import the CA once) |
| **Production** | Real DNS name | Certificate from your organisation (files) or Let's Encrypt | Nobody, if publicly trusted; otherwise as above |

**sslip.io caveats.** Some corporate DNS resolvers block public names that resolve to private IPs (DNS-rebinding protection). Before relying on it, run `nslookup 10-0-0-5.sslip.io` (with your IP) from a cluster node and from a user laptop. If it fails, use the bare IP in the certificate instead. Let's Encrypt can also refuse issuance for heavily shared domains because of rate limits. If that happens, use the internal CA mode.

Local dev can't use sslip.io: `127-0-0-1.sslip.io` would point the agent pod at itself, and on macOS the host can't reach container IPs. So local dev uses `localhost` + `gateway` names with the internal CA.

#### Gateway (Caddy) modes, in gpucloud-platform

`GATEWAY_TLS` selects the mode in `deploy/gateway/Caddyfile`:
- `acme`: automatic Let's Encrypt for `GATEWAY_HOST` (needs public ports 80 and 443).
- `internal`: Caddy's local CA issues the certificate for `GATEWAY_HOST` (and any `GATEWAY_EXTRA_NAMES`). The root CA is exported to `./ca/ca.pem` and mounted into the hub.
- `files`: `tls /certs/cert.pem /certs/key.pem` (certificate from your organisation).

In all modes: listen on `GATEWAY_HTTPS_PORT` (443; 8443 locally), minimum TLS 1.2, and the routing from §2.2. Plain HTTP
on port 80 only redirects to HTTPS. Compose publishes it only for `acme` (Let's Encrypt needs it) or when asked
(`deploy/compose/compose.http.yaml`, `install.sh --http-port`), so the hub doesn't clash with something else on port 80.

**Single-VM install:** `deploy/install.sh` (guide: `docs/install.md`) writes `deploy/compose/.env` (host name, TLS mode,
ports, versions from `versions.env`), then runs `up.sh` and waits for `/readyz`. It proposes `<a-b-c-d>.sslip.io` for
the VM's IP, defaults to `internal`, never regenerates the admin password and is safe to re-run.
`--local-images` builds the images from the sibling checkouts (tag `local`) until releases are on GHCR.

#### Hub changes
- **Refuse to start** if `HUB_PUBLIC_URL`, `HUB_AGENT_URL` or `HUB_INTERNAL_URL` is not `https://`, unless `HUB_ALLOW_INSECURE_HTTP=true`. Only Go tests set it; compose and dev never do.
- New `HUB_AGENT_CA_FILE` (optional): PEM bundle that agents and clients need to trust the gateway. When set:
  - the install manifest Secret gets `HUB_CA_PEM` with its contents;
  - `GET /ca.pem` (public) serves it, and `GET /api/v1/system/ca` returns `{pem, sha256}`;
  - the portal's Add cluster dialog shows a **Download CA** button and the SHA-256 fingerprint.
- **Install command changes** (`CreateClusterResponse.installCommand`, doc 09 §5). `kubectl apply -f <url>` can't take a custom CA, so the command becomes a pipe:
  - Public CA: `curl -fsSL '<InstallURL>' | kubectl apply -f -`
  - Private CA: `curl -fsSL --cacert gpucloud-ca.pem '<InstallURL>' | kubectl apply -f -`. The dialog tells the user to download the CA first and check the fingerprint. Add `caRequired: bool` to `CreateClusterResponse`.
- The web shell's kubeconfig points kubectl at `HUB_INTERNAL_URL` (default: `HUB_PUBLIC_URL`), which **must be `https://`**: kubectl refuses to send a bearer token to a plain `http://` server, so a loopback `http://127.0.0.1:<port>` URL makes every shell command fail with 401. When `HUB_AGENT_CA_FILE` is set, its contents go into the kubeconfig as `certificate-authority-data`; verification is never skipped. The hub must be able to reach this URL from inside its own container, and the gateway's certificate must cover its host. With `dev-up.sh` the public URL is `https://localhost:8443`, which inside the hub container is the hub itself, so it sets `HUB_INTERNAL_URL=https://gateway:8443` (the leaf certificate already covers `gateway`). Compose keeps the default, the public URL: the gateway joins the compose network under the alias `GATEWAY_HOST` and listens on the same port inside and outside, so the public URL reaches it from the hub container with a certificate that matches (a Let's Encrypt certificate can't cover `gateway`). With a bare-IP host the hub goes to the VM's own IP.

#### Agent changes
- New optional env `HUB_CA_PEM` (from the install Secret). If set, append it to the system cert pool and use that pool for the WebSocket dial and the HTTP client (`tunnel.Dial` gets a `RootCAs` option). Minimum TLS 1.2. **Never** skip verification.
- **Refuse** `HUB_URL` without `https://` unless `AGENT_ALLOW_INSECURE_HTTP=true` (tests only).

#### hubctl changes
- Default `--hub` becomes `https://localhost:8443`.
- New `--ca-file` (env `HUB_CA_FILE`). `hubctl login --ca-file x.pem` saves the CA path in the config file, so later commands use it automatically.
- `hubctl kubeconfig` and `hubctl kubectl` write `certificate-authority-data` into the kubeconfig when a CA is configured, so plain `kubectl` also trusts the gateway.
- **No `--insecure` flag.** If the CA is wrong, the error message says to use `--ca-file`.

#### Dev environment changes (`scripts/dev-up.sh`)
1. Create the kind cluster.
2. Start the `gateway` container on network `kind` with `GATEWAY_TLS=internal`, `GATEWAY_HOST=localhost`, `GATEWAY_EXTRA_NAMES=gateway 127.0.0.1`, published on `127.0.0.1:8443`. Caddy data lives in volume `gateway-data`, so the dev CA stays the same across restarts.
3. Wait for the root CA, then `docker cp` it to `.dev/ca.pem`.
4. Start hub and portal with `HUB_PUBLIC_URL=https://localhost:8443`, `HUB_AGENT_URL=https://gateway:8443`, `HUB_INTERNAL_URL=https://gateway:8443` (the web shell, see Hub changes above) and `HUB_AGENT_CA_FILE` pointing at the mounted CA.
5. Optional `make trust-ca` adds `.dev/ca.pem` to the macOS keychain so browsers stop warning. It asks for the user's password, so the human runs it; scripts never do. Firefox uses its own certificate store.

#### e2e changes
- All `curl` calls use `--cacert .dev/ca.pem`; `hubctl login` uses `--ca-file .dev/ca.pem`.
- Install with `curl -fsSL --cacert .dev/ca.pem "$INSTALL_URL" | kubectl --context kind-dev-edge-1 apply -f -`.
- New checks: `http://localhost:8443` is refused or redirected (no plain HTTP); the install Secret's `HUB_URL` starts with `https://`; the cluster connects (proving the agent trusted the CA over `wss://`).

#### Hub reachable only through a SOCKS5 proxy

A common setup: the hub VM and the clusters sit on a private network, and people reach the hub from outside through an SSH SOCKS5 proxy (`ssh -D 1080 <jump-host>`). Rules:
- **Gateway mode `internal` with the bare IP:** `GATEWAY_HOST=<vm-ip>`, `HUB_PUBLIC_URL=https://<vm-ip>`, `HUB_AGENT_URL=https://<vm-ip>`. Using the IP avoids depending on internal DNS or sslip.io.
- **Use SOCKS (`ssh -D`), not port forwarding (`ssh -L`).** With `-L`, the browser sees `https://localhost:<port>`. That fails the certificate name check and the CSRF `Origin` check (doc 10 §6), because both expect `HUB_PUBLIC_URL`. SOCKS keeps the real address.
- **Browser:** send traffic for the VM's IP through `socks5://127.0.0.1:1080` (a separate browser profile, or a proxy extension). Import the gateway CA once.
- **hubctl:** honours `HTTPS_PROXY` / `ALL_PROXY` with a `socks5://` URL (Go's `http.ProxyFromEnvironment`), plus a `--proxy-url` flag that is saved by `hubctl login`.
- **kubectl through the hub:** `hubctl kubeconfig` writes `proxy-url: socks5://127.0.0.1:1080` into the cluster entry when a proxy is configured. kubectl supports this natively.
- **Agent:** needs no SOCKS. The cluster nodes reach the VM directly on the internal network. Firewall rule needed: TCP 443 from the cluster nodes to the VM. If a node has to go through an HTTP proxy, `HTTPS_PROXY` already works (doc 09 §9.8).

#### Task impact
- **T04:** the https check and `HUB_ALLOW_INSECURE_HTTP`, plus `HUB_AGENT_CA_FILE` config.
- **T05:** the new install command format, `caRequired`, the `HUB_CA_PEM` Secret key (golden test with and without CA), and `/ca.pem` + `/api/v1/system/ca`.
- **T07 (gpucloud-api tunnel tests):** use `httptest.NewTLSServer`. The dial succeeds with the test CA in `RootCAs`, fails without it, and `http://` URLs are refused unless the insecure test option is set.
- **T09:** `--ca-file`, CA saved by login, `certificate-authority-data` in kubeconfigs, SOCKS5 support (`--proxy-url`, `proxy-url` in kubeconfigs).
- **T20:** Download CA + fingerprint in the Add cluster dialog.
- **T24:** gateway with TLS in dev-up, `make trust-ca`, e2e changes above. `deploy/compose/` supports all three `GATEWAY_TLS` modes.

---

## 3. Where each doc 09 path goes

Paths are from doc 09 §4 (and doc 10 for auth). Within each repo keep the same sub-paths, with `internal/hub/...` → `internal/...` in gpucloud-hub and `internal/agent/...` → `internal/...` in gpucloud-agent.

| Doc 09 / 10 path | Repo | New path |
|---|---|---|
| `pkg/api/types.go`, `validate.go` | gpucloud-api | `api/types.go`, `api/validate.go` |
| `internal/ids`, `internal/version` | gpucloud-api | `ids/`, `version/` |
| `internal/hub/tunnel/*` + `internal/agent/tunnel/client.go` | gpucloud-api | `tunnel/` (server, client, transport, tests) |
| `test/integration/tunnel_test.go` | gpucloud-api | `tunnel/tunnel_test.go` |
| `cmd/hub/main.go` | gpucloud-hub | `cmd/hub/main.go` |
| `internal/hub/{config,server,store,proxy,desired,status,install,shell}` | gpucloud-hub | `internal/{config,server,store,proxy,desired,status,install,shell}` |
| `internal/hub/auth/**` (doc 10) | gpucloud-hub | `internal/auth/**` |
| `internal/hub/server/spa.go`, `portal/embed.go`, `portal/dist/` | (removed) | see §2.2 |
| `test/integration/api_test.go` | gpucloud-hub | `test/integration/` (uses a fake agent, §2.1) |
| `cmd/agent/main.go`, `internal/agent/{config,handler,sync,status}` | gpucloud-agent | `cmd/agent/`, `internal/{config,handler,sync,status}` |
| `cmd/mockllm/main.go` | gpucloud-agent | `cmd/mockllm/main.go` |
| `cmd/hubctl/main.go`, `internal/cli/*` | gpucloud-cli | `cmd/hubctl/main.go`, `internal/cli/*` |
| `portal/**` (minus `embed.go`, `dist/`) | gpucloud-portal | repo root |
| `deploy/docker/hub.Dockerfile` | gpucloud-hub | `Dockerfile` |
| `deploy/docker/agent.Dockerfile`, `mockllm.Dockerfile` | gpucloud-agent | `Dockerfile.agent`, `Dockerfile.mockllm` |
| (new) portal Dockerfile + `Caddyfile` | gpucloud-portal | `Dockerfile`, `Caddyfile` |
| `deploy/kind/dev-edge-1.yaml`, `scripts/*` (dev-up, dev-down, e2e, e2e-llamacpp) | gpucloud-platform | `dev/kind/dev-edge-1.yaml`, `scripts/` |
| `docs/adr/*` | gpucloud-platform | `docs/adr/` (shared ADRs). Repo-local ADRs only for repo-internal choices |
| docs 09, 10, 11 | gpucloud-platform | `docs/specs/` |

### 3.1 gpucloud-platform layout

```
gpucloud-platform/
├── AGENTS.md
├── README.md                 # quickstart, security notes (09 §1.3), real-cluster guide
├── Makefile                  # workspace, dev-up, dev-down, demo, release
├── versions.env              # HUB_VERSION=, AGENT_VERSION=, MOCKLLM_VERSION=, PORTAL_VERSION=, CLI_VERSION=
├── deploy/
│   ├── install.sh            # one-command single-VM install (docs/install.md)
│   ├── compose/compose.yaml  # gateway + hub + portal for a single VM
│   ├── compose/compose.http.yaml  # port 80 (acme, or when asked)
│   ├── compose/.env.example  # GATEWAY_HOST, GATEWAY_TLS, versions (install.sh writes .env)
│   ├── compose/up.sh         # admin password once, CA export, docker compose up
│   └── gateway/Caddyfile     # routing in §2.2; also used by dev-up (tls internal, §2.5)
├── dev/
│   └── kind/dev-edge-1.yaml
├── scripts/
│   ├── workspace.sh          # clone missing sibling repos, write ../go.work
│   ├── dev-up.sh, dev-down.sh
│   ├── e2e.sh                # doc 09 §11.4 + doc 10 AUTH-11
│   └── e2e-llamacpp.sh
├── docs/
│   ├── install.md            # install guide
│   ├── specs/09-mvp1-build-spec.md, 10-mvp1-auth-spec.md, 11-repo-structure.md
│   └── adr/0001-mvp1-decisions.md, 0002-pinned-versions.md, ...
└── .github/workflows/e2e.yaml
```

### 3.2 Every component repo has

`AGENTS.md`, `README.md`, `Makefile` (`lint`, `test`, `build`, `image` where relevant), `.gitignore`, `.github/workflows/ci.yaml` (lint + test on PR; build and push image or release on tag), `CHANGELOG.md`. Go repos also have `go.mod` and `.golangci.yaml`; gpucloud-portal has `package.json` and the `GPUCLOUD_API_VERSION` file.

---

## 4. Local development: one folder, one Go workspace

```
~/gpucloud/
├── go.work            # generated by gpucloud-platform/scripts/workspace.sh, NOT committed
├── gpucloud-api/
├── gpucloud-hub/
├── gpucloud-agent/
├── gpucloud-cli/
├── gpucloud-portal/
└── gpucloud-platform/
```

- `go.work` uses `./gpucloud-api ./gpucloud-hub ./gpucloud-agent ./gpucloud-cli`, so a change in gpucloud-api is picked up by the others immediately, with no tagging while developing.
- `make dev-up LOCAL=1` (in gpucloud-platform) builds images from the sibling folders and `kind load`s them. Without `LOCAL=1` it uses the tags in `versions.env`.
- Dev topology: gateway on `https://localhost:8443` (internal CA, §2.5) → hub and portal containers. All of these and the kind node share the Docker network `kind`. The agent reaches the gateway at `https://gateway:8443` (`HUB_AGENT_URL`); browsers and `hubctl` use `HUB_PUBLIC_URL=https://localhost:8443`.
- Portal dev: `npm run dev` in gpucloud-portal, with the Vite proxy pointing at the gateway or the hub.

---

## 5. Versions, releases and compatibility

- **Component repos** tag semver `v0.x.y`. A tag triggers CI to push the image (or CLI binaries) with that tag. Never use `latest`.
- **gpucloud-api changes go first.** If hub, agent or CLI needs a contract change: change and push gpucloud-api, then `go get github.com/jxdn/gpucloud-api@<commit or tag>` in the consumers. Commit pseudo-versions are fine between releases; a platform release requires tagged versions everywhere.
- **Protocol compatibility rule (MVP-1):** hub and agent must use the **same gpucloud-api minor version**. The agent sends `X-Hub-Agent-Version`; the hub logs a warning and emits a `cluster.version_skew` event on mismatch, but still connects. Breaking changes bump gpucloud-api's minor version.
- **A platform release** = a commit in gpucloud-platform that changes `versions.env`, passes e2e, and gets a tag (`platform-v0.x.y`). That set of versions is what you deploy. The hub's `HUB_AGENT_IMAGE` and `HUB_MOCK_IMAGE` come from the same `versions.env`, so the agent version installed on clusters always matches the hub release.

---

## 6. CI per repo

| Repo | On PR | On tag |
|---|---|---|
| gpucloud-api | lint, unit tests, tunnel tests | Go module tag only |
| gpucloud-hub | lint, unit + integration tests (fake agent), auth matrix test | push `gpucloud-hub:<tag>` (amd64 + arm64) |
| gpucloud-agent | lint, unit tests | push `gpucloud-agent:<tag>`, `gpucloud-mockllm:<tag>` |
| gpucloud-cli | lint, unit tests | GitHub Release with 4 binaries + checksums |
| gpucloud-portal | typecheck, lint, build, types-stale check | push `gpucloud-portal:<tag>` |
| gpucloud-platform | **e2e on kind** using `versions.env` (`make demo`) | tag the platform release |

Optional later: component repos trigger the platform e2e on their PRs with `LOCAL`-style builds through `repository_dispatch`. In MVP-1, run `make demo LOCAL=1` locally before tagging.

---

## 7. How the doc 09 tasks change

Commits now land per repo. Keep the task ID prefix in every repo's commit message (`T07: tunnel library` in gpucloud-api, `T07: wire tunnel into hub` in gpucloud-hub). A task is done when all its repos' acceptance checks pass.

| Task | Repos | Change from doc 09 |
|---|---|---|
| **T01** | all six | Detailed in §7.1 |
| T02 | gpucloud-api | Types, validation and IDs in gpucloud-api |
| T03 | gpucloud-hub | unchanged |
| **T04** | gpucloud-hub | Drop `spa.go`, `portal/embed.go` and the placeholder. Unknown non-API paths return 404 |
| T05, AUTH-01..05 | gpucloud-hub | unchanged |
| T06 | gpucloud-agent, gpucloud-hub | Agent skeleton in gpucloud-agent; status endpoint in gpucloud-hub. The integration test uses the agent's reporter against an httptest hub handler |
| **T07** | gpucloud-api, gpucloud-hub, gpucloud-agent | Tunnel library and its tests in gpucloud-api (§2.1); thin wiring in hub and agent |
| T08, AUTH-06 | gpucloud-hub, gpucloud-agent | Hub side tested with a fake agent asserting the identity headers; agent side tested with a fake apiserver asserting `Impersonate-*` |
| T09 | gpucloud-cli | unchanged |
| T10 | gpucloud-agent | mockllm lives in gpucloud-agent |
| T11–T13, T15, T16 | gpucloud-hub | unchanged (T15's pure `compute.go` lives in gpucloud-agent; ingest in gpucloud-hub) |
| T14 | gpucloud-agent | unchanged |
| T17 | gpucloud-cli | unchanged |
| T18 | gpucloud-hub | unchanged |
| **T19** | gpucloud-portal | Scaffold the portal repo with its own Dockerfile + Caddyfile (static, SPA fallback) and the `GPUCLOUD_API_VERSION` tygo flow (§2.3). Accept: `npm run build` works; the image serves the app; behind the dev gateway the app reaches `/api` |
| T20–T22, AUTH-10 | gpucloud-portal | unchanged |
| **T23** | gpucloud-hub, gpucloud-agent, gpucloud-portal | Each repo builds its own image(s) |
| **T24**, AUTH-11 | gpucloud-platform | `dev-up.sh` / `dev-down.sh` / `e2e.sh` with the gateway and `LOCAL=1` (§4). `deploy/compose/` for a single VM |
| **T25** | all | Per-repo CI from §6 and the platform e2e job. README in gpucloud-platform holds the quickstart and the production guide (VM + compose + domain → HTTPS via the gateway) |

### 7.1 T01 in detail (repo bootstrap)

**Goal:** six empty but working repos, public on `github.com/jxdn`, with CI green, a Go workspace on the laptop, and no feature code yet. Everything after T01 builds on this.

**Prerequisites (human):** `brew install kind golangci-lint`; `gh` logged in as `jxdn` (already true); approve creating the six **public** repos.

**Steps (implementing AI):**

1. **Local folder:** `~/gpucloud/` with the six repo folders, each `git init -b main`.
2. **Files in every repo:**
   - `LICENSE` (Apache-2.0, copyright "The GPU Cloud Authors")
   - `README.md`: name, one-line purpose, status banner *"Pre-alpha: under construction, not for production"*, link to gpucloud-platform
   - `AGENTS.md`: doc 09 §13 rules + doc 11 §8 lines
   - `SECURITY.md`, `CONTRIBUTING.md`, `CHANGELOG.md`, `.editorconfig`
   - `.gitignore`, which must cover `.dev/`, `bin/`, `dist/`, `node_modules/`, `*.pem`, `*.key`, `.env`, `kubeconfig*`
3. **Go repos** (`gpucloud-api`, `-hub`, `-agent`, `-cli`):
   - `go.mod` with `module github.com/jxdn/gpucloud-<name>`, `go 1.25`, pinned `toolchain`.
   - Smallest real code that proves the wiring:
     - **api:** `version/version.go` (`Version`, `Commit`, set by `-ldflags`) + test.
     - **hub:** `cmd/hub/main.go` that prints the version using `gpucloud-api/version`. This proves the cross-repo dependency works.
     - **agent:** `cmd/agent/main.go` and `cmd/mockllm/main.go`, both with `--version`.
     - **cli:** `cmd/hubctl/main.go` with a cobra root and a `version` command.
   - `Makefile` (`lint`, `test`, `build` into `./bin` with version ldflags), `.golangci.yaml`.
   - `.github/workflows/ci.yaml`: checkout → setup-go (`go-version-file: go.mod`) → golangci-lint (pinned action version) → `go test -race ./...` → `make build`.
4. **gpucloud-portal:**
   - Minimal Vite + React + TypeScript app (one page reading *"NUS-IT GPU Cloud"*), with Node and package versions pinned.
   - Scripts `typecheck`, `lint`, `build`.
   - `GPUCLOUD_API_VERSION` file.
   - CI: `npm ci` → typecheck → lint → build.
   - Tailwind, shadcn and the real pages come in T19.
5. **gpucloud-platform:**
   - `README.md` (project overview, roadmap = the doc 09 milestones, the doc 09 §1.3 security notes).
   - `versions.env` (all `dev` for now).
   - `scripts/workspace.sh`: clones any missing sibling repo from `https://github.com/jxdn/<repo>` into the parent folder, then writes `../go.work` with `go work init` + `go work use` for the four Go repos. Plus a `Makefile` with a `workspace` target.
   - `docs/specs/`: docs 09, 10 and 11, **cleaned** (§1: no internal-notes references).
   - `docs/adr/0001-mvp1-decisions.md`: the doc 09 §2.3 table plus the decisions from docs 10 and 11 (static admin first, six repos, HTTPS everywhere, open source).
   - `docs/adr/0002-pinned-versions.md`: Go, Node, kind, kubectl, golangci-lint, actions.
   - CI: `shellcheck` on `scripts/`.
6. **Publish (only after the human approved):**
   - For each repo: `gh repo create jxdn/<repo> --public --description "<one line>" --source . --push`.
   - Then enable secret scanning + push protection and private vulnerability reporting (`gh api` calls), and set the repo topics (`kubernetes`, `gpu`, `inference`, `llm`, `platform`).
7. **Wire the versions:**
   - Tag `gpucloud-api` `v0.0.1` and push the tag.
   - In hub, agent and cli: `go get github.com/jxdn/gpucloud-api@v0.0.1`, so their CI builds without the local workspace. Push.
   - Locally, `go.work` keeps using the folders.
8. **Commit message** in every repo: `T01: repo bootstrap`.

**Accept (all must pass):**
- [ ] CI is green on `main` in all six repos.
- [ ] `make lint test build` passes locally in each Go repo; `npm run typecheck lint build` passes in the portal.
- [ ] From an empty folder, `git clone .../gpucloud-platform && make -C gpucloud-platform workspace` produces the full `~/gpucloud` layout with a working `go.work`.
- [ ] `./bin/hub --version`, `./bin/agent --version`, `./bin/hubctl version` print the version from `gpucloud-api`.
- [ ] Secret scanning, push protection and private vulnerability reporting are on for all six.
- [ ] No third-party research material in any repo (checked before publishing).

**Not in T01:** any API, database, auth, tunnel or UI code. Those start in T02.

---

## 8. AGENTS.md per repo

Every repo's `AGENTS.md` starts with the shared rules from doc 09 §13 (as amended by doc 10), then adds:

```markdown
- This repo is <name>: <one line from doc 11 §1>.
- Specs live in gpucloud-platform/docs/specs/. Read doc 11 §3 for which parts of docs 09/10 apply here.
- Contract changes (types, validation, tunnel) go to gpucloud-api first. Never copy types between repos.
- Local dev uses the ~/gpucloud/go.work workspace. Don't add `replace` directives to go.mod.
- Use the task ID prefix in commit messages, even when one task spans several repos.
```

---

## 9. Open decisions for the human

1. ~~GitHub org~~: decided, `github.com/jxdn`, public, Apache-2.0.
2. ~~Image visibility~~: decided, public.
3. **Technical code name** for binaries and env vars (currently `hub`, `hubctl`, `HUB_*`). Anything except `ngc`.
