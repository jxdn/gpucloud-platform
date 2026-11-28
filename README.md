# gpucloud-platform

[![ci](https://github.com/jxdn/gpucloud-platform/actions/workflows/ci.yaml/badge.svg)](https://github.com/jxdn/gpucloud-platform/actions/workflows/ci.yaml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

Runs NUS-IT GPU Cloud end to end: deployment, dev environment, e2e tests, version pins, specs and decision records.

> **Status: pre-alpha.** Under construction, not for production use.

Part of **NUS-IT GPU Cloud**: a self-hosted control plane that connects Kubernetes clusters, deploys and exposes LLM inference endpoints (OpenAI-compatible), and gives you kubectl from a web portal or CLI.
Start at [gpucloud-platform](https://github.com/jxdn/gpucloud-platform).

## What it does

| Capability | Result |
|---|---|
| Connect a Kubernetes cluster | Run one `kubectl apply` on any cluster with outbound HTTPS; it shows up as Connected |
| Deploy inference | Pick a cluster, runtime (vLLM on GPU, llama.cpp on CPU), model and replicas |
| Expose inference | Every endpoint gets an OpenAI-compatible URL on the hub, with streaming, even when the cluster has no ingress |
| kubectl | A web terminal per cluster, plus `hubctl kubectl` / `hubctl kubeconfig` |
| Auth | Static admin first, then local users + AD/LDAP, roles, API tokens; kubectl runs as the user via Kubernetes impersonation |

## Repositories

| Repo | Purpose |
|---|---|
| [gpucloud-api](https://github.com/jxdn/gpucloud-api) | Shared contract for NUS-IT GPU Cloud: JSON API types, validation, IDs, version info, and the hub-agent tunnel library. |
| [gpucloud-hub](https://github.com/jxdn/gpucloud-hub) | Control plane for NUS-IT GPU Cloud: REST API, auth, state store, workload rendering, cluster and inference proxies, web terminal. |
| [gpucloud-agent](https://github.com/jxdn/gpucloud-agent) | In-cluster agent for NUS-IT GPU Cloud (outbound tunnel, apply and status), plus mockllm, a tiny OpenAI-compatible test server. |
| [gpucloud-cli](https://github.com/jxdn/gpucloud-cli) | hubctl, the command-line client for NUS-IT GPU Cloud. |
| [gpucloud-portal](https://github.com/jxdn/gpucloud-portal) | Web portal for NUS-IT GPU Cloud (React + Vite + TypeScript). |
| [gpucloud-platform](https://github.com/jxdn/gpucloud-platform) | Runs NUS-IT GPU Cloud end to end: deployment, dev environment, e2e tests, version pins, specs and decision records. |

## Getting started (development)

```bash
mkdir -p ~/gpucloud && cd ~/gpucloud
git clone https://github.com/jxdn/gpucloud-platform.git
make -C gpucloud-platform workspace   # clones the other repos, writes go.work
```

Requirements: Docker, Go (the toolchain in each `go.mod` is fetched automatically), Node 26+, kind, kubectl, golangci-lint.

## Local dev environment and e2e

Needs Docker (4 CPUs and 8 GiB are enough), kind, kubectl, jq, openssl, python3 and Go; the six repos side by side
(`make workspace`).

```bash
make dev-up      # kind cluster edge-1 + gateway + hub + portal; builds the images and bin/hubctl
make e2e         # the acceptance test against it (about 2.5 minutes)
make dev-down    # remove it all (PURGE=1 also forgets the dev CA and admin password)
make demo        # dev-up, e2e, dev-down (KEEP=1 keeps it running)
```

Then open **https://localhost:8443** and sign in as `admin` with the password in `.dev/admin-password`. The browser
warns about the dev certificate until you run `make trust-ca` (adds `.dev/ca.pem` to your login keychain; macOS asks
for your password). hubctl and kubectl through the hub:

```bash
bin/hubctl login --hub https://localhost:8443 --ca-file .dev/ca.pem --username admin --password-stdin < .dev/admin-password
bin/hubctl kubectl edge-1 -- get pods
```

Everything runs on HTTPS through the gateway: the agent in kind dials `https://gateway:8443` and trusts the dev CA
from its install Secret. Generated secrets stay in `.dev/` (gitignored, mode 0600). `BUILD_REF=HEAD make dev-up`
builds the images from each repo's last commit instead of the working tree; `SKIP_BUILD=1` reuses the images you have.
`make e2e-llamacpp` runs the same flow with llama.cpp and a real model on CPU (first run up to 15 minutes, not in CI).
For a single VM see [`deploy/compose/`](deploy/compose/compose.yaml).

## Roadmap

Milestones from [spec 09 §12](docs/specs/09-mvp1-build-spec.md): **A** foundation · **B** connectivity · **C** inference · **D** portal and web shell · **E** packaging and end-to-end. Auth tasks (spec 10) are interleaved.

## Security notes

- HTTPS everywhere, including local development; the gateway terminates TLS (spec 11 §2.5).
- The web terminal is admin-only: it runs restricted bash on the hub host, which is not a sandbox.
- kubectl through the hub runs as the signed-in user via Kubernetes impersonation; the agent has no cluster-admin.

## Docs

- [Specs](docs/specs/): 09 build spec, 10 auth, 11 repo structure
- [Decision records](docs/adr/)


## License

Apache License 2.0. See [LICENSE](LICENSE).
