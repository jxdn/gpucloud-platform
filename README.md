# gpucloud-platform

[![ci](https://github.com/jxdn/gpucloud-platform/actions/workflows/ci.yaml/badge.svg)](https://github.com/jxdn/gpucloud-platform/actions/workflows/ci.yaml)
[![e2e](https://github.com/jxdn/gpucloud-platform/actions/workflows/e2e.yaml/badge.svg)](https://github.com/jxdn/gpucloud-platform/actions/workflows/e2e.yaml)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

Runs NUS-IT GPU Cloud end to end: deployment, dev environment, e2e tests, version pins, specs and decision records.

> **Status: pre-alpha.** Under construction, not for production use.

Part of **NUS-IT GPU Cloud**: a self-hosted control plane that connects Kubernetes clusters, deploys and exposes LLM inference endpoints (OpenAI-compatible), and gives you kubectl from a web portal or CLI.
This repo is where it all comes together: **install it** on a server with one command
([install guide](docs/install.md)) or inside a Kubernetes cluster ([Kubernetes guide](docs/install-kubernetes.md)),
or try it on a laptop with the [quickstart](#quickstart).

## Install

On a Linux VM (or a Mac) with Docker and Compose v2:

```bash
mkdir -p ~/gpucloud && cd ~/gpucloud
git clone https://github.com/jxdn/gpucloud-platform.git
make -C gpucloud-platform workspace                  # the source, for --local-images
gpucloud-platform/deploy/install.sh --local-images   # asks for the host name, then starts everything
```

It proposes `<this-ip>.sslip.io` as the hub's name, uses its own CA (or Let's Encrypt with `--tls acme`, or your
certificate), starts gateway, hub and portal with Docker Compose (plus token metering with the LiteLLM add-on, ADR 0004), and prints the URL, where the admin password is and
the CA fingerprint. Safe to re-run. `--local-images` builds the images from source until releases are published.
[docs/install.md](docs/install.md) covers trusting the CA, hubctl, connecting clusters, a first model, upgrades,
backups and uninstalling.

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

## Quickstart

On a Mac or Linux machine with Docker (4 CPUs and 8 GiB for Docker are enough), Go, kind, kubectl, jq, openssl and
python3:

```bash
mkdir -p ~/gpucloud && cd ~/gpucloud
git clone https://github.com/jxdn/gpucloud-platform.git
make -C gpucloud-platform workspace     # clones the other five repos next to it, writes go.work
cd gpucloud-platform
make demo                               # dev-up, the e2e test, dev-down: ends with "MVP-1 DEMO PASSED"
```

`make demo` builds every image and `hubctl` from the repos next to it, creates a kind cluster `dev-edge-1`, starts the
gateway, hub and portal, connects the cluster, deploys a mock model, calls it through the hub (plain and streaming),
runs kubectl through the hub, checks the viewer, operator and admin roles, and removes everything again. The first run
takes 5 to 10 minutes (image builds and the kind node image); later runs about 2.5 minutes.

To keep it running and use it:

```bash
make dev-up                             # about 30 s once the images are built
```

Open **https://localhost:8443** and sign in as `admin` with the password in `.dev/admin-password`.

The browser warns about the certificate, because the gateway uses its own dev CA. Either click through the warning, or
trust the CA once with

```bash
make trust-ca
```

which adds `.dev/ca.pem` to your macOS login keychain. **Run it yourself**: macOS asks for your password, so no script
does it. Firefox has its own certificate store (import `.dev/ca.pem` there). Undo it in Keychain Access ("Caddy Local
Authority").

hubctl and kubectl through the hub:

```bash
bin/hubctl login --hub https://localhost:8443 --ca-file .dev/ca.pem --username admin --password-stdin < .dev/admin-password
bin/hubctl inference deploy echo --cluster dev-edge-1 --runtime mock --model test --wait
bin/hubctl kubectl dev-edge-1 -- get pods
```

| Command | Does |
|---|---|
| `make dev-up` | kind cluster `dev-edge-1` + gateway + hub + portal + the LiteLLM metering add-on. Re-running keeps the cluster, data and CA |
| `make e2e` | the acceptance test against a running dev-up (`scripts/e2e.sh`), with the token metering checks when the add-on is on |
| `make e2e-llamacpp` | the same flow with llama.cpp and a real model on CPU (first run up to 15 minutes; not in CI) |
| `make e2e-pods` | GPU pods (spec 13) on `dev-edge-1` with fake GPUs: offers, create, exec, logs, port-forward, isolation, stop/start, orphaning (`scripts/e2e-pods.sh`) |
| `make dev-down` | removes it all. `PURGE=1` also forgets the dev CA, the admin password and the add-on's secrets |
| `make demo` | dev-up, e2e, dev-down. `KEEP=1` keeps it running |
| `make trust-ca` | trusts the dev CA in your macOS keychain (asks for your password) |

Options for `make dev-up`: `BUILD_REF=HEAD` builds from each repo's last commit instead of the working tree;
`SKIP_BUILD=1` reuses the images you already have; `DEV_LITELLM=0` leaves out the LiteLLM add-on, so the hub runs as
in MVP-1 without token metering (ADR 0004). Generated secrets (admin password, add-on keys, kubeconfig, logins) live in
`.dev/`, which is gitignored and private to you (mode 0600). The kind cluster's own kubeconfig is
`.dev/kind-dev-edge-1.kubeconfig`; your `~/.kube/config` is not changed.

### How the dev environment fits together

```
browser, hubctl ──https://localhost:8443──┐
                                          ▼
                     gateway (Caddy, dev CA) ──▶ hub:8080   (/api, /agent, /k8s, /ep, /ca.pem)
                                          │  └─▶ portal:80 (everything else)
agent in kind ──https://gateway:8443──────┘
```

All of them share the Docker network `kind`. TLS ends at the gateway; the hub and portal speak plain HTTP inside that
network only. The agent trusts the dev CA through `HUB_CA_PEM` in its install Secret.

## Connecting a real cluster

The cluster needs outbound HTTPS to the hub's agent URL (`HUB_AGENT_URL`); nothing has to reach the cluster.

**Recommended: install the hub on a VM** that the cluster can reach, with `deploy/install.sh`
([install guide](docs/install.md)). Then, in the portal, **Add cluster** (or `hubctl cluster add <name>`) and run the
install command it shows against your cluster:

```bash
curl -fsSL --cacert gpucloud-ca.pem '<install URL>' | kubectl apply -f -
```

(With a private CA, download it first with the portal's **Download CA** button and compare the SHA-256 fingerprint.
Details, including a kind cluster on the hub machine: [install guide §6](docs/install.md#6-connect-a-cluster).)

**From a laptop running `make dev-up`**: a real cluster can't reach `localhost` or the Docker network, so expose the
gateway through a tunnel service (for example cloudflared or ngrok) that gives you a public `https://` URL and
forwards to `https://localhost:8443`, verifying it with `.dev/ca.pem` (cloudflared: `--origin-ca-pool .dev/ca.pem
--origin-server-name localhost --http-host-header localhost:8443`). Then point new agents at the tunnel:

```bash
DEV_AGENT_URL=https://<your-tunnel-host> make dev-up
```

Browsers and hubctl keep using `https://localhost:8443`. Only clusters you add afterwards get the tunnel URL in their
install Secret. This path is not covered by CI.

GPU clusters: the hub schedules GPUs as `nvidia.com/gpu`, so install the NVIDIA device plugin or the NVIDIA GPU
Operator on the cluster first. Without it, vLLM endpoints stay `Failed: Unschedulable`.

## Security notes

- On first start the hub creates a local `admin` user. Its password is `HUB_BOOTSTRAP_ADMIN_PASSWORD` (`make dev-up`
  and `deploy/install.sh` generate one and keep it in a mode-0600 file), or a generated one printed once in the hub
  log, which must be changed at first login.
- **HTTPS everywhere, including local dev.** The gateway terminates TLS: Let's Encrypt, a certificate from your
  organisation, or its own internal CA (spec 11 §2.5). The hub refuses to start with `http://` URLs. With a private
  CA, download it from `/ca.pem` and check the fingerprint shown in the portal. Nothing here disables certificate
  checks; use `--cacert` / `--ca-file` instead. Use `ldaps://` (or StartTLS) for AD/LDAP when it arrives.
- The web terminal is admin-only: it runs restricted bash on the hub host, which is not a sandbox.
- kubectl through the hub runs as the signed-in user via Kubernetes impersonation: admin → `cluster-admin` on the
  whole cluster; operator → `edit` and viewer → `view`, both only in the `hub-workloads` namespace. The agent itself
  has no cluster-admin.
- **Pre-alpha.** Don't expose a hub to the internet with real users or data yet.

## Troubleshooting

| Problem | What to do |
|---|---|
| The cluster stays `Pending`, agent logs show DNS errors for `gateway` | Pods resolve `gateway` through the kind node's Docker DNS, which works with colima and is checked by the CI e2e job ([ADR 0003](docs/adr/0003-dev-environment.md)). If yours can't, use the gateway's IP: `ip=$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' gateway)`, then `DEV_GATEWAY_NAMES=$ip DEV_AGENT_URL=https://$ip:8443 make dev-up` and add the cluster again. The IP can change when the gateway container is recreated |
| Browser: "Your connection is not private" | Expected with the dev CA: `make trust-ca`, or click through |
| `x509: certificate signed by unknown authority` from hubctl or curl | Pass `--ca-file .dev/ca.pem` (hubctl) or `--cacert .dev/ca.pem` (curl) |
| llama.cpp endpoint stays `Deploying` for minutes | The first deploy pulls the llama.cpp image and downloads the model from Hugging Face (a few hundred MB each for the default 0.5B q4 model): about 5 minutes on a good connection, up to 15 on a slow one. The startup probe allows 30 minutes, and the phase message shows what it is doing. Bigger models take longer and need more memory than kind on a laptop has |
| vLLM endpoint `Failed: Unschedulable` | The cluster has no free `nvidia.com/gpu`: install the NVIDIA device plugin or GPU Operator, or deploy with `--gpus 0` on a CPU runtime. On kind this is expected (and tested) |
| `make e2e` fails with HTTP 429 | The hub limits logins to 5 per user per minute. e2e reuses the admin login and uses new viewer and operator names each run, so this needs several runs within a minute; wait a minute |
| A build fails in a repo you didn't touch | Another change in progress in that repo's working tree: `BUILD_REF=HEAD make dev-up` builds from the last commits |
| `dev-edge-1`'s kube-proxy fails with `too many open files` | Too many kind/k3d clusters for the Docker host's inotify limit (128 instances by default fits about two): raise `fs.inotify.max_user_instances`, see [docs/install.md troubleshooting](docs/install.md#troubleshooting), then `make dev-down` and `make dev-up` |
| `make dev-up` says Docker is not running | Start Docker Desktop or `colima start` |
| Port 8443 is in use | Stop what uses it; the dev gateway always listens on `127.0.0.1:8443` |

In CI (`.github/workflows/e2e.yaml`) a failed run uploads the gateway, hub, portal and agent logs as the `e2e-logs`
artifact.

## Roadmap

Milestones from [spec 09 §12](docs/specs/09-mvp1-build-spec.md): **A** foundation · **B** connectivity · **C** inference · **D** portal and web shell · **E** packaging and end-to-end. Auth tasks (spec 10) are interleaved.

## Docs

- [Install guide](docs/install.md): `deploy/install.sh`, CA trust, clusters, upgrades, backups
- GPU pods: [cluster requirements](docs/gpu-pods/cluster-requirements.md) (GPU Operator, NetworkPolicy, storage, pod settings, fake GPUs for testing) and the [security model](docs/gpu-pods/security-model.md)
- [Specs](docs/specs/): 09 build spec, 10 auth, 11 repo structure
- [Decision records](docs/adr/)
- [Version pins](versions.env) and [ADR 0002](docs/adr/0002-pinned-versions.md)


## License

Apache License 2.0. See [LICENSE](LICENSE).
