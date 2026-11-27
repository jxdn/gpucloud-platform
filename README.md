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
