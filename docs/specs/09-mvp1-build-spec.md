# 09: MVP-1 Build Spec (for an implementing AI)

**Audience:** an AI coding agent (or a developer) building the first MVP from scratch.
**Status:** ready to implement. Nothing here has been built yet.
**Relationship to other docs:** a longer-term Phase 1 plan exists in internal planning notes (not published). This document is a **smaller, concrete first slice** and is self-contained. Deliberate deviations from that plan are listed in §2.3.
**Auth amendment:** `10-mvp1-auth-spec.md` adds authentication (local users + an AD/LDAP provider framework), roles, API tokens and impersonation-based kubectl to MVP-1. **Read doc 10 alongside this one. Where they conflict, doc 10 wins.** Sections changed by doc 10 are marked **[AUTH]** below.
**Repo amendment:** `11-repo-structure.md` splits the code into six repos (`gpucloud-api`, `gpucloud-hub`, `gpucloud-agent`, `gpucloud-cli`, `gpucloud-portal`, `gpucloud-platform`). It overrides the single-repo layout in §4, removes the embedded portal (a gateway serves it), and adjusts T01, T04, T19 and T23–T25. Sections affected are marked **[REPOS]**. Doc 11 §2.5 also makes **HTTPS mandatory in every environment, including local dev**; sections affected are marked **[TLS]**.

---

## 0. Instructions for the implementing agent

Read this whole section before writing code.

1. **Work strictly in task order (§12).** Each task has acceptance checks. Don't start a task until the previous one's checks pass.
2. **Don't add features that aren't in this spec.** In particular: no TLS termination inside the hub process (the gateway does it, doc 11 §2.5), no Helm, no multi-tenancy, no metering, and no auth beyond doc 10 (no OIDC/SAML/MFA/SCIM). Those are deliberately out of scope (§1.2).
3. **Don't add dependencies outside §3** without writing a short ADR in `docs/adr/` explaining why.
4. **Pin versions at implementation time.** Where this spec says `<PIN>`, look up the current stable release, pin it exactly, and record it in `docs/adr/0002-pinned-versions.md`. Never use `latest` tags in manifests or Dockerfiles.
5. **Verify third-party CLI flags** (vLLM, llama.cpp) against the pinned image's `--help` output before relying on them. Record the verified flags in the same ADR. If a flag in this spec doesn't exist, use the documented equivalent and note it.
6. **Each task ends with:** code, tests, `make test` passing, and one commit. Commit message format: `T07: agent tunnel client`.
7. **When something in this spec is ambiguous or seems wrong, stop and ask the human** rather than guessing on anything that changes behaviour, the API surface or the data model. Small internal choices (helper names, file splits) are yours.
8. **Keep it boring.** Standard library first, small files, explicit code, no clever generics or frameworks. The human maintaining this does not write Go daily.
9. Create `AGENTS.md` at the repo root in T01 (content in §13) so later sessions inherit these rules.
10. **Auth tasks AUTH-01..AUTH-11 from doc 10 §17 are interleaved into the task order** (see §12).

---

## 1. Scope

### 1.1 What MVP-1 must do

| # | Capability | User-visible result |
|---|---|---|
| F1 | **Auth [AUTH]** | Users sign in with a local account or their **Active Directory / LDAP** account. Roles admin / operator / viewer control what they can do. API tokens for the CLI, kubectl and OpenAI clients. Pluggable provider framework so OIDC/SAML can be added later. Details: doc 10 |
| F2 | **Connect a Kubernetes cluster** | In the portal: "Add cluster" shows a one-line `kubectl apply` command. Run it on any cluster with outbound access to the hub, and the cluster appears as **Connected** with K8s version, node count and GPU count |
| F3 | **Deploy inference** | In the portal or CLI: choose a cluster, runtime (vLLM on GPU, llama.cpp on CPU), model, GPUs and replicas, then click Deploy. Status moves Pending → Deploying → Ready (or Failed with a reason) |
| F4 | **Expose inference** | Each endpoint gets a stable **OpenAI-compatible URL on the hub**: `http://<hub>/ep/<endpoint-id>/v1`. Works even though the cluster has no ingress, no load balancer and no inbound access. Streaming (SSE) works. The portal has a "Try it" chat box and a copyable `curl` example |
| F5 | **kubectl in the portal** | A web terminal tab per cluster. The user types `kubectl ...` commands (including `logs -f` and `exec -it`) against that cluster |
| F6 | **kubectl from the CLI** | `hubctl kubectl <cluster> -- get pods -A` and `hubctl kubeconfig <cluster>` let a local kubectl reach any connected cluster through the hub |

### 1.2 Out of scope for MVP-1

OIDC / SAML / MFA / SCIM, per-cluster or per-project permissions (MVP-1 has local + LDAP users with global roles, doc 10) · TLS inside the hub process (**[TLS]** the gateway terminates HTTPS in every environment, including local dev; doc 11 §2.5) · multiple hub replicas / HA · Helm charts as a deploy mechanism · autoscaling, scale-to-zero · persistent model cache (models re-download on pod restart) · ingress / LoadBalancer exposure on the cluster · token metering, billing, quotas · GPU sharing (MIG / time-slicing) · cluster provisioning (we only connect existing clusters) · a full audit pipeline (the event feed records actor + IP, doc 10 §14) · Postgres.

### 1.3 Security notes (must appear in README) [AUTH]

> - On first start the hub creates a local `admin` user. Its password is `HUB_BOOTSTRAP_ADMIN_PASSWORD`, or a generated one printed once in the hub log. You must change it on first login.
> - **HTTPS everywhere, including local dev [TLS].** The gateway terminates TLS: Let's Encrypt, a certificate from your organisation, or its own internal CA (doc 11 §2.5). The hub refuses to start with `http://` URLs. With a private CA, download it from `/ca.pem` and check the fingerprint shown in the portal. Use `ldaps://` (or StartTLS) for AD/LDAP.
> - The web terminal is admin-only: it runs restricted bash on the hub host, which is not a sandbox.
> - kubectl through the hub runs as the signed-in user via Kubernetes impersonation (admin → cluster-admin, operator → edit, viewer → view). The agent itself no longer has cluster-admin.

### 1.4 Definition of done

`make demo` (§11.3) runs green on a fresh machine with Docker installed. It creates a kind cluster, starts the hub, logs in as the bootstrap admin, checks role enforcement, connects the cluster, deploys a mock inference endpoint, calls it through the hub (both normal and streaming), runs `kubectl` through the hub, and tears everything down.

---

## 2. Architecture

### 2.1 Components

| Component | Binary | Runs where | Job |
|---|---|---|---|
| **hub** | `cmd/hub` | One container or process | REST API, serves the portal, holds agent tunnels, proxies kubectl and inference traffic, hosts the web shell, stores state in SQLite |
| **agent** | `cmd/agent` | One Deployment per connected cluster, namespace `hub-system` | Dials out to the hub, serves tunnelled requests (kube API + in-cluster services), applies desired state, reports status |
| **hubctl** | `cmd/hubctl` | User's laptop | CLI over the hub REST API, plus kubectl helper |
| **portal** | `portal/` (React) | **[REPOS]** Separate static image (`gpucloud-portal`) served by the gateway on the same origin (doc 11 §2.2) | Web UI |
| **mockllm** | `cmd/mockllm` | Test image only | Tiny OpenAI-compatible fake model server for fast, offline e2e tests |

### 2.2 Data paths

```mermaid
flowchart LR
  subgraph User
    B[Browser: portal]
    C[hubctl / kubectl]
    APP[Any OpenAI client]
  end
  subgraph Hub["hub (single process)"]
    API["/api/v1/* REST"]
    SPA["/ portal (via gateway)"]
    K8SP["/k8s/{clusterId}/* kube proxy"]
    EPP["/ep/{endpointId}/* inference proxy"]
    SH["/api/v1/clusters/{id}/shell (WebSocket → PTY running rbash + kubectl)"]
    AG["/agent/v1/* agent endpoints"]
    REG[Tunnel registry<br/>clusterId → yamux session]
    DB[(SQLite)]
  end
  subgraph Cluster["Connected cluster"]
    A[agent]
    KAPI[kube-apiserver]
    SVC[Service inf-name:8000<br/>→ vLLM / llama.cpp pods]
  end
  B --> SPA & API & SH
  C --> API & K8SP
  APP --> EPP
  SH -->|kubectl with KUBECONFIG → HUB_INTERNAL_URL (https)| K8SP
  K8SP --> REG
  EPP --> REG
  API --> DB
  AG --> DB
  A -- "1. WebSocket (outbound) carrying yamux" --> AG
  A -- "2. HTTP long-poll: desired state" --> AG
  A -- "3. HTTP POST: status every 15 s" --> AG
  REG -. "hub opens yamux streams = HTTP requests to agent" .-> A
  A --> KAPI
  A --> SVC
```

**The key trick: one tunnel carries everything.** The agent opens a single outbound WebSocket to the hub and runs a **yamux** session over it. The hub is the yamux *client*: whenever it needs to reach the cluster, it opens a new yamux stream, which behaves like a TCP connection to an **HTTP server running inside the agent**. The hub uses a normal `http.Transport` whose `DialContext` opens a yamux stream, and `httputil.ReverseProxy` does the rest. Streaming, SSE and HTTP upgrades (`kubectl exec`, `port-forward`, WebSockets) all work through it with no custom framing.

Inside the agent, the HTTP server routes:
- `/k8s/*` → kube-apiserver, using the agent's ServiceAccount credentials (upgrade-aware proxy, same technique as `kubectl proxy`).
- `/svc/{namespace}/{service}/{port}/*` → `http://{service}.{namespace}.svc:{port}/*` (only namespace `hub-workloads` is allowed).

**Control traffic is plain HTTP from agent to hub** (no gRPC in MVP-1):
- `GET /agent/v1/desired?revision=N`: long-poll for desired state (the full list of K8s objects the cluster should run).
- `POST /agent/v1/status`: cluster facts plus the status of each endpoint.

### 2.3 Decisions and deviations from the Phase 1 plan

| ID | Decision | Why (and what the Phase 1 plan said) |
|---|---|---|
| M1 | **User auth per doc 10 [AUTH]**: local users + AD/LDAP providers, server-side sessions, API tokens, global roles | Human's requirement. The Phase 1 plan had local users + API keys; doc 10 adds the LDAP provider framework |
| M2 | **Agent auth = per-cluster bearer token** (random 32 bytes, stored as SHA-256) | Stops random clusters connecting. Cheap. The Phase 1 plan's short-lived mTLS certs come later |
| M3 | **HTTP + WebSocket + yamux instead of gRPC** | Fewer moving parts, no codegen, and `ReverseProxy` gives upgrades/streaming for free. The Phase 1 plan used gRPC streams |
| M4 | **SQLite (pure-Go driver) instead of Postgres** | Single binary, zero infra. All SQL lives behind a `store` package so Postgres can replace it later |
| M5 | **Hub renders plain Deployment + Service objects; agent applies with server-side apply** | No Helm SDK. Full-state desired list plus label-based pruning, same idea as the Phase 1 plan's bundles |
| M6 | **Inference exposed via hub proxy only** | Works on any cluster (kind, private EKS) with zero cluster networking. Cluster-native ingress comes later |
| M7 | **Web terminal = PTY on the hub running restricted bash with only kubectl on PATH**, `KUBECONFIG` pointing at the hub's own `/k8s/{id}` proxy through `HUB_INTERNAL_URL` (https, doc 11 §2.5) | Simplest way to support interactive `kubectl exec -it` in a browser. **Not a security boundary**, so it is **admin-only** (doc 10 §9.4). Replace with per-session sandbox pods later |
| M8 | **kubectl via Kubernetes impersonation [AUTH]**. The agent ServiceAccount can only impersonate the three hub groups plus manage `hub-workloads` | Cluster RBAC enforces each user's role and audit logs show real users (doc 10 §9) |
| M9 | **Go for all backend code, React + Vite + TypeScript for portal** | As agreed in the Phase 1 plan |

### 2.4 Naming and placeholders

- **Product display name (decided 2026-11-27): "NUS-IT GPU Cloud".** (Not "NGC", which is NVIDIA's product name.) Use it in the portal title, login page, README and CLI help text.
- Code name stays the placeholder **hub** until the human picks a technical name. Binaries `hub`, `agent`, `hubctl`, `mockllm`. **Don't use `ngc` as any binary name**: NVIDIA's NGC CLI is already called `ngc`, and GPU users often have it installed.
- **[REPOS]** Go module paths: `github.com/jxdn/gpucloud-api`, `gpucloud-hub`, `gpucloud-agent`, `gpucloud-cli` (doc 11 §1). Public, open source, Apache-2.0.
- Label/annotation prefix: `hub.local/`.
- Namespaces in connected clusters: `hub-system` (agent), `hub-workloads` (inference).

---

## 3. Technology & dependencies (allowed list)

| Area | Choice | Notes |
|---|---|---|
| Go | ≥ 1.24, pin latest stable | **[REPOS]** One module per Go repo; local `go.work` workspace (doc 11 §4) |
| HTTP router | `github.com/go-chi/chi/v5` | |
| WebSocket | `github.com/coder/websocket` | Use `websocket.NetConn` to turn a WS into a `net.Conn` for yamux |
| Multiplexing | `github.com/hashicorp/yamux` | |
| SQLite | `modernc.org/sqlite` (driver name `sqlite`) with `database/sql` | Pure Go, no CGO. Hand-written SQL, no ORM |
| Logging | `log/slog` (JSON handler in containers, text locally) | |
| CLI | `github.com/spf13/cobra` | |
| Kubernetes (agent + hub rendering) | `k8s.io/client-go`, `k8s.io/api`, `k8s.io/apimachinery` (same minor version for all three) | Hub uses `k8s.io/api` types only to *render* objects |
| Upgrade-aware kube proxy | `k8s.io/apimachinery/pkg/util/proxy` | Model on kubectl's `pkg/proxy/proxy_server.go` (`NewProxyHandler`, `makeUpgradeTransport`). Apache-2.0, keep the attribution comment |
| YAML | `sigs.k8s.io/yaml` | |
| PTY | `github.com/creack/pty` | Hub web shell |
| IDs | `crypto/rand` + base32 lowercase | No library |
| Auth [AUTH] | `golang.org/x/crypto/argon2`, `github.com/go-ldap/ldap/v3`, `golang.org/x/time/rate`, `golang.org/x/term` | Doc 10 §0.1 |
| TS type generation | `github.com/gzuidhof/tygo` (dev tool) | Generates `portal/src/api/types.ts` from `pkg/api` |
| Tests | `testing`, `net/http/httptest`, `github.com/stretchr/testify/require` | |
| Lint | `golangci-lint` (default linters + `gofmt`, `govet`, `errcheck`, `staticcheck`) | |
| Portal | Node ≥ 20, **Vite + React + TypeScript**, **Tailwind + shadcn/ui**, **TanStack Query**, **react-router**, **@xterm/xterm + @xterm/addon-fit**, **react-hook-form + zod** | No Redux, no MUI |
| Container images | hub: `debian:bookworm-slim` (needs bash + kubectl). agent and mockllm: `gcr.io/distroless/static-debian12:nonroot` | Multi-arch amd64 + arm64 via `docker buildx` |
| Dev cluster | `kind` (pin version) | |

Inference runtime images (pin at implementation time):

| Runtime ID | Image | Use |
|---|---|---|
| `vllm` | `vllm/vllm-openai:<PIN>` | Real GPU inference |
| `llamacpp` | `ghcr.io/ggml-org/llama.cpp:server` at a pinned tag | CPU inference with small GGUF models; the manual "real model" demo on a laptop |
| `mock` | `hub-mockllm:<version>` (built from this repo) | Only when `HUB_ENABLE_MOCK_RUNTIME=true`. Used by `make demo` and CI |

---

## 4. Repository layout

> **[REPOS] Superseded by doc 11.** The tree below is kept as the directory reference. Doc 11 §3 maps every path to one of the six repos; `portal/embed.go`, `portal/dist/` and `server/spa.go` are dropped.

Original single-repo structure (files may be split further if they grow past about 300 lines):

```
/
├── AGENTS.md                         # rules for AI agents (§13)
├── README.md                         # quickstart + security warning
├── Makefile
├── go.mod / go.sum
├── tygo.yaml
├── cmd/
│   ├── hub/main.go
│   ├── agent/main.go
│   ├── hubctl/main.go
│   └── mockllm/main.go
├── pkg/
│   └── api/                          # shared JSON types (hub, agent, hubctl, portal via tygo)
│       ├── types.go
│       └── validate.go               # request validation shared by hub + hubctl
├── internal/
│   ├── version/version.go            # Version, Commit (set via -ldflags)
│   ├── ids/ids.go                    # NewClusterID(), NewEndpointID(), NewToken(), HashToken()
│   ├── hub/
│   │   ├── config/config.go          # env → Config struct, defaults, validation
│   │   ├── server/
│   │   │   ├── server.go             # chi router, middleware, http.Server
│   │   │   ├── respond.go            # JSON helpers, APIError
│   │   │   ├── clusters.go           # /api/v1/clusters handlers
│   │   │   ├── inference.go          # /api/v1/inference handlers
│   │   │   ├── runtimes.go           # /api/v1/runtimes
│   │   │   ├── events.go             # /api/v1/events
│   │   │   ├── agentapi.go           # /agent/v1/{tunnel,desired,status}
│   │   │   └── spa.go                # embedded portal + SPA fallback
│   │   ├── store/
│   │   │   ├── store.go              # Open(), migrations runner, tx helper
│   │   │   ├── migrations/0001_init.sql
│   │   │   ├── clusters.go
│   │   │   ├── endpoints.go
│   │   │   └── events.go
│   │   ├── tunnel/
│   │   │   ├── registry.go           # clusterId → *yamux.Session, connect/disconnect callbacks
│   │   │   └── transport.go          # http.RoundTripper that dials via the session
│   │   ├── proxy/
│   │   │   ├── k8s.go                # /k8s/{clusterId}/*
│   │   │   └── inference.go          # /ep/{endpointId}/*
│   │   ├── desired/
│   │   │   ├── runtimes.go           # runtime catalog (vllm, llamacpp, mock)
│   │   │   ├── render.go             # endpoint → []unstructured objects
│   │   │   ├── state.go              # DesiredState for a cluster
│   │   │   ├── notifier.go           # per-cluster change broadcaster for long-poll
│   │   │   └── testdata/*.golden.json
│   │   ├── status/ingest.go          # apply AgentStatus to DB, emit events, finish deletions
│   │   ├── install/
│   │   │   ├── manifest.go           # render agent install YAML
│   │   │   └── testdata/install.golden.yaml
│   │   └── shell/
│   │       └── shell.go              # WebSocket ↔ PTY session manager
│   ├── agent/
│   │   ├── config/config.go
│   │   ├── tunnel/client.go          # dial WS, yamux server, reconnect loop
│   │   ├── handler/
│   │   │   ├── handler.go            # mux: /k8s/, /svc/, /healthz
│   │   │   ├── k8s.go                # upgrade-aware proxy to apiserver
│   │   │   └── svc.go                # proxy to in-cluster services
│   │   ├── sync/
│   │   │   ├── poller.go             # long-poll desired state
│   │   │   ├── apply.go              # server-side apply
│   │   │   └── prune.go              # delete managed objects not desired
│   │   └── status/
│   │       ├── collect.go            # cluster facts
│   │       ├── compute.go            # endpoint phase from Deployment + Pods (pure function)
│   │       └── reporter.go           # POST status loop
│   └── cli/
│       ├── root.go                   # --hub flag / HUB_URL env
│       ├── client.go                 # typed REST client
│       ├── cluster.go
│       ├── inference.go
│       ├── kubeconfig.go
│       └── kubectl.go
├── portal/
│   ├── embed.go                      # package portal; //go:embed all:dist
│   ├── dist/index.html               # committed placeholder so go:embed compiles before first build
│   ├── package.json, vite.config.ts, tsconfig.json, tailwind config, index.html
│   └── src/
│       ├── main.tsx, App.tsx, routes.tsx
│       ├── api/types.ts (generated), api/client.ts, api/hooks.ts
│       ├── components/ui/*           # shadcn components
│       ├── components/StatusBadge.tsx, CopyButton.tsx, Terminal.tsx, ChatBox.tsx
│       └── pages/ClustersPage.tsx, ClusterDetailPage.tsx, InferencePage.tsx,
│                 InferenceNewPage.tsx, InferenceDetailPage.tsx, EventsPage.tsx
├── deploy/
│   ├── docker/hub.Dockerfile
│   ├── docker/agent.Dockerfile
│   ├── docker/mockllm.Dockerfile
│   └── kind/dev-edge-1.yaml
├── scripts/
│   ├── dev-up.sh
│   ├── dev-down.sh
│   ├── e2e.sh                        # used by `make demo`
│   └── e2e-llamacpp.sh               # optional real-model demo on CPU
├── test/integration/
│   ├── tunnel_test.go                # hub + agent in-process
│   └── api_test.go
├── docs/adr/0001-mvp1-decisions.md, 0002-pinned-versions.md
└── .github/workflows/ci.yaml
```

---

## 5. Shared API types (`pkg/api/types.go`)

All JSON uses camelCase. Timestamps are RFC 3339 UTC. These exact types are the contract between hub, agent, hubctl and portal.

```go
package api

import (
	"encoding/json"
	"time"
)

// ---------- Clusters ----------

type ClusterStatus string

const (
	ClusterPending      ClusterStatus = "Pending"      // created, agent never connected
	ClusterConnected    ClusterStatus = "Connected"    // tunnel session is open
	ClusterDisconnected ClusterStatus = "Disconnected" // was connected, tunnel closed
)

type Cluster struct {
	ID                string        `json:"id"`   // "c-" + 10 base32 chars
	Name              string        `json:"name"` // unique, DNS label
	Status            ClusterStatus `json:"status"`
	KubernetesVersion string        `json:"kubernetesVersion,omitempty"`
	NodeCount         int           `json:"nodeCount"`
	GPUAllocatable    int           `json:"gpuAllocatable"` // sum of nvidia.com/gpu allocatable
	AgentVersion      string        `json:"agentVersion,omitempty"`
	LastSeenAt        *time.Time    `json:"lastSeenAt,omitempty"`
	CreatedAt         time.Time     `json:"createdAt"`
}

type CreateClusterRequest struct {
	Name string `json:"name"`
}

type CreateClusterResponse struct {
	Cluster        Cluster `json:"cluster"`
	Token          string  `json:"token"`          // shown once
	InstallURL     string  `json:"installUrl"`     // {public}/api/v1/clusters/{id}/install.yaml?token=...
	InstallCommand string  `json:"installCommand"` // [TLS] curl -fsSL [--cacert gpucloud-ca.pem] '<InstallURL>' | kubectl apply -f -  (doc 11 §2.5)
	CARequired     bool    `json:"caRequired"`     // [TLS] true when HUB_AGENT_CA_FILE is set
}

// ---------- Inference ----------

type EndpointPhase string

const (
	PhasePending   EndpointPhase = "Pending"   // stored, not yet seen on cluster
	PhaseDeploying EndpointPhase = "Deploying" // objects exist, not ready yet
	PhaseReady     EndpointPhase = "Ready"
	PhaseFailed    EndpointPhase = "Failed"
	PhaseDeleting  EndpointPhase = "Deleting"
)

type InferenceEndpoint struct {
	ID            string            `json:"id"` // "ep-" + 10 base32 chars
	ClusterID     string            `json:"clusterId"`
	ClusterName   string            `json:"clusterName"`
	Name          string            `json:"name"`    // DNS label, unique per cluster; also the served model name
	Runtime       string            `json:"runtime"` // "vllm" | "llamacpp" | "mock"
	Model         string            `json:"model"`   // runtime-specific, see §8
	GPUs          int               `json:"gpus"`
	Replicas      int               `json:"replicas"`
	CPU           string            `json:"cpu,omitempty"`    // K8s quantity, e.g. "4"; empty = runtime default
	Memory        string            `json:"memory,omitempty"` // e.g. "16Gi"
	ExtraArgs     []string          `json:"extraArgs,omitempty"`
	Env           map[string]string `json:"env,omitempty"`
	Phase         EndpointPhase     `json:"phase"`
	Message       string            `json:"message,omitempty"`
	ReadyReplicas int               `json:"readyReplicas"`
	URL           string            `json:"url"` // {public}/ep/{id}/v1
	CreatedAt     time.Time         `json:"createdAt"`
	UpdatedAt     time.Time         `json:"updatedAt"`
}

type CreateInferenceRequest struct {
	ClusterID string            `json:"clusterId"`
	Name      string            `json:"name"`
	Runtime   string            `json:"runtime"`
	Model     string            `json:"model"`
	GPUs      *int              `json:"gpus,omitempty"`     // nil = runtime default
	Replicas  *int              `json:"replicas,omitempty"` // nil = 1
	CPU       string            `json:"cpu,omitempty"`
	Memory    string            `json:"memory,omitempty"`
	ExtraArgs []string          `json:"extraArgs,omitempty"`
	Env       map[string]string `json:"env,omitempty"`
}

type Runtime struct {
	ID            string `json:"id"`
	DisplayName   string `json:"displayName"`
	Description   string `json:"description"`
	Image         string `json:"image"`
	ModelHint     string `json:"modelHint"` // placeholder text for the model field
	DefaultGPUs   int    `json:"defaultGpus"`
	RequiresGPU   bool   `json:"requiresGpu"`
	DefaultCPU    string `json:"defaultCpu"`
	DefaultMemory string `json:"defaultMemory"`
}

// ---------- Events ----------

type Event struct {
	ID         int64     `json:"id"`
	ClusterID  string    `json:"clusterId,omitempty"`
	EndpointID string    `json:"endpointId,omitempty"`
	Type       string    `json:"type"` // see §6.4
	Message    string    `json:"message"`
	CreatedAt  time.Time `json:"createdAt"`
}

// ---------- Agent protocol ----------

type DesiredState struct {
	Revision  int64             `json:"revision"`
	Namespace string            `json:"namespace"` // always "hub-workloads" in MVP-1
	Objects   []json.RawMessage `json:"objects"`   // full K8s objects (apiVersion, kind, metadata, spec)
}

type AgentStatus struct {
	AgentVersion       string           `json:"agentVersion"`
	KubernetesVersion  string           `json:"kubernetesVersion"`
	NodeCount          int              `json:"nodeCount"`
	GPUAllocatable     int              `json:"gpuAllocatable"`
	AppliedRevision    int64            `json:"appliedRevision"`
	ApplyError         string           `json:"applyError,omitempty"`
	Endpoints          []EndpointStatus `json:"endpoints"`          // one per endpoint in the applied desired state
	PresentEndpointIDs []string         `json:"presentEndpointIds"` // every managed endpoint ID still found in the cluster
}

type EndpointStatus struct {
	ID            string        `json:"id"`
	Phase         EndpointPhase `json:"phase"` // Deploying | Ready | Failed
	Replicas      int           `json:"replicas"`
	ReadyReplicas int           `json:"readyReplicas"`
	Message       string        `json:"message,omitempty"`
}

// ---------- Errors ----------

type APIError struct {
	Error string `json:"error"`          // human-readable
	Code  string `json:"code,omitempty"` // machine-readable, e.g. "validation", "not_found", "conflict", "cluster_not_connected"
}
```

### 5.1 Validation rules (`pkg/api/validate.go`)

| Field | Rule | Error code |
|---|---|---|
| Cluster `name` | `^[a-z0-9]([-a-z0-9]{0,30}[a-z0-9])?$`, unique | `validation` / `conflict` |
| Endpoint `name` | same regex, max 32 chars, unique per cluster (among non-deleted rows) | `validation` / `conflict` |
| `clusterId` | must exist (may be Disconnected or Pending; deployment then waits) | `not_found` |
| `runtime` | in catalog. `mock` only if `HUB_ENABLE_MOCK_RUNTIME=true` | `validation` |
| `model` | non-empty, ≤ 256 chars, no whitespace. `llamacpp` requires the form `<hf-repo>:<file.gguf>` | `validation` |
| `gpus` | 0..8. If runtime `requiresGpu`, must be ≥ 1 | `validation` |
| `replicas` | 1..4 | `validation` |
| `cpu`, `memory` | empty or parseable by `resource.ParseQuantity` | `validation` |
| `extraArgs` | ≤ 32 items, each ≤ 256 chars | `validation` |
| `env` keys | `^[A-Za-z_][A-Za-z0-9_]*$`, ≤ 32 entries, values ≤ 4096 chars | `validation` |

Validation returns **all** field errors at once in `error`, joined by `; `.

---

## 6. Data model (SQLite)

### 6.1 Connection settings
Open `HUB_DATA_DIR/hub.db` with `?_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)&_pragma=foreign_keys(ON)`. Call `db.SetMaxOpenConns(1)`: a single connection avoids SQLite write contention and is plenty for MVP-1.

### 6.2 Migrations
`store/migrations/*.sql` embedded with `go:embed`. Runner keeps `schema_migrations(version INTEGER PRIMARY KEY, applied_at TEXT)` and applies missing files in order inside a transaction at startup.

### 6.3 Schema (`0001_init.sql`)

```sql
CREATE TABLE clusters (
  id                  TEXT PRIMARY KEY,
  name                TEXT NOT NULL UNIQUE,
  token_hash          TEXT NOT NULL,             -- hex(sha256(token))
  status              TEXT NOT NULL DEFAULT 'Pending',
  kubernetes_version  TEXT NOT NULL DEFAULT '',
  node_count          INTEGER NOT NULL DEFAULT 0,
  gpu_allocatable     INTEGER NOT NULL DEFAULT 0,
  agent_version       TEXT NOT NULL DEFAULT '',
  desired_revision    INTEGER NOT NULL DEFAULT 1, -- bumped on any endpoint change in this cluster
  applied_revision    INTEGER NOT NULL DEFAULT 0, -- last revision the agent reported applied
  apply_error         TEXT NOT NULL DEFAULT '',
  last_seen_at        TEXT,                      -- last status POST
  created_at          TEXT NOT NULL
);

CREATE TABLE endpoints (
  id              TEXT PRIMARY KEY,
  cluster_id      TEXT NOT NULL REFERENCES clusters(id) ON DELETE CASCADE,
  name            TEXT NOT NULL,
  runtime         TEXT NOT NULL,
  model           TEXT NOT NULL,
  gpus            INTEGER NOT NULL,
  replicas        INTEGER NOT NULL,
  cpu             TEXT NOT NULL DEFAULT '',
  memory          TEXT NOT NULL DEFAULT '',
  extra_args_json TEXT NOT NULL DEFAULT '[]',
  env_json        TEXT NOT NULL DEFAULT '{}',
  phase           TEXT NOT NULL DEFAULT 'Pending',
  message         TEXT NOT NULL DEFAULT '',
  ready_replicas  INTEGER NOT NULL DEFAULT 0,
  deleting        INTEGER NOT NULL DEFAULT 0,    -- 1 = excluded from desired state, waiting for prune
  created_at      TEXT NOT NULL,
  updated_at      TEXT NOT NULL
);
CREATE UNIQUE INDEX endpoints_cluster_name ON endpoints(cluster_id, name) WHERE deleting = 0;

CREATE TABLE events (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  cluster_id  TEXT,
  endpoint_id TEXT,
  type        TEXT NOT NULL,
  message     TEXT NOT NULL,
  created_at  TEXT NOT NULL
);
CREATE INDEX events_cluster ON events(cluster_id, id DESC);
```

### 6.4 Event types
`cluster.created`, `cluster.connected`, `cluster.disconnected`, `cluster.deleted`, `cluster.apply_error`, `endpoint.created`, `endpoint.phase_changed` (message like `Deploying → Ready`), `endpoint.delete_requested`, `endpoint.deleted`, `shell.opened`, `shell.closed`.

### 6.5 Store rules
- Every endpoint create, or delete request, **bumps `clusters.desired_revision` in the same transaction**, then calls `notifier.Notify(clusterID)` after commit.
- Deleting an endpoint sets `deleting=1`, `phase='Deleting'`. The row is hard-deleted when the agent's `presentEndpointIds` no longer contains it (§9.4), or immediately if the cluster has never connected.
- Deleting a cluster deletes its row (cascade removes endpoints), closes its tunnel session, and records `cluster.deleted`. It does **not** uninstall anything from the cluster (the install URL stops working once the cluster is deleted, so the README explains removing the agent by label: `kubectl delete namespace,clusterrole,clusterrolebinding -l app.kubernetes.io/name=hub-agent`).

---

## 7. HTTP API (hub)

Base URL = `HUB_PUBLIC_URL`. All `/api/v1` responses are JSON. Errors use `APIError` with the HTTP status shown.

### 7.1 Route table (register in this order)

| Method | Path | Handler | Notes |
|---|---|---|---|
| GET | `/healthz` | liveness | `200 ok` |
| GET | `/readyz` | readiness | `200` if DB ping OK |
| GET | `/api/v1/clusters` | list | `[]Cluster`, sorted by name |
| POST | `/api/v1/clusters` | create | `CreateClusterRequest` → `201 CreateClusterResponse` |
| GET | `/api/v1/clusters/{id}` | get | `Cluster` |
| DELETE | `/api/v1/clusters/{id}` | delete | `204` |
| GET | `/api/v1/clusters/{id}/install.yaml?token=` | install manifest | `text/yaml`. `403` if token doesn't match |
| GET (WS) | `/api/v1/clusters/{id}/shell` | web terminal | §10 |
| GET | `/api/v1/runtimes` | list runtimes | `[]Runtime` (mock hidden unless enabled) |
| GET | `/api/v1/inference?clusterId=` | list | `[]InferenceEndpoint`, includes deleting ones |
| POST | `/api/v1/inference` | create | `CreateInferenceRequest` → `201 InferenceEndpoint` |
| GET | `/api/v1/inference/{id}` | get | `InferenceEndpoint` |
| DELETE | `/api/v1/inference/{id}` | delete | `202` with the endpoint in phase `Deleting` |
| GET | `/api/v1/events?clusterId=&endpointId=&limit=` | list | newest first, default limit 100, max 500 |
| GET (WS) | `/agent/v1/tunnel` | agent tunnel | §9.1. Agent auth required |
| GET | `/agent/v1/desired?revision=N` | long-poll | §9.2. Agent auth required |
| POST | `/agent/v1/status` | status | §9.3. Agent auth required |
| ANY | `/k8s/{clusterId}/*` | kube proxy | §7.3 |
| ANY | `/ep/{endpointId}/*` | inference proxy | §7.4 |
| GET | `/*` | portal SPA | static files. Unknown paths serve `index.html` |

**[AUTH]** Add the auth, token and user routes from doc 10 §11, and protect every route above per doc 10 §2 and §8 (e.g. cluster create/delete = admin, inference create/delete = operator, reads = viewer). `/healthz`, `/readyz`, `install.yaml?token=` and `/agent/v1/*` keep their existing auth.

**Agent auth** (all `/agent/v1/*`): headers `Authorization: Bearer <token>` and `X-Hub-Cluster-ID: <clusterId>`. Compare `sha256(token)` with `token_hash` using `subtle.ConstantTimeCompare`. Fail → `401`.

**Middleware:** request ID, slog access log (skip `/healthz`), panic recovery, then authenticate → CSRF → per-route authorize (doc 10 §8). **No CORS** (the portal is same-origin; Vite dev uses a proxy).

**http.Server:** `ReadHeaderTimeout: 10s`, `IdleTimeout: 120s`, **no `WriteTimeout`** (it would kill long-polls, SSE, terminals and `logs -f`).

### 7.2 Examples

Create cluster:
```http
POST /api/v1/clusters
{"name":"edge-1"}

201
{
  "cluster": {"id":"c-k3jax2m4pq","name":"edge-1","status":"Pending","nodeCount":0,"gpuAllocatable":0,"createdAt":"2026-11-27T10:00:00Z"},
  "token": "9f3c...64 hex chars...",
  "installUrl": "http://localhost:8080/api/v1/clusters/c-k3jax2m4pq/install.yaml?token=9f3c...",
  "installCommand": "curl -fsSL --cacert gpucloud-ca.pem 'https://localhost:8443/api/v1/clusters/c-k3jax2m4pq/install.yaml?token=9f3c...' | kubectl apply -f -",
  "caRequired": true
}
```

Create inference:
```http
POST /api/v1/inference
{"clusterId":"c-k3jax2m4pq","name":"qwen-small","runtime":"llamacpp",
 "model":"Qwen/Qwen2.5-0.5B-Instruct-GGUF:qwen2.5-0.5b-instruct-q4_k_m.gguf"}

201
{"id":"ep-7hd2kq9wzn","clusterId":"c-k3jax2m4pq","clusterName":"edge-1","name":"qwen-small",
 "runtime":"llamacpp","model":"Qwen/...:...gguf","gpus":0,"replicas":1,"phase":"Pending",
 "message":"waiting for agent","readyReplicas":0,
 "url":"http://localhost:8080/ep/ep-7hd2kq9wzn/v1", "createdAt":"...","updatedAt":"..."}
```

Call it (once Ready):
```bash
curl http://localhost:8080/ep/ep-7hd2kq9wzn/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen-small","messages":[{"role":"user","content":"Hello"}]}'
```

### 7.3 Kube proxy `/k8s/{clusterId}/*`
1. Look up the cluster (`404` if missing). Get its session from the registry (`503 cluster_not_connected` if none).
2. `httputil.ReverseProxy` with:
   - `Rewrite`: target `http://agent` + `/k8s/` + the remainder after `/k8s/{clusterId}/` (preserve the raw query). **[AUTH]** Before this, authenticate the bearer API token (doc 10 §8). Then strip `Authorization`, all `Impersonate-*` and `X-Hub-Identity-*` headers, and set `X-Hub-Identity-User` / `X-Hub-Identity-Group` from the principal (doc 10 §9.1).
   - `Transport`: the session's transport (§9.1).
   - `FlushInterval: -1` (stream immediately, needed for watch and `logs -f`).
   - `ErrorHandler`: `502` JSON `APIError`.
3. HTTP upgrades (`exec`, `attach`, `port-forward`) work automatically because `ReverseProxy` handles `101 Switching Protocols` when the transport returns a writable body, which `http.Transport` does.

The kubeconfig server URL is `{base}/k8s/{clusterId}`. kubectl accepts a path prefix in `server:`.

### 7.4 Inference proxy `/ep/{endpointId}/*`
1. Look up the endpoint (`404` if missing or deleting). If phase ≠ `Ready`, return `503` with `code: "endpoint_not_ready"` and the phase in the message.
2. Session missing → `503 cluster_not_connected`.
3. Rewrite to `http://agent/svc/hub-workloads/inf-{name}/8000/` + remainder + query. Keep headers except hop-by-hop. `FlushInterval: -1` so SSE token streaming reaches the client as it's generated.
4. **[AUTH]** Requires a bearer API token or session cookie (doc 10 §8); `401` in OpenAI error format otherwise. Strip `Authorization` and `Cookie` before forwarding to the model server. Responses pass through unchanged.

---

## 8. Inference runtimes & rendered objects

### 8.1 Runtime catalog (`desired/runtimes.go`)

| Field | `vllm` | `llamacpp` | `mock` |
|---|---|---|---|
| DisplayName | vLLM (GPU) | llama.cpp (CPU) | Mock (testing) |
| Image | `vllm/vllm-openai:<PIN>` | `ghcr.io/ggml-org/llama.cpp:<PIN server tag>` | `HUB_MOCK_IMAGE` (default `hub-mockllm:dev`) |
| ContainerPort | 8000 | 8080 | 8000 |
| RequiresGPU / DefaultGPUs | true / 1 | false / 0 | false / 0 |
| Default CPU / Memory requests | `4` / `16Gi` | `1` / `2Gi` | `50m` / `32Mi` |
| ModelHint | `Qwen/Qwen2.5-1.5B-Instruct` | `Qwen/Qwen2.5-0.5B-Instruct-GGUF:qwen2.5-0.5b-instruct-q4_k_m.gguf` | `anything` |
| Args (before ExtraArgs) | `{model} --served-model-name {name} --host 0.0.0.0 --port 8000` (model first: the image entrypoint is `vllm serve`; `--model` is deprecated in v0.33.0, verified in T12) | `--hf-repo {repo} --hf-file {file} --alias {name} --host 0.0.0.0 --port 8080 --ctx-size 4096` | `--model-name {name} --port 8000` |
| Health path | `/health` | `/health` | `/health` |
| Extra volumes | `/dev/shm` (emptyDir Memory, sizeLimit `8Gi`), `/root/.cache/huggingface` (emptyDir) | `/models` (emptyDir), env `LLAMA_CACHE=/models` | none |

> Verify the vLLM and llama.cpp flags against `--help` of the pinned images (T12). They have changed names in the past.

### 8.2 Rendering rules (`desired/render.go`)

For each non-deleting endpoint in the cluster, render two objects in namespace `hub-workloads`. Build them with typed `k8s.io/api` structs, set `TypeMeta`, and convert to JSON.

Common labels on **both** objects and the pod template:
```yaml
hub.local/managed: "true"
hub.local/endpoint-id: <endpoint id>
hub.local/endpoint-name: <name>
app.kubernetes.io/name: inference
app.kubernetes.io/managed-by: hub
```

**Deployment `inf-{name}`**
- `replicas`: endpoint replicas. `selector.matchLabels`: `{hub.local/endpoint-id: <id>}`.
- Container `server`: image, args (runtime args + `ExtraArgs`), env (sorted by key for stable output), port `http` = runtime container port.
- `resources.requests` cpu/memory = endpoint value or runtime default. If `gpus > 0`: `nvidia.com/gpu: gpus` in **both** requests and limits.
- If `gpus > 0`: toleration `{key: nvidia.com/gpu, operator: Exists, effect: NoSchedule}`.
- Probes (all `httpGet` on the health path, port `http`):
  - `startupProbe`: `periodSeconds: 10`, `failureThreshold: 180` (30 minutes for image pull plus model download).
  - `readinessProbe`: `periodSeconds: 10`, `failureThreshold: 3`.
  - `livenessProbe`: `periodSeconds: 20`, `failureThreshold: 6`.
- Runtime volumes as in §8.1. `terminationGracePeriodSeconds: 30`.
- Annotation `hub.local/spec-hash`: sha256 of the endpoint's spec fields (lets you see in kubectl which version is applied).

**Service `inf-{name}`**: `ClusterIP`, port `8000` named `http`, `targetPort: http`, same selector.

Golden tests: `testdata/*.golden.json` (the agent receives JSON) for each runtime with and without GPUs and extras, regenerated with `go test ./internal/desired -update` (gpucloud-hub).

### 8.3 Desired state for a cluster (`desired/state.go`)
`DesiredState{Revision: clusters.desired_revision, Namespace: "hub-workloads", Objects: all rendered objects of non-deleting endpoints, sorted by (kind, name)}`.

---

## 9. Agent protocol & behaviour

### 9.1 Tunnel
**Agent side (`agent/tunnel/client.go`):**
1. Build URL: `HUB_URL` with `http→ws`, `https→wss`, path `/agent/v1/tunnel`.
2. `websocket.Dial` with headers `Authorization: Bearer <token>`, `X-Hub-Cluster-ID`, `X-Hub-Agent-Version`.
3. Raise the read limit on the connection (`SetReadLimit`). The default (32 KiB) is too small for yamux frames.
4. `conn := websocket.NetConn(ctx, c, websocket.MessageBinary)`, then `session := yamux.Server(conn, cfg)` with `KeepAliveInterval: 15s`, `ConnectionWriteTimeout: 10s`, log output wired to slog.
5. `http.Serve(session, agentHandler)`. `*yamux.Session` implements `net.Listener`.
6. When it returns, reconnect with exponential backoff: 1 s doubling to 30 s max, ±20 % jitter. Reset backoff after a session that lived > 60 s.
7. On `401`, log loudly ("token rejected: re-install the agent from the portal") and retry slowly (every 60 s). Don't exit.

**Hub side (`server/agentapi.go` + `tunnel/registry.go`):**
1. Authenticate (§7.1), `websocket.Accept`, raise the read limit, `NetConn` with a context that lives as long as the handler, then `yamux.Client(conn, cfg)`.
2. `registry.Put(clusterID, session)`: if an old session exists, close it. Set cluster status `Connected`. Emit `cluster.connected` if the status changed.
3. Block until `<-session.CloseChan()`, then `registry.Remove(clusterID, session)` (only if it's still the current one). Set status `Disconnected` and emit `cluster.disconnected`.
4. `registry.Transport(clusterID)` returns an `http.RoundTripper` (cache one per session) built as `&http.Transport{DialContext: func(ctx, _, _) (net.Conn, error) { return session.Open() }, MaxIdleConnsPerHost: 16, IdleConnTimeout: 90 * time.Second, ForceAttemptHTTP2: false}`.

### 9.2 Desired-state long-poll
- Agent: `GET /agent/v1/desired?revision=<lastApplied>`, HTTP client timeout 40 s.
- Hub: if `desired_revision > revision`, respond `200 DesiredState` immediately. Otherwise wait on `notifier.Wait(clusterID)` up to **25 s**. On notify, re-read and return `200`. On timeout, return `204`.
- Notifier: `map[clusterID]chan struct{}` guarded by a mutex. `Notify` closes the current channel and replaces it. `Wait` returns the current channel.
- Agent loop: on `200`, apply (§9.5) and set `lastApplied = revision` **only if the apply fully succeeded**; otherwise keep the old value, record `applyError`, and retry after 10 s. On error, back off 2 s → 30 s.

### 9.3 Status reporting
- Agent posts `AgentStatus` every **15 s** and immediately after each apply.
- `kubernetesVersion` from discovery `ServerVersion().GitVersion`. `nodeCount` = number of nodes. `gpuAllocatable` = sum of `node.status.allocatable["nvidia.com/gpu"]`.
- `endpoints`: compute (§9.6) for each endpoint ID appearing in the last applied desired state.
- `presentEndpointIds`: distinct `hub.local/endpoint-id` label values on Deployments in `hub-workloads` with `hub.local/managed=true`.

### 9.4 Status ingest (hub, `status/ingest.go`)
In one transaction:
1. Update the cluster facts, `applied_revision`, `apply_error`, `last_seen_at = now`. If `apply_error` changed to non-empty, emit `cluster.apply_error`.
2. For each `EndpointStatus` whose row exists and is not deleting, update `phase`, `message`, `ready_replicas`, `updated_at`. Emit `endpoint.phase_changed` when the phase changed.
3. For rows with `deleting=1` whose ID is **not** in `presentEndpointIds` **and** `applied_revision >= desired_revision`: hard-delete and emit `endpoint.deleted`.
4. Non-deleting rows still in `Pending` while `applied_revision >= desired_revision` and absent from `endpoints`: leave as `Pending` with message `waiting for agent`. This should be rare.

When an endpoint is created while the cluster is not Connected, set its message to `cluster is not connected; will deploy when it reconnects`.

### 9.5 Apply & prune (agent, `sync/`)
1. For each object in `DesiredState.Objects`: decode to `unstructured.Unstructured`, verify namespace = `hub-workloads` and kind ∈ {Deployment, Service} (**reject anything else**, as a guard against hub bugs), then **server-side apply** via the dynamic client: `Patch(name, types.ApplyPatchType, json, PatchOptions{FieldManager: "hub-agent", Force: true})`. Resolve GVR with a RESTMapper (or a fixed map for the two kinds).
2. **Prune:** list Deployments and Services in `hub-workloads` with label `hub.local/managed=true`. Delete any whose (kind, name) is not in the desired set, using `PropagationPolicy: Background`.
3. Apply errors for one object don't stop the others. Join all errors into `applyError`.
4. Write the pure function `planPrune(existing, desired) []objRef` and unit-test it.

### 9.6 Endpoint phase computation (`status/compute.go`, pure function)
Input: the Deployment (may be nil) and the Pods matching the selector. Rules, in order:

| Condition | Phase | Message |
|---|---|---|
| Deployment not found | `Deploying` | `creating deployment` |
| Any pod container waiting with reason `ImagePullBackOff`, `ErrImagePull`, `InvalidImageName`, `CreateContainerConfigError` | `Failed` | `<reason>: <waiting.message>` (truncate to 300 chars) |
| Any pod container with reason `CrashLoopBackOff` and restartCount ≥ 3 | `Failed` | `CrashLoopBackOff: <last terminated reason / exit code>` |
| Any pod `PodScheduled=False` with reason `Unschedulable` for > 2 min | `Failed` | `Unschedulable: <condition.message>` (e.g. insufficient nvidia.com/gpu) |
| `readyReplicas >= spec.replicas` and `spec.replicas > 0` | `Ready` | empty |
| otherwise | `Deploying` | `<ready>/<replicas> ready` plus the first pod's notable state (e.g. `pulling image`, `starting (startup probe)`) |

Table-driven tests for every row are required.

### 9.7 Agent HTTP handler (inside the tunnel)
- `GET /healthz` → `200`.
- `/k8s/*`: **[AUTH]** require and validate `X-Hub-Identity-User` / `X-Hub-Identity-Group`, then set `Impersonate-User` / `Impersonate-Group` (doc 10 §9.2; missing or invalid → `403`). Strip `/k8s`, then proxy to the apiserver with an `UpgradeAwareHandler` built from `rest.InClusterConfig()`, following kubectl's `NewProxyHandler` + `makeUpgradeTransport` (set `UpgradeTransport`, `UseRequestLocation`, `UseLocationHost`). This handles watch, exec, attach, port-forward and logs.
- `/svc/{namespace}/{service}/{port}/*`: reject unless `namespace == HUB_WORKLOADS_NAMESPACE` (`403`). Validate service as a DNS label and port as an integer in 1–65535. Proxy with `httputil.ReverseProxy` to `http://{service}.{namespace}.svc:{port}/{rest}`, `FlushInterval: -1`.
- Separate local listener `AGENT_HEALTH_ADDR` (default `:8081`) serving `/healthz` for the pod's liveness probe.

### 9.8 Agent config (env)

| Var | Default | Source |
|---|---|---|
| `HUB_URL` | required | install Secret |
| `HUB_CLUSTER_ID` | required | install Secret |
| `HUB_TOKEN` | required | install Secret |
| `HUB_WORKLOADS_NAMESPACE` | `hub-workloads` | |
| `AGENT_HEALTH_ADDR` | `:8081` | |
| `LOG_LEVEL` | `info` | |
| `HUB_CA_PEM` | none | **[TLS]** install Secret, optional. Extra CA trusted for `HUB_URL`. `http://` URLs refused unless `AGENT_ALLOW_INSECURE_HTTP=true` (tests only). Doc 11 §2.5 |
| `HTTPS_PROXY` / `NO_PROXY` | none | honoured by the WS dialer and HTTP client via `http.ProxyFromEnvironment` |

### 9.9 Install manifest (`install/manifest.go`)
Rendered YAML (multi-document, in this order), golden-tested:
1. `Namespace hub-system`, `Namespace hub-workloads`.
2. `ServiceAccount hub-agent` (ns `hub-system`).
3. **[AUTH]** RBAC per doc 10 §9.3: `ClusterRole`/`ClusterRoleBinding hub-agent` (impersonate the hub groups, read nodes, discovery), `Role`/`RoleBinding hub-agent-workloads` in `hub-workloads`, and the group bindings `hub:admins` → `cluster-admin`, `hub:operators` → `edit`, `hub:viewers` → `view`. **No cluster-admin for the agent.**
4. `Secret hub-agent` (ns `hub-system`, `stringData`: `HUB_URL` = `HUB_AGENT_URL`, `HUB_CLUSTER_ID`, `HUB_TOKEN`, and **[TLS]** `HUB_CA_PEM` when `HUB_AGENT_CA_FILE` is set; doc 11 §2.5).
5. `Deployment hub-agent` (ns `hub-system`): 1 replica, image `HUB_AGENT_IMAGE`, `imagePullPolicy: IfNotPresent`, `envFrom` the Secret, liveness `/healthz` on 8081, requests `50m/64Mi`, limits `500m/256Mi`, `securityContext` runAsNonRoot, readOnlyRootFilesystem, drop ALL capabilities, seccomp RuntimeDefault.

---

## 10. Web terminal (hub, `shell/shell.go`)

**Endpoint:** `GET /api/v1/clusters/{id}/shell` (WebSocket). **[AUTH]** Admin only, with the CSRF `Origin` check (doc 10 §6, §9.4).

1. Cluster must exist and have a tunnel session, otherwise reject the upgrade with `409` / `503`. Enforce `HUB_SHELL_MAX_SESSIONS` (default 10) → `429`.
2. Create a temp dir (`os.MkdirTemp`). Write `kubeconfig` there:
   ```yaml
   apiVersion: v1
   kind: Config
   clusters: [{name: <clusterName>, cluster: {server: "<HUB_INTERNAL_URL>/k8s/<clusterId>", certificate-authority-data: <HUB_AGENT_CA_FILE, if set>}}]
   contexts: [{name: <clusterName>, context: {cluster: <clusterName>, namespace: default}}]
   current-context: <clusterName>
   users: [{name: hub, user: {token: <ephemeral token>}}]
   ```
   **[AUTH]** The context references user `hub`. The token is an ephemeral 1-hour API token for the admin, created here and deleted when the shell ends (doc 10 §9.4).
   **[TLS]** `HUB_INTERNAL_URL` must be `https://` (doc 11 §2.5): kubectl won't send a bearer token over plain http, so a loopback `http://` URL fails every command with 401.
3. Start `bash --restricted --noprofile --norc -i` under a PTY (`pty.StartWithSize`) with an environment containing **only**: `PATH=<HUB_SHELL_BIN_DIR>`, `HOME=<tmpdir>`, `KUBECONFIG=<tmpdir>/kubeconfig`, `TERM=xterm-256color`, `PS1=<clusterName> $ `, `LANG=C.UTF-8`. Set `Setpgid: true` so the whole process group can be killed.
4. `HUB_SHELL_BIN_DIR` contains only `kubectl` (symlink or binary). In the container image this is `/opt/hub-shell/bin`. For local dev the Makefile creates `./.dev/shell-bin/kubectl` → the user's kubectl.
5. **Wire protocol:**
   - Browser → hub **binary** frames: raw keystrokes → PTY stdin.
   - Browser → hub **text** frames: JSON control messages: `{"type":"resize","cols":120,"rows":40}`.
   - Hub → browser **binary** frames: PTY output.
   - Before starting the shell, hub → browser sends one text frame: `{"type":"ready","cluster":"edge-1"}`.
6. On WS close, process exit, or idle timeout `HUB_SHELL_IDLE_TIMEOUT` (default 30 min, reset on input): send SIGHUP then SIGKILL to the process group after 2 s, remove the temp dir, emit `shell.closed`. Emit `shell.opened` at start.
7. Print a one-line banner on connect: `Connected to <cluster> through hub. Only kubectl is available. Type 'kubectl get nodes' to start.`

**Known limitation (documented):** restricted bash is not a sandbox, which is why the terminal is admin-only. Per-user sandbox pods come later (doc 10 §18).

---

## 11. CLI, portal, dev environment

### 11.1 `hubctl`
Global flag `--hub` (env `HUB_URL`, default `https://localhost:8443`), **[TLS]** `--ca-file` (env `HUB_CA_FILE`, saved by `hubctl login`; kubeconfigs get `certificate-authority-data`; no `--insecure` flag, doc 11 §2.5), `-o table|json` (default table).

| Command | Behaviour |
|---|---|
| `hubctl cluster add <name>` | POST create. Print the install command and the token warning. `--wait` polls until Connected (timeout `--timeout 5m`) |
| `hubctl cluster list` / `get <name\|id>` / `delete <name\|id>` | Cluster names resolve to IDs via list |
| `hubctl runtime list` | |
| `hubctl inference deploy <name> --cluster <c> --runtime <r> --model <m> [--gpus N] [--replicas N] [--cpu] [--memory] [--arg X]... [--env K=V]... [--wait]` | `--wait` polls until Ready or Failed (timeout 30 min) and prints the URL |
| `hubctl inference list [--cluster c]` / `get <id\|cluster/name>` / `delete <...>` / `url <...>` | |
| `hubctl kubeconfig <cluster>` | Print a kubeconfig (server `{hub}/k8s/{id}`) to stdout |
| `hubctl kubectl <cluster> -- <args...>` | Write a temp kubeconfig, run `kubectl --kubeconfig <tmp> <args>` with stdio attached, exit with kubectl's exit code, delete the temp file |

**[AUTH]** Add `login`, `logout`, `whoami`, `token ...` and `user ...` commands, and the saved-token handling, from doc 10 §12. Kubeconfigs (`hubctl kubeconfig`, `hubctl kubectl`) embed the user's API token. All commands send `Authorization: Bearer <token>`.

### 11.2 Portal
- **Stack:** §3. Dev: `npm run dev` with a Vite proxy for `/api`, `/agent`, `/k8s`, `/ep` (ws: true) → `http://localhost:8080`. **[REPOS]** Build output goes to `dist/` in gpucloud-portal and ships as the `gpucloud-portal` image behind the gateway (doc 11 §2.2).
- **Types:** `make gen` runs tygo → `portal/src/api/types.ts`. CI fails if the generated file is stale.
- **Layout:** left sidebar (Clusters, Inference, Events), top bar showing the hub URL and the user menu (doc 10 §13). **[AUTH]** Add the login, change-password, tokens and admin pages and role-aware UI from doc 10 §13.

| Route | Content |
|---|---|
| `/` | redirect to `/clusters` |
| `/clusters` | Table: name, status badge, K8s version, nodes, GPUs, last seen (relative). **Add cluster** dialog: name input → shows install command with copy button + "Waiting for agent…" spinner, polling every 2 s until Connected → success state with a link to the cluster |
| `/clusters/:id` | Header: name, status, facts. Tabs: **Overview** (facts + events for this cluster), **Inference** (endpoints on this cluster + Deploy button prefilled with the cluster), **Terminal** (xterm; only enabled when Connected). Delete button with typed-name confirmation, explaining that it doesn't uninstall the agent |
| `/inference` | Table: name, cluster, runtime, model, phase badge, URL (copy). Deploy button |
| `/inference/new?clusterId=` | Form (react-hook-form + zod mirroring §5.1): cluster (select, shows status), name, runtime (cards from `/api/v1/runtimes` with description), model (placeholder = `modelHint`), GPUs (default from runtime), replicas. "Advanced" collapsible: CPU, memory, extra args (one per line), env (`KEY=value` per line). Show server validation errors inline. On success go to the detail page |
| `/inference/:id` | Phase badge + message, ready replicas, cluster link, runtime/model. **Endpoint URL** with copy button. **curl** example (copy). **Try it**: a chat box sending `POST {url}/chat/completions` with `stream: true` and rendering tokens as they arrive (parse SSE `data:` lines, stop on `[DONE]`), disabled unless Ready. Events for this endpoint. Delete button |
| `/events` | Global event list, newest first, links to cluster/endpoint |

- **Polling:** lists every 5 s. Detail pages every 2 s while phase ∉ {Ready, Failed}, otherwise every 10 s. Use TanStack Query `refetchInterval`.
- **Terminal component:** `@xterm/xterm` + `@xterm/addon-fit`. Opens `ws(s)://<host>/api/v1/clusters/:id/shell`. Sends a resize message on open and on container resize (ResizeObserver). Binary frames both ways. Show "Disconnected: reconnect" on close.

### 11.3 Dev environment & `make` targets

| Target | Does |
|---|---|
| `make tools` | Install pinned golangci-lint, tygo, kind (into `./bin`) |
| `make gen` | tygo → `portal/src/api/types.ts` |
| `make portal` | `npm ci && npm run build` in `portal/` |
| `make build` | `make portal`, then `go build` of all four binaries into `./bin` with version ldflags |
| `make test` | `go test ./...` (unit + integration, no cluster needed) + `npm run typecheck` + `npm run lint` |
| `make lint` | golangci-lint |
| `make images` | Build `hub:dev`, `hub-agent:dev`, `hub-mockllm:dev` |
| `make run-hub` | Run hub locally: `HUB_DATA_DIR=./.dev/data`, shell bin dir `./.dev/shell-bin`, mock runtime enabled |
| `make dev-up` | `scripts/dev-up.sh`: create kind cluster `dev-edge-1` (if missing), build images, `kind load` agent + mockllm into `dev-edge-1`, run hub container: `docker run -d --name hub --network kind -p 127.0.0.1:8080:8080 -e HUB_PUBLIC_URL=http://localhost:8080 -e HUB_AGENT_URL=http://hub:8080 -e HUB_AGENT_IMAGE=hub-agent:dev -e HUB_MOCK_IMAGE=hub-mockllm:dev -e HUB_ENABLE_MOCK_RUNTIME=true -e HUB_BOOTSTRAP_ADMIN_PASSWORD=<generated, saved in .dev/admin-password> -v hub-data:/data hub:dev` |
| `make dev-down` | Remove the hub container, volume and kind cluster |
| `make demo` | `dev-up`, then `scripts/e2e.sh`, then `dev-down` (keep with `KEEP=1`) |
| `make demo-ldap` | **[AUTH]** Same, plus `scripts/e2e-ldap.sh` against an OpenLDAP container (doc 10 AUTH-11) |

**[TLS] [REPOS]** Dev now runs a TLS gateway (`https://localhost:8443` for the host, `https://gateway:8443` for the agent) with Caddy's internal CA exported to `.dev/ca.pem`. The `make dev-up` row above is superseded by doc 11 §2.5 and §4.

**Networking note for kind:** the gateway, hub and portal containers and the kind node are on Docker network `kind`. Pods should resolve the container name `gateway` through the node's DNS. **If the agent logs DNS errors for `hub`**, switch `dev-up.sh` to: start the hub, read its IP with `docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' hub`, recreate the container with `--ip <that ip>` and `HUB_AGENT_URL=http://<ip>:8080`. Record which approach worked in an ADR.

**Real clusters (EKS, etc.):** the cluster must reach `HUB_AGENT_URL`. For a laptop hub use a tunnel (e.g. cloudflared or ngrok) and set both `HUB_PUBLIC_URL` and `HUB_AGENT_URL` to the tunnel URL. Document this in README; no code is needed.

### 11.4 `scripts/e2e.sh` (the acceptance test)
Written in bash with `set -euo pipefail`, using `curl` + `jq` + `./bin/hubctl`. Each step prints `✔ step` or exits non-zero with diagnostics (hub logs, agent logs, `kubectl get all -n hub-workloads`).

1. Wait for hub `/readyz` (60 s).
1a. **[AUTH]** `hubctl login --username admin --password-stdin < .dev/admin-password` (no forced password change, because the password came from `HUB_BOOTSTRAP_ADMIN_PASSWORD`). The auth checks from doc 10 AUTH-11 (anonymous 401, viewer/operator permissions, `/ep` with and without a token, web shell role check) run after step 8.
2. `hubctl cluster add dev-edge-1`, capture the install URL. **[TLS]** `curl -fsSL --cacert .dev/ca.pem "$INSTALL_URL" | kubectl --context kind-dev-edge-1 apply -f -`. All other `curl` calls in this script also use `--cacert .dev/ca.pem`, and the doc 11 §2.5 HTTPS checks run after step 3.
3. Poll until `status == Connected` (90 s). Assert `nodeCount >= 1` and `kubernetesVersion` non-empty.
4. `hubctl kubectl dev-edge-1 -- get nodes`: exit 0 and the output contains `dev-edge-1-control-plane`.
5. `hubctl inference deploy echo --cluster dev-edge-1 --runtime mock --model test --wait` (timeout 3 min) → phase Ready.
6. `curl -sf -H "Authorization: Bearer $HUB_TOKEN" $URL/models` → JSON contains `echo`. (Steps 7–8 send the same header.)
7. `curl -sf $URL/chat/completions` (non-stream) → `.choices[0].message.content` non-empty.
8. Streaming: `curl -sN ... "stream":true` → at least 3 `data:` lines and a final `data: [DONE]`.
9. `kubectl` through the hub: `hubctl kubectl dev-edge-1 -- -n hub-workloads logs deploy/inf-echo --tail=5`: exit 0.
10. `exec` through the hub: `hubctl kubectl dev-edge-1 -- -n hub-workloads exec deploy/inf-echo -- /mockllm --version`: exit 0. (Distroless has no shell, so the mock binary must support `--version`.)
11. Web shell smoke test: a small Go test helper or `websocat` connects to `/api/v1/clusters/<id>/shell` as the admin (session cookie + matching `Origin`), sends `kubectl get ns\r`, and expects `hub-workloads` in the output within 10 s.
12. Disconnect test: `kubectl --context kind-dev-edge-1 -n hub-system rollout restart deploy/hub-agent`, then assert the status becomes Connected again within 60 s and the endpoint is still Ready.
13. `hubctl inference delete dev-edge-1/echo`: within 60 s the endpoint disappears from the list and `inf-echo` is gone from the cluster.
14. Failure-reporting test: deploy `vllm` with `--gpus 1` on kind (kind has no GPUs), assert phase `Failed` with a message containing `Unschedulable` within 4 min, then delete it. This proves failures reach the user without needing to pull the large vLLM image.
15. Print `MVP-1 DEMO PASSED`.

### 11.5 `cmd/mockllm`
A tiny Go HTTP server:
- Flags: `--model-name` (default `mock`), `--port` (8000), `--version` (prints version and exits 0).
- `GET /health` → 200.
- `GET /v1/models` → `{"object":"list","data":[{"id":"<model-name>","object":"model"}]}`.
- `POST /v1/chat/completions`: echoes the last user message. Non-stream returns an OpenAI-shaped response. With `"stream": true`, emits one SSE `data:` chunk per word (sleep 50 ms between chunks), then `data: [DONE]`.
- `POST /v1/completions`: same idea.

---

## 12. Task list (implement in order)

Each task: **Goal** · **Files** · **Details** · **Accept** (must pass before committing).

**[REPOS]** Each task's code lands in the repos listed in doc 11 §7, which also changes T01, T04, T19 and T23–T25.

**[AUTH] Auth tasks from doc 10 §17 slot in like this:**

| After | Do |
|---|---|
| T05 | AUTH-01 → AUTH-05 (types/store, providers + local, sessions/middleware, APIs, protect routes) |
| T08 | AUTH-06 (impersonation: hub headers, agent validation, install RBAC) |
| T09 | `hubctl login/logout/whoami/token/user` (doc 10 §12) are part of T09 |
| T17 | ~~AUTH-07 → AUTH-09~~ **Deferred (human decision 2026-11-27): MVP-1 starts with static admin auth only** (local provider, admin password from `HUB_BOOTSTRAP_ADMIN_PASSWORD`, no `auth.yaml`). LDAP/AD tasks run after MVP-1 is deployed |
| T18 | T18 includes the admin-only check and ephemeral shell token |
| T22 | AUTH-10 (portal auth pages and role-aware UI) |
| T24 | AUTH-11 (e2e auth checks; `e2e-ldap.sh` and `make demo-ldap` deferred with LDAP) |

### Milestone A: Foundation

**T01: Repo bootstrap**
- Goal: empty but buildable repo.
- Files: `go.mod`, `Makefile` (targets as stubs where needed), `AGENTS.md` (§13), `README.md` (with §1.3 warning), `.gitignore`, `.github/workflows/ci.yaml` (lint + `make test`), `docs/adr/0001-mvp1-decisions.md` (copy table §2.3), `docs/adr/0002-pinned-versions.md` (fill as you pin), `internal/version`.
- Ask the human for the module path and product name first.
- Accept: `make lint test` passes in CI on an empty skeleton.

**T02: Shared types & validation**
- Files: `pkg/api/types.go` (exactly §5), `pkg/api/validate.go`, tests. `internal/ids` with tests (ID format, token length 64 hex, hash).
- Accept: table tests cover every rule in §5.1, valid and invalid.

**T03: Store**
- Files: `internal/hub/store/*`, migration `0001_init.sql` (§6.3).
- Functions (suggested): `CreateCluster`, `GetCluster`, `GetClusterByName`, `ListClusters`, `DeleteCluster`, `SetClusterStatus`, `UpdateClusterFacts`, `CreateEndpoint` (bumps revision, same tx), `GetEndpoint`, `ListEndpoints(clusterID)`, `MarkEndpointDeleting` (bumps revision), `HardDeleteEndpoint`, `UpdateEndpointStatus`, `DesiredRevision`, `AddEvent`, `ListEvents`.
- Accept: tests on a temp DB cover create/get/list/delete, the revision bump on endpoint create/delete, the unique-name index ignoring deleting rows, cascade on cluster delete, and migrations being idempotent on restart.

**T04: Hub server skeleton**
- Files: `cmd/hub/main.go`, `internal/hub/config`, `internal/hub/server/{server,respond,spa}.go`, `portal/embed.go`, `portal/dist/index.html` placeholder.
- Config env vars: `HUB_LISTEN_ADDR` (default `127.0.0.1:8080`; Dockerfile sets `0.0.0.0:8080`), `HUB_PUBLIC_URL` (`https://localhost:8443`), `HUB_AGENT_URL` (default = public), **[TLS]** `HUB_AGENT_CA_FILE` (optional), `HUB_ALLOW_INSECURE_HTTP` (false; the hub refuses non-https public/agent URLs unless true, tests only), `HUB_INTERNAL_URL` (default = public; must be `https://` unless `HUB_ALLOW_INSECURE_HTTP`, doc 11 §2.5), `HUB_DATA_DIR` (`./data`), `HUB_AGENT_IMAGE` (`hub-agent:dev`), `HUB_MOCK_IMAGE` (`hub-mockllm:dev`), `HUB_ENABLE_MOCK_RUNTIME` (false), `HUB_SHELL_BIN_DIR` (`/opt/hub-shell/bin`), `HUB_SHELL_MAX_SESSIONS` (10), `HUB_SHELL_IDLE_TIMEOUT` (30m), `LOG_LEVEL` (info), `LOG_FORMAT` (`auto` = text on a terminal, JSON otherwise, per §3; or `json` / `text`).
- Graceful shutdown on SIGTERM (10 s).
- Accept: `/healthz`, `/readyz` respond. `/` serves the placeholder. `/clusters/anything` serves `index.html`. Unknown `/api/v1/x` returns a JSON 404.

**T05: Cluster API + install manifest**
- Files: `server/clusters.go`, `install/manifest.go` + golden test, `server/events.go`.
- Accept: API tests (httptest) for create (201, token returned once, `installCommand` format), duplicate name (409), get/list/delete, install.yaml with a wrong token (403) and the right token (YAML matches golden, contains `HUB_AGENT_URL` and the image). Events recorded for create and delete.

### Milestone B: Connectivity

**T06: Agent skeleton**
- Files: `cmd/agent/main.go`, `internal/agent/config`, health listener, status collector (`collect.go`) and reporter loop (`reporter.go`). The hub endpoint `/agent/v1/status` with agent auth + ingest of cluster facts only (endpoints later).
- Accept: unit test of auth middleware (missing/wrong/right token). Integration test: an in-process hub plus the reporter with a **fake clientset** (`k8s.io/client-go/kubernetes/fake`) updates the cluster facts and `last_seen_at`.

**T07: Tunnel**
- Files: `internal/agent/tunnel/client.go`, `internal/hub/tunnel/{registry,transport}.go`, `server/agentapi.go` (tunnel route), agent handler with `/healthz` and `/svc/` (k8s path in T08).
- Accept (`test/integration/tunnel_test.go`, all in-process):
  1. Agent connects → cluster status Connected and event `cluster.connected`.
  2. Hub can GET the agent `/healthz` through `registry.Transport`.
  3. `/svc` proxy: point it at an httptest backend (use a test hook to override the DNS target). A request through the hub reaches the backend with path and query preserved.
  4. **SSE:** the backend writes 5 chunks with 100 ms gaps. The client receives the first chunk before the last is written (proves no buffering).
  5. **Upgrade:** the backend upgrades to WebSocket and echoes. An echo through the hub works.
  6. Close the agent → status Disconnected within 2 s. Reconnect → Connected again, and the old session is closed if a duplicate connects.
  7. Wrong token → 401, no session registered.

**T08: Kube proxy**
- Files: `internal/agent/handler/k8s.go`, `internal/hub/proxy/k8s.go`.
- Accept: unit test that the hub rewrite maps `/k8s/c-1/api/v1/pods?watch=1` → `/k8s/api/v1/pods?watch=1`, and that 503 is returned when not connected. Manual check documented for T22: real kubectl against kind (`get`, `logs -f`, `exec -it`, `port-forward`).

**T09: hubctl basics**
- Files: `cmd/hubctl`, `internal/cli/{root,client,cluster,kubeconfig,kubectl}.go`.
- Accept: CLI tests against an httptest hub for `cluster add/list/get/delete`, name→ID resolution, kubeconfig output (server URL correct), and `kubectl` command construction (test the args builder; don't exec real kubectl in unit tests).

### Milestone C: Inference

**T10: mockllm**
- Files: `cmd/mockllm/main.go` + tests (§11.5).
- Accept: tests for `/v1/models`, non-stream and stream (chunk count, `[DONE]`), `--version`.

**T11: Runtime catalog & rendering**
- Files: `internal/hub/desired/{runtimes,render,state}.go`, golden files, `server/runtimes.go`.
- Accept: golden tests for all three runtimes (with and without GPUs, with extra args and env). The spec-hash changes when the spec changes. `/api/v1/runtimes` hides mock unless enabled.

**T12: Verify third-party runtime flags**
- Confirm every flag in §8.1 against the runtime source at the pinned tag and the image config (entrypoint, env) read from the registry by digest; done this way in T12 instead of pulling the multi-GB images with `docker run --help`. Update `runtimes.go` and the golden files if needed. Record in ADR 0002.
- Accept: ADR updated with the exact images and verified flags.

**T13: Inference API + desired-state long-poll**
- Files: `server/inference.go`, `desired/notifier.go`, `/agent/v1/desired` handler.
- Accept: API tests for create (validation errors aggregated, 404 cluster, 409 duplicate name, defaults applied, URL format), list/get, delete (202 and phase Deleting). Long-poll tests: returns immediately when behind; blocks then returns on create; returns 204 after the timeout (make the timeout injectable for tests); the desired state excludes deleting endpoints.

**T14: Agent sync (apply + prune)**
- Files: `internal/agent/sync/{poller,apply,prune}.go`.
- Accept: unit tests for `planPrune` and the kind/namespace guard (rejects a ConfigMap and the wrong namespace). The poller test uses an httptest hub sequence (200 → 204 → 200) and verifies `lastApplied` only advances on success. A real apply is verified in e2e.

**T15: Endpoint status computation + ingest**
- Files: `internal/agent/status/compute.go` (pure), reporter now includes endpoints and `presentEndpointIds`, and `internal/hub/status/ingest.go`.
- Accept: table tests for every row of §9.6. Ingest tests for phase-change events, deletion completion (hard delete only when absent and revision applied), and apply_error events.

**T16: Inference proxy**
- Files: `internal/hub/proxy/inference.go`.
- Accept: integration test (extend the tunnel test) with the endpoint row set Ready and the agent `/svc` pointed at the mockllm handler in-process. Non-stream and stream calls through `/ep/{id}/v1/...` work. Not Ready → 503 `endpoint_not_ready`. Unknown → 404.

**T17: hubctl inference + runtime commands**
- Accept: CLI tests against an httptest hub for deploy (flags → request body, `--env K=V` parsing, `--wait` polling), list, get by `cluster/name`, delete, url.

### Milestone D: Portal & web shell

**T18: Web shell backend**
- Files: `internal/hub/shell/shell.go`, route.
- Accept: integration test (unix-only, skip on Windows) with the shell bin dir set to a temp dir containing a fake `kubectl` script that prints `hub-workloads`. Connect via WS, send `kubectl get ns\r`, expect output. Resize message accepted. Closing the WS kills the process group and removes the temp dir. The session limit returns 429. The idle timeout closes the session (injectable duration).

**T19: Portal scaffold**
- Files: Vite + React + TS + Tailwind + shadcn setup, router, layout, API client (`fetch` wrapper returning typed data, throwing `APIError`), TanStack Query provider, tygo config + `make gen`.
- Accept: `npm run build` outputs to `portal/dist`. The hub serves it. `npm run typecheck` and `lint` pass. The generated types compile.

**T20: Clusters pages**
- Accept: manual checklist in the PR description (add cluster flow shows the command, flips to Connected after running it on kind, detail tabs render, delete works). Component tests are optional.

**T21: Inference pages + Try it**
- Accept: deploy a mock endpoint from the UI, watch it reach Ready, Try it streams tokens, the curl example copied into a terminal works, delete works.

**T22: Terminal UI**
- Accept: in the portal, `kubectl get pods -A`, `kubectl -n hub-workloads logs -f deploy/inf-echo` (streams, Ctrl-C works), `kubectl -n kube-system exec -it <coredns pod> -- ls` (or a busybox pod you run) works, resizing the window reflows output. Also verify `port-forward` via `hubctl kubectl`.

### Milestone E: Packaging & end-to-end

**T23: Dockerfiles**
- `hub.Dockerfile`: multi-stage (node build portal → go build → `debian:bookworm-slim` with `bash`, `ca-certificates`, pinned `kubectl` copied into `/opt/hub-shell/bin/kubectl`). Non-root user, `HUB_LISTEN_ADDR=0.0.0.0:8080`, `HUB_DATA_DIR=/data`, `VOLUME /data`.
- `agent.Dockerfile`, `mockllm.Dockerfile`: go build `CGO_ENABLED=0` → distroless static nonroot. Binaries live at `/agent` and `/mockllm` (the e2e `exec` step calls `/mockllm --version`). The mock Deployment's container `command` is `["/mockllm"]`, so the runtime args from §8.1 apply.
- Accept: `make images` works for amd64 and arm64 (buildx). Images run locally (`docker run hub:dev` serves the portal).

**T24: Dev scripts + e2e**
- Files: `scripts/dev-up.sh`, `dev-down.sh`, `e2e.sh` (§11.4), `e2e-llamacpp.sh` (same flow with runtime `llamacpp` and the default model hint, timeout 15 min, not in CI), `deploy/kind/dev-edge-1.yaml`.
- Accept: `make demo` passes locally twice in a row (idempotent dev-up/down).

**T25: CI e2e + docs**
- CI job (on push to main and PRs): set up Go, Node, kind. Run `make demo`. Upload hub and agent logs as artifacts on failure.
- README: quickstart (`make demo`, then `make dev-up` + open http://localhost:8080), connecting a real cluster (tunnel URL note), security warning, troubleshooting (DNS fallback, model download times, GPUs require the NVIDIA device plugin / GPU Operator on the cluster).
- Accept: CI green, including e2e.

---

## 13. `AGENTS.md` (create in T01, verbatim then extend)

```markdown
# Rules for AI agents working in this repo

- Source of truth for MVP-1: docs/09-mvp1-build-spec.md + docs/10-mvp1-auth-spec.md (copy both into this repo's docs/; 10 wins on conflict). Follow its task order.
- Auth is specified in docs/10-mvp1-auth-spec.md (copy it too). Build exactly that: local + LDAP providers, sessions, API tokens, 3 roles, impersonation. No OIDC/SAML/MFA, TLS termination inside the hub, Helm, multi-tenancy or metering in MVP-1.
- HTTPS everywhere (doc 11 §2.5). Never disable certificate verification or add an --insecure flag; plain http only inside Go tests via the explicit ALLOW_INSECURE options.
- Never log passwords, session IDs, API tokens or the LDAP bind password. Always escape LDAP filter input with ldap.EscapeFilter and reject empty passwords.
- Authorization checks live only in the route middleware (authz.Can), never inside handlers.
- Allowed dependencies are listed in the spec §3. Anything else needs an ADR in docs/adr/.
- Pin every version (Go modules, images, tools). No `latest`.
- Every change: tests + `make test` green + one commit per task ("T07: ...").
- Keep code simple: stdlib first, small files, explicit error wrapping with %w, log/slog for logs.
- No global mutable state except the tunnel registry and notifier, both injected.
- Don't use http.Server WriteTimeout (breaks streaming). Always FlushInterval: -1 on proxies.
- The agent must only ever apply Deployments and Services in hub-workloads.
- Never commit secrets, tokens or kubeconfigs. Tests use generated values.
- If the spec is ambiguous about behaviour, API or data model: stop and ask the human.
```

---

## 14. Pitfalls checklist (read before T07, T08, T16, T18)

| Pitfall | What to do |
|---|---|
| WebSocket read limit too small for yamux frames | Raise it with `SetReadLimit` on both sides |
| WS context tied to the HTTP request | On the hub, keep the handler blocked until the session closes; on the agent, use a long-lived context |
| Proxies buffering SSE / watch / logs | `FlushInterval: -1`. No gzip middleware on proxied routes |
| `WriteTimeout` killing streams | Don't set it. Use `ReadHeaderTimeout` only |
| Upgrade (exec/port-forward) failing | Hub: plain `http.Transport` + `ReverseProxy` (handles 101). Agent: kubectl's `UpgradeAwareHandler` pattern with `UpgradeTransport` set |
| Stale transport after reconnect | Cache the transport per session object and drop it when the session closes |
| Path prefix lost or doubled | Unit-test every rewrite (`/k8s/{id}/...`, `/ep/{id}/...`, `/svc/...`) |
| SSA errors "apiVersion/kind not set" | Rendered objects must include TypeMeta |
| Pruning someone else's objects | Only list with `hub.local/managed=true` in `hub-workloads` |
| Revision race (create endpoint while agent polling) | Bump the revision in the same transaction as the write, notify *after* commit |
| Long model downloads look like failures | Startup probe 30 min; phase stays `Deploying` with a helpful message |
| kind has no GPUs | vLLM endpoints become `Failed: Unschedulable` on kind; this is expected and tested |
| macOS ships bash 3.2 | `--restricted` works on 3.2. Don't rely on bash 4+ features in the shell setup |
| Gateway buffering SSE / watch / logs | **[REPOS]** Caddy `reverse_proxy` with `flush_interval -1` for hub routes (doc 11 §2.2) |

---

## 15. After MVP-1 (not now)

In rough priority order:
1. OIDC / SAML providers, MFA, SCIM, and per-endpoint API keys on `/ep/*` (doc 10 §18).
2. Per-session sandbox shells so non-admins can use the web terminal (doc 10 §18).
3. Agent mTLS certs instead of a static token.
4. Endpoint updates (scale replicas, change model) instead of delete + recreate.
5. Token metering on the `/ep` proxy (count usage from the OpenAI `usage` field), toward usage-based quotas and billing.
6. Persistent model cache (PVC) and cluster-native exposure (Ingress / Gateway API).
7. Postgres, multi-replica hub, the stream-owner lookup.
