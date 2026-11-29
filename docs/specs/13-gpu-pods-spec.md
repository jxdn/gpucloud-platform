# 13. GPU Pods: plan and build spec (core feature)

Status: **approved 2026-11-29.** The user said "please go with the pod", added a new platform role **user** (§1.1), and limited pods to **four GPU models: A40, H100, H200, B200** (§1.2). Decisions are in §9. The user asked for a "pod" service like the Create page of public GPU marketplaces: pick a GPU offer with filters (disk size, CUDA version, GPU model), pick a template or image, and get a GPU container you can open in a terminal or Jupyter. It builds on spec 09 (hub, agent, desired state, kube proxy, web terminal) and doc 10 (auth). Owner: the "GPU Pods" sidebar chat.

## 1. What a user gets

1. **Offers page:** GPU capacity across all connected clusters, as filterable cards:
   - GPU model, VRAM, free / total GPUs, CUDA driver version, cluster, free disk.
   - Filters: GPU model, count, min VRAM, min CUDA version, min disk, cluster.
   - The URL keeps the filters, like `?diskMin=32&cudaMin=12.4`.
2. **Create pod:**
   - choose an offer, then a template (or a custom image if allowed);
   - GPU count, disk size (GiB), environment variables, ports to expose, an optional start command;
   - **Create**.
3. **My pods:** a list with status (Pending, Pulling, Running, Stopped, Failed), GPU, cluster, age and GPU-hours used.
4. **Pod detail:**
   - actions: **Open terminal** (browser, exec into the pod), **Logs**, **Events**, **Stop / Start / Destroy**;
   - connection info for the CLI.
5. **CLI:** `hubctl pod offers | create | list | get | exec | logs | port-forward | stop | start | delete`.
6. **Later phases:** a Jupyter or app link straight in the browser, SSH (VS Code Remote), quotas and GPU-hour reports.

### 1.1 The new `user` role (platform-wide, doc 10 §2)

`user` is the **end user**: someone who runs the apps the platform provides (pod templates) and calls models, without managing infrastructure. It is a fourth global role next to admin, operator and viewer.

| | viewer | **user** | operator | admin |
|---|:-:|:-:|:-:|:-:|
| See pod offers (free GPUs by model) | ✔ | ✔ | ✔ | ✔ |
| Create and manage **own** pods from templates | | ✔ | ✔ | ✔ |
| Custom images (only when the admin switch is on) | | | ✔ | ✔ |
| Call inference endpoints (`/ep/*`, Try it) | ✔ | ✔ | ✔ | ✔ |
| See clusters, inference endpoints, events | ✔ | own pod events only | ✔ | ✔ |
| Deploy / delete inference endpoints | | | ✔ | ✔ |
| kubectl through the hub | `view` in hub-workloads | **none** (403) | `edit` in hub-workloads | `cluster-admin` |
| Own token usage, own API tokens, own password | ✔ | ✔ | ✔ | ✔ |
| Everyone's pods, users, clusters, web terminal | | | | ✔ |

- The portal shows a `user` only what they use: Offers, My pods, Inference (call only), Usage, Tokens.
- `api.Roles` gains `RoleUser = "user"`; `KubeGroupForRole(user)` returns no group, and the hub refuses `/k8s/*` for it with 403 before reaching the cluster.
- The install manifest has no binding for users.
- The authz matrix test covers the new role on every route.
- Later, a vcluster per user (§7, P3) may give users their own kubectl.

### 1.2 GPU models

Pods offer only **A40, H100, H200 and B200**. The hub maps the NVIDIA GPU Feature Discovery `nvidia.com/gpu.product` value to one of these canonical names:
- by a case-insensitive prefix/contains match, e.g. `NVIDIA-H100-80GB-HBM3` → `H100`, and `NVIDIA-H200` → `H200`;
- the GPU Pods chat confirms the exact label values;
- nodes with any other GPU, or no label, are left out of offers;
- the pod's nodeSelector uses the node's exact label value.

**Minimum CUDA driver per model:** B200 (Blackwell) needs a driver that supports CUDA ≥ 12.8; the others ≥ 12.4. A template whose minimum is higher than the node's driver hides that offer. The list is a hub constant in phase 1; making it an admin setting is phase 2.

## 2. Principle: reuse what we have

This is where pods come from, in the platform we already have:

| Need | Reuse |
|---|---|
| Put a container on a GPU node | The **desired-state pipeline** (hub renders, agent applies with server-side apply and prunes), like inference endpoints. A pod = StatefulSet (1 replica) + PVC + Service |
| Know the GPUs | **NVIDIA GPU Feature Discovery** node labels: `nvidia.com/gpu.product`, `gpu.memory`, `cuda.driver.major/minor`, `gpu.count`, which the NVIDIA GPU Operator installs. The agent reads labels and node allocatable/allocated. A documented cluster requirement, no new code on the GPU side |
| Terminal in the browser | The existing xterm terminal + the hub's kube proxy (`pods/exec`), limited to the pod's owner |
| Logs, events, port-forward | The kube proxy (`pods/log`, `events`, `pods/portforward`) |
| Auth, roles, audit | Doc 10 as is (sessions, tokens, events) |

Open-source options considered:
- **JupyterHub / Kubeflow Notebooks:** only notebooks, a separate auth system, and one deployment per cluster. They don't fit "any image, any port, SSH".
- **Later add-ons:** OpenCost for GPU cost, Prometheus + DCGM exporter for GPU utilisation per pod.

## 3. Architecture

```
portal / hubctl ──> hub /api/v1/pods ──> store (pods table) ──> desired state rev ──> agent long-poll
                                                                                         │ SSA + prune
                       agent status report (pod phase, node, GPU, image pull, restarts) <┘
browser terminal ──> hub /api/v1/pods/{id}/exec (WebSocket) ──> tunnel ──> agent kube proxy ──> pods/exec
```

**Kubernetes objects per pod** (rendered by the hub, applied by the agent):
- **Namespace** `hub-pods`, or one per user (decision D1). Pod Security `baseline`, a default-deny NetworkPolicy plus allow-egress to the internet, and blocked egress to the cluster's internal ranges and the metadata IP.
- **PVC** `pod-<id>-data`: the requested size, from the default StorageClass or one the admin chose per cluster; mounted at `/workspace`.
- **StatefulSet** `pod-<id>`, 1 replica:
  - `resources.limits["nvidia.com/gpu"] = N`;
  - `nodeSelector nvidia.com/gpu.product = <model>`;
  - `runtimeClassName` if the cluster needs one;
  - `/dev/shm` as a memory emptyDir (PyTorch needs it);
  - `allowPrivilegeEscalation: false`, capabilities dropped (decision D5 on root);
  - `automountServiceAccountToken: false`;
  - labels `hub.local/managed`, `hub.local/pod-id` and `hub.local/owner`.
- **Service** `pod-<id>`: the exposed ports (ClusterIP). The hub reaches them through the tunnel.
- **Stop** = replicas 0; the PVC is kept, and GPU-hours stop counting. **Start** = replicas 1. **Destroy** = delete all, including the PVC (with a confirmation).

## 4. Agent changes (Agent engineer)

- **GPU inventory in the status report**, per node: name, Ready, GPU product, memory MiB, count, allocatable, allocated (the sum of `nvidia.com/gpu` requests of running pods), CUDA driver major.minor, and the driver version. Also the default StorageClass.
- **Pod status** for `hub.local/pod-id` objects:
  - phase: Pending (with reason: Unschedulable / insufficient GPU), PullingImage, Running, Stopped, Failed (CrashLoop / ImagePull / OOM);
  - node, start time, restart count, last termination reason.
- **RBAC:** the agent's Role in the pods namespace or namespaces: statefulsets, services, pvcs, networkpolicies, pods/exec, pods/log, pods/portforward. ClusterRole: nodes get/list and pods list (for allocation).
- **Testing without GPUs:** on kind, fake GPUs by patching node status capacity `nvidia.com/gpu: 4` and adding the GFD labels by hand. The e2e does this, and pods then schedule with a tiny CPU image.

## 5. Hub changes (Backend)

- **gpucloud-api types:** `GPUOffer`, `NodeGPU` in `ClusterStatus`, `PodTemplate`, `CreatePodRequest`, `Pod`, `PodPhase`, plus validation:
  - GPU count 1–8;
  - disk 10–2048 GiB;
  - ports 1–65535, at most 10;
  - env at most 50;
  - image reference format;
  - the start command.
- **Store:** a `pods` table (id `pod-…`, owner, cluster, template or image, gpu model + count, disk, env, ports, command, desired state running|stopped, phase, timestamps) and a GPU-hours ledger (start/stop intervals) for later reports.
- **Offers:** computed from the latest status of connected clusters, grouping nodes by (cluster, GPU product, memory, CUDA). Free GPUs = allocatable − allocated, minus pending hub pods.
- **Templates:** a catalog like the runtimes one:
  - `cuda-base`, `pytorch`, `jupyter-pytorch` (Jupyter on 8888, token in env), `vllm` (dev), `custom`;
  - pinned tag@digest per ADR 0002;
  - each states its minimum CUDA version, so offers below it are hidden.
- **API:**
  - `GET /api/v1/pods/offers` (filters), `GET /api/v1/pods/templates`;
  - `POST /api/v1/pods`, `GET /api/v1/pods`, `GET /api/v1/pods/{id}`, `POST /api/v1/pods/{id}/stop`, `/start`, `DELETE /api/v1/pods/{id}`;
  - `GET /api/v1/pods/{id}/logs` (stream);
  - `GET /api/v1/pods/{id}/exec` (WebSocket, same frame protocol as the web shell, but an exec into the pod, not the hub's rbash).
- **Access rules:**
  - users see and act on their own pods;
  - admins see everyone's;
  - exec, logs and port-forward only by the owner or an admin;
  - who may create pods depends on decision D2.
- **Desired state:** pods are rendered next to inference endpoints, in the same revision and prune scheme.
- **Events:** `pod.created`, `pod.started`, `pod.stopped`, `pod.deleted` and `pod.failed`.

## 6. Portal (Frontend) and CLI (Backend)

- **Portal:** Offers page (filter bar + cards, URL keeps filters), Create pod form, My pods list, Pod detail (status, terminal tab with xterm, logs tab, events, actions), and the admin's All pods view.
- **CLI:** the `hubctl pod` commands from §1; `port-forward` goes through the hub's kube proxy (owner only), so Jupyter works at `localhost:8888` in phase 1.

## 7. Phases

| Phase | Content |
|---|---|
| **P1 (MVP)** | GPU inventory, offers with filters, templates, create, stop, start, destroy, status, browser terminal, logs, events, `hubctl pod` incl. port-forward, GPU-hour ledger (recorded, not yet shown), fake-GPU e2e on kind, docs |
| **P2** | Browser links to pod HTTP ports (Jupyter, ComfyUI, etc.) on per-pod subdomains `p-<id>.<host>` with their own origin (needs a wildcard certificate: on-demand TLS or the internal CA), SSH via `hubctl pod ssh` / VS Code ProxyCommand, GPU-hour usage page, per-user quotas (max GPUs, max pods, max disk), idle auto-stop |
| **P3** | Prices per GPU model and cost reports (or the OpenCost add-on), GPU utilisation per pod (DCGM add-on), snapshots / save as template, scheduling across clusters automatically ("any cluster"), reservations, **a vcluster per user** (add-on, ADR 0004: the user's own virtual Kubernetes inside their `hub-u-<id>` namespace, with kubectl through the hub; the user plans to add this later) |

## 8. Tasks for P1

| Task | Chat | Repos |
|---|---|---|
| P1-0 | Backend + Frontend | The `user` role (§1.1): gpucloud-api `RoleUser` (tag v0.8.0), hub authz matrix and `/k8s` 403, doc 10 §2; portal navigation by role; `hubctl user create --role user`. Comes first, since it doesn't wait on the GPU research |
| P1-1 | GPU Pods (design owner) + Backend | gpucloud-api: pod types and validation; tag v0.9.0 |
| P1-2 | Agent engineer | agent: GPU inventory, pod status, RBAC in the install manifest |
| P1-3 | Backend | hub: store, offers, templates, API, desired-state render, events, authz |
| P1-4 | Backend | hub: exec WebSocket and logs stream for pods |
| P1-5 | Frontend | portal: offers, create, my pods, detail with terminal and logs |
| P1-6 | Backend | cli: `hubctl pod …` |
| P1-7 | Tester | e2e with fake GPUs on kind; docs; real-GPU check on staging |

The GPU Pods chat owns this spec: it answers questions from the role chats, keeps the plan current, and reviews each task against it. The main session still commits.

## 9. Decisions (made 2026-11-29)

| # | Question | Decision |
|---|---|---|
| D1 | Namespaces | **One per user**, `hub-u-<id>`, created by the agent from desired state. Later it maps to per-team namespaces and to a vcluster per user |
| D2 | Who may create pods | **user, operator and admin** (each manages their own); viewers only see offers |
| D3 | Images | **Templates** (the apps we provide). Custom images only for operators and admins, and only when the admin switch is on |
| D4 | Disk | **Persistent PVC**; destroy deletes it |
| D5 | Root in the container | **Allowed**, with privilege escalation off, capabilities dropped, no host access and no service-account token. Documented as not a hard sandbox |
| D6 | GPU clusters | **NVIDIA GPU Operator** required (device plugin + GFD labels) |
| D7 | Admin access to a user's pod | Admins can open the terminal, logs and port-forward on any pod. Each use is recorded as an event (`pod.admin_access`) that the owner sees |
| D8 | User deleted or disabled | Their pods are **stopped** (GPUs freed, disk kept) and shown to admins as orphaned; admins destroy them |
| D9 | GPU models | **A40, H100, H200, B200** only (§1.2) |
