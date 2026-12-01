# 13. GPU Pods: plan and build spec (core feature)

Status: **approved 2026-11-29.** Pods are limited to **four GPU models: A40, H100, H200, B200** (§1.2), and a new platform role **user** (§1.1) is added. Decisions are in §9.

Goal: a "pod" service like the Create page of public GPU marketplaces. Pick a GPU offer with filters (disk size, CUDA version, GPU model), pick a template or image, and get a GPU container you can open in a terminal or Jupyter. It builds on spec 09 (hub, agent, desired state, kube proxy, web terminal) and doc 10 (auth, impersonation).

## 1. What a user gets

1. **Offers page:** GPU capacity across all connected clusters, as filterable cards.
   - Card: GPU model (A40, H100, H200, B200) and variant (e.g. `80GB HBM3`), VRAM, free / total GPUs, **up to N GPUs per pod**, CUDA (max the driver supports), driver version, CPU and RAM per GPU, cluster, max disk, a "disk is node-local" note, a "shared GPU" badge.
   - Filters: GPU model, GPU count, min VRAM, min CUDA, min disk, cluster. Sort by free GPUs, VRAM or CUDA.
   - The URL keeps the filters, e.g. `?model=H100&gpus=2&vramMin=40960&cudaMin=12.4&diskMin=32&cluster=c-…`.
2. **Create pod:**
   - Choose an offer, then a template (or a custom image: operators and admins only, when the admin switch is on). Templates below the offer's CUDA or VRAM are disabled, with the reason shown.
   - Fields: name, GPU count, disk size (GiB), environment variables, ports to expose, an optional command and args. The template supplies the defaults.
   - The portal shows the equivalent `hubctl pod create …` line.
   - **Create**.
3. **My pods:** a list with phase (Pending, Pulling, Running, Stopping, Stopped, Failed, Deleting), message, GPU, cluster, node, age and GPU-hours used.
4. **Pod detail:**
   - Actions: **Open terminal** (browser exec into the pod), **Logs** (follow), **Events**, **Stop / Start / Restart / Destroy**. Destroy asks the user to type the pod name.
   - Connection info: `hubctl pod exec|port-forward` lines. For Jupyter templates, the token, shown only to the owner (and admins).
5. **CLI:** `hubctl pod offers | templates | create | list | get | exec | logs | port-forward | stop | start | restart | delete`.
6. **Later phases:** browser links to Jupyter and other apps, SSH and VS Code, quotas, GPU-hour reports, idle auto-stop, a vcluster per user (§7).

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
| kubectl through the hub (`/k8s/*`) | `view` in hub-workloads | **none** (403) | `edit` in hub-workloads | `cluster-admin` |
| Own pods: terminal, logs, port-forward (via `/api/v1/pods/{id}/…`) | | ✔ | ✔ | ✔ (any pod, D7) |
| Own token usage, own API tokens, own password | ✔ | ✔ | ✔ | ✔ |
| Everyone's pods, users, clusters, web terminal | | | | ✔ |

- The portal shows a `user` only what they use: Offers, My pods, Inference (call only), Usage, Tokens.
- `api.Roles` gains `RoleUser = "user"` (api v0.8.0). `KubeGroupForRole(user)` stays `""`, and the hub refuses `/k8s/*` for `user` with 403 before reaching the cluster.
- api v0.9.0 adds `KubeGroupUsers = "hub:users"` and `PodIdentityGroup(role)`: the same as `KubeGroupForRole`, except that `user` gets `hub:users`. Only the hub's pod endpoints (§5.5) use it. The group is bound to nothing cluster-wide.
- The agent's identity check (doc 10 §9.2) accepts `hub:users` as a fourth group (`api.AgentKubeGroups()`).
- The install manifest binds no cluster-wide role to `hub:users`. Pod access comes only from the per-namespace RoleBinding (§3.1).
- The authz matrix test covers the new role on every route.
- Later, a vcluster per user (§7, P3) may give users their own kubectl.

### 1.2 GPU models

Pods offer only **A40, H100, H200 and B200**.

The GFD `nvidia.com/gpu.product` value is the NVML device name, sanitised. Per GFD source (`k8s-device-plugin` `internal/lm/resource.go`, `sanitise`), characters outside `[A-Za-z0-9-_. ]` are removed and runs of whitespace become `-`. `-SHARED` is appended when the GPU is shared and the resource isn't renamed. The values below are the expected NVML names. P1-7's staging check confirms them with `kubectl get nodes -L nvidia.com/gpu.product`. The first-token rule doesn't depend on the exact suffix. Examples:

| Model | Product labels (examples) |
|---|---|
| A40 | `NVIDIA-A40` |
| H100 | `NVIDIA-H100-80GB-HBM3` (SXM), `NVIDIA-H100-PCIe`, `NVIDIA-H100-NVL` |
| H200 | `NVIDIA-H200`, `NVIDIA-H200-NVL` |
| B200 | `NVIDIA-B200` |

**Matching rule** (hub constant, unit-tested with all the examples above and below):
1. Strip a leading `NVIDIA-` and a trailing `-SHARED`.
2. Exclude MIG slices: any value containing `-MIG-`. MIG is out of scope in P1, so a "H100" offer never turns out to be a 1g.10gb slice.
3. Split on `-`. The **first token** must equal `A40`, `H100`, `H200` or `B200`, ignoring case.

**Not** a substring match. `NVIDIA-RTX-A4000` contains "A40" and `NVIDIA-GH200-480GB` contains "H200", and both must be excluded. The remaining tokens are the variant shown on the card (`80GB HBM3`, `PCIe`, `NVL`).

- Nodes with any other GPU, or no label, are left out of offers.
- The pod's nodeSelector uses the node's **exact** label value.
- **Minimum CUDA (max version the node's driver supports) per model:** B200 (Blackwell) ≥ 12.8; A40, H100 and H200 ≥ 12.4. A node below its model's minimum, or below the template's minimum, isn't offered. The list is a hub constant in P1; making it an admin setting is P2.

## 2. Principle: reuse what we have

| Need | Reuse |
|---|---|
| Put a container on a GPU node | The **desired-state pipeline**: the hub renders, the agent applies with server-side apply and prunes, as for inference endpoints. A pod = StatefulSet (1 replica) + PVC + Service, in the owner's namespace |
| Know the GPUs | **NVIDIA GPU Feature Discovery** node labels, installed by the GPU Operator (§4.1). The agent reads the labels plus node allocatable and the GPUs pods have taken. A documented cluster requirement; no new code on the GPU side |
| Owner-only terminal, logs, port-forward | **Kubernetes RBAC + doc 10 impersonation**: a RoleBinding in the owner's namespace for their impersonated user, plus the hub's own check. Two independent checks |
| Terminal in the browser | The existing xterm terminal and frame protocol (spec 09 §10). Behind it is an exec into the pod, not the hub's rbash |
| Logs, events, port-forward | The tunnel + agent kube proxy (`pods/log`, `events`, `pods/portforward`), reached through pod-scoped hub endpoints |
| Auth, roles, audit | Doc 10 (sessions, tokens, events) + the `user` role (§1.1) |

Open-source options considered:
- **JupyterHub / Kubeflow Notebooks:** notebooks only, a separate auth system, and one deployment per cluster. They don't fit "any image, any port, SSH".
- **Later add-ons (ADR 0004):** OpenCost for GPU cost, Prometheus + DCGM exporter for GPU utilisation per pod, vcluster per user.

## 3. Architecture

```
portal / hubctl ──> hub /api/v1/pods ──> store (pods, pod_gpu_intervals) ──> desired state rev ──> agent long-poll
                                                                                                  │ SSA + prune (+ tombstones)
                     agent status report (inventory, storage classes, pod status, timestamps) <───┘
browser terminal / hubctl exec ─> hub /api/v1/pods/{id}/exec (WS)        ─┐
hubctl logs -f                 ─> hub /api/v1/pods/{id}/logs              ├─> tunnel ─> agent kube proxy (impersonates caller) ─> apiserver
hubctl port-forward            ─> hub /api/v1/pods/{id}/portforward (upg) ─┘      RBAC: owner's RoleBinding, or admin
```

### 3.1 Kubernetes objects

All objects are rendered by the hub and applied by the agent. Names use the pod ID (`pod-` + 10 base32 chars) as is: StatefulSet `pod-k3jax2m4pq`, PVC `pod-k3jax2m4pq-data`, Kubernetes pod `pod-k3jax2m4pq-0`. **Not** `pod-<id>` (that would give `pod-pod-…`).

Per **user who has pods on the cluster**:
- **Namespace `hub-<userId>`**, e.g. `hub-u-abcdefghij` (D1).
  - Labels: `hub.local/managed=true`, `hub.local/owner=<userId>`, `pod-security.kubernetes.io/enforce=baseline`, `pod-security.kubernetes.io/warn=restricted`.
- **RoleBinding `hub-pod-user`** → ClusterRole `hub-pod-user` (installed by the install manifest, §4.3).
  - Subject: User `hub:<provider>:<username>`, the exact identity the hub sends for this user (doc 10 §9.1).
- **NetworkPolicy `hub-pods-default`**:
  - `podSelector: {}`, policyTypes Ingress and Egress.
  - Ingress: only from namespace `hub-system`, for the agent's service proxy in P2. Exec and port-forward go apiserver → kubelet, so this policy doesn't affect them.
  - Egress, DNS: allow UDP/TCP 53 to `kube-system`.
  - Egress, internet: allow `0.0.0.0/0` except `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`, `169.254.0.0/16` (metadata).
  - Egress, internal: plus each CIDR in the cluster's `podEgressAllowCIDRs` (D10).

Per **pod**:
- **PVC `<podId>-data`**:
  - Size = disk GiB; RWO.
  - StorageClass: the cluster's pod setting, or the default class. If there is neither, the offer shows `unavailableReason` and create is refused.
  - Mounted at `/workspace`.
  - A separate object, not `volumeClaimTemplates`, so the hub controls its lifetime.
- **StatefulSet `<podId>`**, `serviceName: <podId>`:
  - Replicas: 1, or 0 when stopped.
  - Container `main`:
    - Image: from the template, or the custom image. `imagePullPolicy: IfNotPresent`.
    - Command and args: template or user values. Empty means the image's default.
    - Env: sorted by key, plus proxy env from the cluster's pod settings (D10).
    - Ports: as requested (TCP).
  - Resources:
    - `nvidia.com/gpu: N` in requests and limits.
    - CPU request = per-GPU share × N, with no CPU limit.
    - Memory request = limit = per-GPU share × N (§5.3).
    - `ephemeral-storage` limit: template value, default 50Gi. pip/conda installs outside `/workspace` then evict the pod instead of filling the node.
  - Scheduling and runtime:
    - `nodeSelector: {nvidia.com/gpu.product: <exact label value>}`.
    - Toleration `{key: nvidia.com/gpu, operator: Exists, effect: NoSchedule}`. The Operator adds no taint, but many admins and managed clouds do.
    - `runtimeClassName` only if the cluster's pod setting has one. GPU Operator 26.x injects GPUs via CDI without one.
  - Volumes:
    - `/workspace`: the PVC.
    - `/dev/shm`: emptyDir `medium: Memory`, `sizeLimit` = template value, default 50% of the memory limit. It counts against the memory limit.
  - Security (D5):
    - Container: `allowPrivilegeEscalation: false`, `capabilities.drop: [NET_RAW]` (keeps the runtime defaults), `seccompProfile: RuntimeDefault`. No `runAsNonRoot`, so the image's user applies (root allowed).
    - Pod: `fsGroup` from the template (e.g. 100 for Jupyter docker-stacks images), so a non-root image can write `/workspace`.
    - Pod: `automountServiceAccountToken: false`, `enableServiceLinks: false`, `terminationGracePeriodSeconds: 10`.
    - No probes: the user's process is opaque.
  - Labels on all pod objects and the pod template: `hub.local/managed=true`, `hub.local/pod-id`, `hub.local/owner`, `app.kubernetes.io/name=gpu-pod`, `app.kubernetes.io/managed-by=hub`.
  - Annotation `hub.local/spec-hash`.
- **Service `<podId>`**: ClusterIP with the requested ports. Rendered only if the pod has ports.

### 3.2 Lifecycle

- **Stop:** the StatefulSet is rendered with replicas 0. The PVC stays, and GPU time stops.
- **Start:** replicas 1. The pod may stay Pending until a GPU is free. With node-local storage (local-path, OpenEBS LocalPV, TopoLVM) it waits on **the node that holds the disk**, and the message says so.
- **Restart:** the hub asks the agent to delete the Kubernetes pod (`restartPodIds` in desired state). The StatefulSet recreates it on the same node, and the GPU is kept.
- **Destroy:** the hub stops rendering the StatefulSet, Service and PVC, and adds the PVC to the **tombstones** (§4.2). The namespace, RoleBinding and NetworkPolicy stay while the user has other pods on that cluster. A namespace tombstone removes them once the last pod is gone.
- **User deleted or disabled (D8):** the hub sets all their pods to desired `stopped` and lists them to admins as orphaned. Admins destroy them.
- Someone deleting the StatefulSet with kubectl: the agent re-applies it from desired state. The ledger shows a gap.
- On node failure, a StatefulSet pod with an RWO PVC stays Terminating until the node is removed or force-deleted (standard StatefulSet behaviour). Document it.

## 4. Agent changes (Agent engineer)

### 4.1 Inventory in the status report

**Per node:**

| Field | Source |
|---|---|
| name, Ready, unschedulable (cordoned) | the node object |
| GPU product, raw | `nvidia.com/gpu.product` |
| memory MiB | `nvidia.com/gpu.memory` |
| family | `nvidia.com/gpu.family` |
| compute major/minor | `nvidia.com/gpu.compute.major/minor` |
| **CUDA major/minor** (max the driver supports) | `nvidia.com/cuda.runtime-version.major/minor`. If missing, the deprecated `nvidia.com/cuda.runtime.major/minor`. **Not `cuda.driver.*`: in GFD that is the driver version (e.g. 550)** |
| driver version | `nvidia.com/cuda.driver-version.full`, else the deprecated `cuda.driver.major` `.minor` `.rev` joined with dots |
| sharing strategy, replicas | `nvidia.com/gpu.sharing-strategy`, `nvidia.com/gpu.replicas` |
| GPU allocatable | `status.allocatable["nvidia.com/gpu"]` |
| GPU allocated | sum of effective `nvidia.com/gpu` requests of pods with `spec.nodeName = node` and phase ∉ {Succeeded, Failed}. Effective = max(max init container, sum of app containers). One cluster-wide pod list (field selector `status.phase!=Succeeded,status.phase!=Failed`), grouped by node |
| CPU and memory allocatable | the node object |

- Nodes without the product label, or with 0 GPU allocatable, are reported without GPU fields. The cluster still counts them.
- The agent reports raw values. The model filter (§1.2) is the hub's job.
- **StorageClasses:** name, provisioner, default (annotation), volumeBindingMode, allowVolumeExpansion, and `nodeLocal`. `nodeLocal` = provisioner in a known list (`rancher.io/local-path`, `openebs.io/local`, `local.csi.openebs.io`, `topolvm.io`, `kubernetes.io/no-provisioner`, `lvm.csi.metal-stack.io`). It's a hint.
- `podsSupported: true` once the agent has this version and its RBAC check (a SelfSubjectAccessReview for `create namespaces`) passes.

### 4.2 Desired state, apply and prune

- `DesiredState` gains:
  - `namespaces []string`: the managed set. `namespace` stays `hub-workloads` for compatibility.
  - `deletePVCs []ObjectRef`, `deleteNamespaces []string`: tombstones.
  - `restartPods []RestartRef`. Each ref has a pod ID and the UID to replace, so a restart happens once.
- Tombstones and restarts are idempotent. The hub keeps them in desired state until the agent's status shows the object gone (or the UID changed).
- **Guard:** every object's namespace must be `hub-workloads` or match `^hub-u-[a-z2-7]{10}$`, and that namespace must be in `namespaces`. Namespace objects themselves must match the same pattern.
- Allowed kinds: Deployment and Service (as today), plus Namespace, StatefulSet, PersistentVolumeClaim, NetworkPolicy and RoleBinding. A RoleBinding may only reference ClusterRole `hub-pod-user`. Anything else is rejected.
- **Prune by absence:** only StatefulSets, Services, NetworkPolicies, RoleBindings (and Deployments), in managed namespaces, labelled `hub.local/managed=true`.
- **PVCs and Namespaces are never pruned by absence.** They are deleted only by tombstone. This guards users' disks against a restored or old hub DB, render bugs, and cluster-ID mix-ups.
- Order: namespaces first, then the rest. Deletions: StatefulSet before PVC. Namespace tombstones last, and only if no managed PVC remains in that namespace.
- `planPrune` and the tombstone planning stay pure functions with table tests.

### 4.3 RBAC in the install manifest

The manifest lives in gpucloud-hub `internal/install`. Changes:
- **ClusterRole `hub-pod-user`:**
  - `pods`: get, list, watch.
  - `pods/exec`, `pods/portforward`: create, get.
  - `pods/log`: get.
  - `events`: get, list, watch.
  - No create on workloads, so nobody bypasses the hub.
- **Agent ClusterRole additions:**
  - `namespaces`: get, list, create, patch, delete.
  - Cluster-wide: `statefulsets`, `services`, `persistentvolumeclaims`, `networkpolicies` and `rolebindings`, each with get, list, watch, create, patch, delete.
  - `pods`: get, list, watch, delete. Delete is for restarts.
  - `storageclasses`: get, list.
  - `bind` on `clusterroles` with resourceNames `hub-pod-user`.
  - The agent also holds the `hub-pod-user` rules itself.
  - Impersonate: groups gain `hub:users`.
  - RBAC can't scope by namespace prefix, so the agent guard (§4.2) is the control. Documented hardening: a ValidatingAdmissionPolicy limiting the agent SA to namespaces labelled `hub.local/managed=true`.
- No binding for `hub:users` (§1.1).
- **Upgrade note:** existing clusters must re-apply `install.yaml` to get the new RBAC. Until they do, the agent reports `podsSupported=false` and the hub hides their offers with "agent needs re-install".

### 4.4 Pod status

The agent reports status for every pod ID in the applied desired state, plus `presentPodIds` (`hub.local/pod-id` values on managed StatefulSets and PVCs) and `presentNamespaces` (existing managed `hub-u-*` namespaces). The hub drops a tombstone once the object is absent from these lists.

The phase comes from a pure function, `status/podphase.go`, with table tests for every row. Rules in order:

| Condition | Phase | Message |
|---|---|---|
| desired stopped, no pod object | `Stopped` | |
| desired stopped, pod still exists | `Stopping` | |
| StatefulSet not found | `Pending` | `creating` |
| PVC `Pending`, pod not scheduled, and a PVC event other than WaitForFirstConsumer | `Pending` | `waiting for disk: <event message>` |
| `PodScheduled=False`, reason `Unschedulable` | `Pending` | `waiting for a free GPU: <condition message>`. If the PVC has annotation `volume.kubernetes.io/selected-node`, add `(disk lives on node X)` |
| container waiting `InvalidImageName` or `CreateContainerConfigError` | `Failed` | `<reason>: <message>` (300 chars) |
| container waiting `ErrImagePull`/`ImagePullBackOff` for > 10 min since PodScheduled | `Failed` | `<reason>: <message>` |
| container waiting `ErrImagePull`/`ImagePullBackOff` (shorter), or `ContainerCreating` | `Pulling` | `pulling image (started 3m ago)`, or `retrying: <message>`. Images are 5–15 GB, and transient pull timeouts happen (seen in the prototype), so **don't fail on the first ErrImagePull** |
| `CrashLoopBackOff` and restartCount ≥ 3 | `Failed` | `CrashLoopBackOff: <last termination reason / exit code>`, e.g. `OOMKilled`. The GPU is still held: the message tells the user to Stop |
| container running | `Running` | empty |
| otherwise | `Pending` | the first notable state |

Each pod status also carries:
- node;
- the Kubernetes pod's UID;
- `scheduledAt` (PodScheduled `lastTransitionTime`);
- `runningAt` (container `state.running.startedAt`);
- `endedAt` (when the pod is terminating or terminated);
- restart count and last termination reason.

### 4.5 Testing without GPUs (proven in the prototype)

- On kind, patch node status `capacity` and `allocatable` `nvidia.com/gpu: "4"` (JSON patch, `kubectl patch node --subresource=status`), then add the GFD labels by hand: product `NVIDIA-H100-80GB-HBM3`, `cuda.runtime-version.major/minor`, and so on. The exact commands are in the research notes.
- The fake capacity survives kubelet status updates and a kubelet restart.
- Pods run a side-loaded tiny image (`kind load docker-image`, `IfNotPresent`) with `sleep infinity`, through the hidden `mock` template. Pulls from Docker Hub inside kind timed out locally.
- A second fake node, or a label with a non-offered model (e.g. `NVIDIA-RTX-A4000`), tests the model filter.

## 5. Hub changes (Backend)

### 5.1 gpucloud-api types (P1-1, tag v0.9.0)

The names below are binding. The field lists are a minimum.

**Inventory and offers:**
- `NodeInventory`: name, ready, unschedulable, gpuProduct, gpuMemoryMiB, gpuFamily, computeMajor, computeMinor, cudaMajor, cudaMinor, driverVersion, sharingStrategy, gpuReplicas, gpuAllocatable, gpuAllocated, cpuAllocatableMilli, memoryAllocatableBytes.
- `StorageClassInfo`: name, provisioner, default, volumeBindingMode, allowVolumeExpansion, nodeLocal.
- `AgentStatus` gains:
  - `podsSupported bool`;
  - `nodes []NodeInventory`;
  - `storageClasses []StorageClassInfo`;
  - `pods []PodStatus`;
  - `presentPodIds []string`;
  - `presentNamespaces []string`.
- `GPUModel` constants: A40, H100, H200, B200.
- `ModelForProduct(label string) (GPUModel, variant string, ok bool)`, implementing the §1.2 rule, with its table test.
- `GPUOffer`:
  - Identity: clusterId, clusterName, model, variant, gpuProduct (exact label), gpuMemoryMiB, cuda (`"12.4"`), cudaMajor, cudaMinor, driverVersion, shared.
  - Capacity: gpuTotal, gpuFree, maxGpusPerPod, nodes.
  - Per GPU: cpuPerGpuMilli, memoryPerGpuBytes.
  - Disk: maxDiskGiB, storageClass, diskNodeLocal.
  - `unavailableReason`, e.g. "no StorageClass", "agent needs re-install".

**Pods:**
- `PodPhase`: Pending | Pulling | Running | Stopping | Stopped | Failed | Deleting.
- `PodPort`: port, name, protocol (`TCP` only in P1).
- `PodTemplate`: id, displayName, description, image, minCudaMajor, minCudaMinor, minVramMiB, defaultDiskGiB, minDiskGiB, ports, env, command, args, fsGroup, shmSizeLimit, ephemeralStorage, jupyter (bool), hidden.
- `CreatePodRequest`: clusterId, name, template, image (custom only), gpuProduct, gpus, diskGiB, env, ports, command, args.
- `Pod`:
  - Identity and owner: id, ownerId, ownerName, clusterId, clusterName, name.
  - Spec: template, image, model, gpuProduct, gpus, diskGiB, cpu, memory, env, ports, command, args.
  - State: desired (`running`|`stopped`), phase, message, node, orphaned, gpuSeconds.
  - Times: scheduledAt, runningAt, createdAt, updatedAt.
  - `jupyterToken` (owner/admin only).
- `PodStatus`: id, phase, message, node, uid, scheduledAt, runningAt, endedAt, restarts, lastTermination.
- `ClusterPodSettings`: storageClass, maxDiskGiB (default 200), runtimeClassName, podEgressAllowCIDRs, httpProxy, httpsProxy, noProxy.

**Desired state:** the `DesiredState` additions from §4.2, with `ObjectRef` and `RestartRef` types.

**Validation** (all errors at once, as spec 09 §5.1):

| Field | Rule |
|---|---|
| name | DNS label ≤ 32, unique per owner among non-deleted pods |
| gpuProduct | maps to an offered model (§1.2) |
| gpus | 1–8, and ≤ the most GPUs allocatable on any single matching node; otherwise `no node has N GPUs` |
| diskGiB | 10–2048, ≥ template min, ≤ cluster `maxDiskGiB` |
| ports | ≤ 10, unique, 1–65535 |
| env | ≤ 50; keys `^[A-Za-z_][A-Za-z0-9_]*$` and not starting `NVIDIA_` (guards against `NVIDIA_VISIBLE_DEVICES=all`); values ≤ 4096 |
| image | only for operator/admin with custom images allowed; ≤ 256 chars; a valid reference (`distribution/reference` grammar) |
| command, args | ≤ 32 items each, ≤ 1024 chars per item |
| podEgressAllowCIDRs | valid CIDRs, ≤ 32 |

### 5.2 Store

- `pods` table: id, owner_id, cluster_id, name, template, image, model, gpu_product, gpus, disk_gib, cpu, memory, env_json, ports_json, command_json, args_json, desired (`running`|`stopped`), phase, message, node, uid, scheduled_at, running_at, jupyter_token, orphaned, deleting, created_at, updated_at.
  - Unique (owner_id, name) where deleting = 0.
- `pod_gpu_intervals`: pod_id, owner_id, cluster_id, node, pod_uid, gpus, scheduled_at, running_at, ended_at (NULL = open). Keyed by (pod_id, pod_uid).
- `cluster_pod_settings`: one row per cluster.
- `pod_cluster_ops`: tombstones and restart requests, kept until the agent confirms them.
- Every pod change bumps `clusters.desired_revision` in the same transaction and notifies, as endpoints do.

### 5.3 Offers

- Computed on request from the latest status of connected clusters with `podsSupported`.
- Use nodes that are Ready, not cordoned, and whose product maps to an offered model (§1.2) at or above that model's minimum CUDA.
- Group them by (cluster, exact product, memory, CUDA).
- `gpuFree` = Σ(allocatable − allocated) − GPUs of this hub's pods on that cluster and product that are desired running but have no `scheduledAt`. Clamp at 0.
- `maxGpusPerPod` = max over the group's nodes of free on that node. A pod can't span nodes.
- Per-GPU share = min over the group's nodes of ⌊0.9 × allocatable ÷ GPU count⌋, for CPU and for memory.
- Filters and sort as in §1. CUDA is compared as (major, minor) integers, so 12.10 > 12.4.
- Templates disable offers below their min CUDA or VRAM.
- Races: two users can still pick the last GPU. The loser stays **Pending** ("waiting for a free GPU"), not Failed. Pods queue, and the user can Stop or Destroy.

### 5.4 Templates

The catalog is code, like `runtimes.go`. Digests are pinned and verified in P1-3, per ADR 0002. Every image must support CUDA 12.8 (Blackwell) or state a higher minimum.

| Template | Image | Command and ports | Other |
|---|---|---|---|
| `cuda-base` | `nvidia/cuda` base (Ubuntu) | `sleep infinity` | |
| `pytorch` | `pytorch/pytorch` runtime, CUDA 12.8+ | `sleep infinity` | |
| `jupyter-pytorch` | Jupyter docker-stacks `pytorch-notebook` CUDA tag | Jupyter Lab on 8888, `--ServerApp.root_dir=/workspace` | fsGroup 100; the hub generates a per-pod token into `JUPYTER_TOKEN` |
| `vllm` | the same pin as the vLLM runtime | command overridden to `sleep infinity` | a dev box |
| `mock` | `HUB_MOCK_IMAGE` | `sleep infinity` | hidden unless `HUB_ENABLE_MOCK_RUNTIME=true` |

- **custom:** operators and admins, only when `HUB_PODS_ALLOW_CUSTOM_IMAGES=true` (D3; default false).

### 5.5 API

| Method | Path | Who | Notes |
|---|---|---|---|
| GET | `/api/v1/pods/offers?model=&gpus=&vramMin=&cudaMin=&diskMin=&cluster=&sort=` | viewer+ | `[]GPUOffer` |
| GET | `/api/v1/pods/templates` | viewer+ | Custom hidden for viewer/user |
| POST | `/api/v1/pods` | user, operator, admin (D2) | `201 Pod`. Allowed while the cluster is disconnected: it then waits |
| GET | `/api/v1/pods?all=` | own pods; `all=true` admin only | |
| GET | `/api/v1/pods/{id}` | owner or admin | |
| POST | `/api/v1/pods/{id}/stop`, `/start`, `/restart` | owner or admin | |
| DELETE | `/api/v1/pods/{id}` | owner or admin | `202`, phase Deleting |
| GET | `/api/v1/pods/{id}/logs?follow=&tailLines=` | owner or admin | Streams `pods/log` |
| GET (WS) | `/api/v1/pods/{id}/exec` | owner or admin | CSRF Origin check |
| GET/POST (upgrade) | `/api/v1/pods/{id}/portforward` | owner or admin | Upgrade-aware reverse proxy to the fixed path `/api/v1/namespaces/<ns>/pods/<podId>-0/portforward`. hubctl points client-go's port-forward dialer (WebSocket, SPDY fallback) at this URL. Needed because `user` has no `/k8s` |
| GET | `/api/v1/pods/{id}/events` | owner or admin | Hub events + Kubernetes events for the pod |
| GET, PUT | `/api/v1/clusters/{id}/pod-settings` | admin | `ClusterPodSettings` |

- **Identity on pod endpoints:** logs, exec and portforward go through the cluster's tunnel transport with the caller's identity headers: user `hub:<provider>:<username>` and group `api.PodIdentityGroup(role)` (`hub:users` for `user`).
  - The agent impersonates the caller, so Kubernetes RBAC is the second check. The owner gets in through the RoleBinding, an admin through cluster-admin.
  - An operator who isn't the owner fails both the hub check and RBAC.
- **Exec WebSocket:** the frame protocol is the same as spec 09 §10 (binary stdin/stdout, JSON `resize`, a `ready` frame).
  - The hub speaks the Kubernetes `v5.channel.k8s.io` WebSocket exec protocol itself, with `coder/websocket`. The hub stays free of client-go, and Kubernetes ≥ 1.30 is required for pods. The path is fixed from the pod row, never client-supplied.
  - Command: `sh -c 'command -v bash >/dev/null && exec bash -l || exec sh'`, with a TTY.
  - Limits: `HUB_POD_EXEC_MAX_SESSIONS` (default 50); idle timeout as the web shell.
- **Admin access (D7):** when an admin who isn't the owner uses exec, logs or portforward, the hub records `pod.admin_access` (who, what). The owner sees it in the pod's events.
- **Authz:** new action `ActionPods` (user, operator, admin). Offers and templates need only `ActionSelf`. A caller who is neither the owner nor an admin gets **404** on every `/pods/{id}` route, so pod IDs can't be probed.
- **Events:** `pod.created`, `pod.started`, `pod.stopped`, `pod.restarted`, `pod.phase_changed`, `pod.failed`, `pod.delete_requested`, `pod.deleted`, `pod.exec_opened`, `pod.exec_closed`, `pod.admin_access`, `pod.orphaned`; plus `cluster.pod_settings_updated` (actor: the admin; message: the changed field names), because the egress allow list is a security setting.
  - Events gain a `podId` column and filter. A `user` sees only events of their own pods.

### 5.6 GPU-hour ledger (recorded in P1, shown in P2; D11)

- An interval opens when a pod status first carries `scheduledAt` for a pod UID. It closes when that UID ends (stop, restart, eviction, destroy) or the cluster is deleted.
  - `ended_at` = the agent's `endedAt`, else that report's time, else the cluster's `last_seen_at`.
- A new UID (restart, eviction, node failure) opens a new interval and records its node. CrashLoop time counts, because the GPU is held.
- While the agent is disconnected, intervals stay open. The next report continues or closes them.
- All times are clamped to [pod created_at, now].
- `gpuSeconds` on `Pod` = Σ gpus × (ended_at or now − scheduled_at), stored as integer seconds. GPU count is immutable after create in P1.

## 6. Portal (Frontend) and CLI (Backend)

- **Portal:**
  - Offers page: filter bar, cards, filters in the URL.
  - Create pod form with template picker, validation messages and the CLI preview.
  - My pods list, polling every 5 s.
  - Pod detail: status, terminal tab (xterm; the existing web-shell component, pointed at `/api/v1/pods/{id}/exec`), logs tab (follow), events, actions, connection info.
  - Admin: All pods view (incl. orphaned) and the cluster pod-settings form.
  - Navigation by role (§1.1).
- **CLI:** the `hubctl pod` commands from §1.
  - `exec` uses the exec WebSocket.
  - `logs -f` uses the logs endpoint.
  - `port-forward <pod> 8888[:8888]` uses `/api/v1/pods/{id}/portforward`. So Jupyter works at `localhost:8888` in P1, for every role that can own pods.

## 7. Phases

| Phase | Content |
|---|---|
| **P1 (MVP)** | `user` role; per-user namespaces + RBAC; GPU inventory; offers for the four models with filters; templates; create, stop, start, restart, destroy (tombstones); status; browser terminal; logs; events; `hubctl pod` incl. port-forward; cluster pod settings; GPU-hour ledger (recorded); orphaned pods; fake-GPU e2e on kind; docs (cluster requirements, security model) |
| **P2** | Plan and order: §10 (revised 2026-12-01: quotas and auto-stop dropped; billing v1 moved in from P3). Original list: Browser links to pod HTTP ports (Jupyter, ComfyUI, …) on per-pod subdomains `p-<id>.<host>` with their own origin (wildcard certificate: on-demand TLS or the internal CA); SSH via `hubctl pod ssh` / VS Code ProxyCommand; GPU-hour usage page; per-user quotas (ResourceQuota in the user namespace + hub checks); idle and failed auto-stop; GPU model list as an admin setting; on-start script; private registry auth; user templates; account env/secrets; `hubctl pod cp`; recycle (re-pull); NetworkPolicy self-test badge; `hostUsers: false` where supported; pre-pull DaemonSet and a "cached" badge; compute-capability and driver filters; max lifetime; Jupyter token in a Secret (envFrom) instead of the StatefulSet env |
| **P3** | Cost reports beyond billing v1 (or the OpenCost add-on); GPU utilisation per pod (DCGM add-on); snapshots / save as template; volumes; disk resize; free-disk filter from `CSIStorageCapacity`; MIG slices; automatic scheduling across clusters ("any cluster"); reservations; interruptible low-priority pods; **a vcluster per user** (add-on, ADR 0004: the user's own virtual Kubernetes inside their `hub-u-<id>` namespace, with kubectl through the hub; planned) |

## 8. Tasks for P1

| Task | Owner | Repos | Depends on |
|---|---|---|---|
| P1-0 | Backend + Frontend | The `user` role (§1.1): gpucloud-api `RoleUser` (tag v0.8.0), hub authz matrix and `/k8s` 403, doc 10 §2; portal navigation by role; `hubctl user create --role user`. Comes first. The `hub:users` group is added to the agent check in P1-2 | none |
| P1-1 | Backend | gpucloud-api: pod, inventory, offer, template and desired-state types; `ModelForProduct`; validation; tests; tag v0.9.0 | P1-0 |
| P1-2 | Agent engineer | agent: inventory, storage classes, pod status + phase function, multi-namespace guard, new kinds, tombstones, restarts, `hub:users` group, `podsSupported`. gpucloud-hub `internal/install`: RBAC (§4.3) + golden | P1-1 |
| P1-3 | Backend | hub: migrations, store, ledger, offers, templates (verified pins), cluster pod settings, desired-state render (golden tests), API, authz, events, status ingest, orphaning on user delete/disable | P1-1 |
| P1-4 | Backend | hub: exec WebSocket, logs stream, portforward proxy, events endpoint, admin-access events | P1-3 |
| P1-5 | Frontend | portal: offers, create, my pods, detail with terminal and logs, admin views | P1-1 (types); P1-3/4 to run |
| P1-6 | Agent engineer | cli: `hubctl pod …` incl. port-forward (built against v0.9.0 and the CLI fake hub) | P1-1 (hub P1-3/4 for the smoke test) |
| P1-7 | Tester | e2e with fake GPUs on kind: create → Running → exec `echo ok` → logs → stop releases GPU → start → restart keeps node → destroy deletes PVC; a second `user` can't exec, log or port-forward into the first user's pod (hub and RBAC); a `user` gets 403 on `/k8s`; over-ask stays Pending; a non-offered GPU label is left out of offers. Plus docs and a real-GPU check on staging | all |

- P1-2 and P1-3 can run in parallel after P1-1. P1-5 can start on the API types.

## 9. Decisions (made 2026-11-29)

| # | Question | Decision |
|---|---|---|
| D1 | Namespaces | **One per user**, `hub-u-<id>`, created by the agent from desired state. A RoleBinding there makes Kubernetes enforce owner-only access too. Later it maps to per-team namespaces and to a vcluster per user |
| D2 | Who may create pods | **user, operator and admin** (each manages their own); viewers only see offers |
| D3 | Images | **Templates** (the apps we provide). Custom images only for operators and admins, and only when the admin switch is on. Custom images are the main container-escape risk (nvidia-container-toolkit CVEs such as CVE-2024-0132 and CVE-2025-23266) |
| D4 | Disk | **Persistent PVC.** Destroy deletes it, by tombstone only, never by absence |
| D5 | Root in the container | **Allowed**, with privilege escalation off, seccomp RuntimeDefault, runtime-default capabilities minus `NET_RAW`, no host access (PSA baseline) and no service-account token. Documented as not a hard sandbox. **Correction:** dropping *all* capabilities breaks `chown`/`setuid`, and so `apt-get` (proven in the prototype). P2: user namespaces (`hostUsers: false`) |
| D6 | GPU clusters | **NVIDIA GPU Operator** required (device plugin + GFD labels), a current patched release (26.7.x at writing), a CNI that enforces NetworkPolicy (Calico, Cilium, k3s, kind ≥ 0.24; **not** plain flannel), and a StorageClass |
| D7 | Admin access to a user's pod | Admins can open the terminal, logs and port-forward on any pod. Each use is recorded as an event (`pod.admin_access`) that the owner sees |
| D8 | User deleted or disabled | Their pods are **stopped** (GPUs freed, disk kept) and shown to admins as orphaned; admins destroy them |
| D9 | GPU models | **A40, H100, H200, B200** only (§1.2) |
| D10 | Pod egress to internal networks | **Blocked by default** (RFC1918, CGNAT, metadata). Per-cluster `podEgressAllowCIDRs` and optional proxy env set by the admin, e.g. a campus proxy or mirrors. |
| D11 | When GPU-hours count | **From GPU bound** (scheduled, including image pull, because others can't use the GPU) until the pod is gone. `runningAt` is recorded too. |
| D12 | Local fake-GPU e2e | Needs `fs.inotify.max_user_instances` ≥ 512 on the Docker host when several kind/k3d clusters run (docs/install.md troubleshooting). CI isn't affected |

## 10. P2 plan (revised 2026-12-01 with the user's answers)

**User decisions (2026-12-01):**
- Links: path-based for now; subdomains later.
- No quotas and no auto-stop: users are charged instead, so billing moves up from P3.
- U5: stop pods on a role change to viewer (already in P1).
- Unanswered, so the defaults stand:
  - U4: SSH is in, as the last task;
  - U6: egress blocked by default;
  - U7: GPU-hours count from when the GPU is bound.
- The old P2-3 (auto-stop) and P2-4 (quotas) are **dropped**.

One role chat runs at a time, so the tasks run **in this order**. The cut line falls after P2-3. Each task gets a full brief when it starts.

| Task | Owner (in order) | Repos | Depends on | Acceptance |
|---|---|---|---|---|
| **P2-0** Piped exec (briefed 2026-12-01) | Backend | hub, cli, platform | none | `/exec?tty=false` + the `{"type":"stdin_eof"}` frame → v5 `[255,0]`. hubctl uses them when stdin isn't a TTY. The e2e drops its `exit` workaround; `echo ok` gives rc 0 with no hang. Brief: `P2-0-piped-exec-brief.md` |
| **P2-1** Billing v1: GPU + disk | Backend → Frontend | api, hub, cli, portal | P2-0 | §10.1. Versioned admin prices (GPU per model per hour, disk per GiB-month); a new disk ledger; cost by splitting at price changes and Asia/Singapore months; usage API, CSV export, monthly statements with billing codes; prices on offers, create and pod detail; `hubctl billing …`; portal "Usage & cost" page and admin prices. Tests per §10.1 |
| **P2-2** Browser links (path-based, separate origin) | Agent engineer → Backend → Frontend; platform | agent, api, hub, portal, platform | P2-1, B5 | §10.2. **Agent:** `/svc/` serves hub-managed Services in `hub-u-*`, WebSocket included. **Hub:** a pods listener on its own origin, with tickets and per-pod cookies, proxying via the tunnel. **api:** `PodPort.PathMode`. **Jupyter:** base_url, allow_origin, trust_xheaders (token stays in env, §10.2). **Portal:** Open buttons. **Platform:** the second gateway port. Security tests from §10.2 |
| **P2-3** SSH and VS Code (CLI first) | Backend; portal later | api, hub, cli, platform | P2-2 | §10.4. A pinned `gpucloud-podtools` image (static dropbear + busybox) is copied by an init container into an `emptyDir`, and a `postStart` hook starts dropbear on 2222 as the container user. The host key lives on `/workspace`; no entrypoint change. `hubctl pod ssh` pushes the local public key over piped exec, then runs ssh through `ssh-proxy` (port-forward 2222). `ssh-config` gives VS Code a ProxyCommand. No hub key storage yet; the portal comes later. No agent change |
| *cut line: round 1 ends here* | | | | |
| **P2-8** Pod access polish (done 2026-12-01: api v0.15.0, hub 8af0c2e, cli 39a06b7, portal b7a2f82) | Backend → Frontend | api, hub, cli, portal | P2-3 | §10.5. `SystemStatus.pods` tells clients whether browser links and SSH are on (no more guessing from errors); `hubctl pod cp` over piped exec + tar (taken from P2-7); then a portal "Connect with SSH / VS Code" box |
| P2-4 | (round 2) | | | Subdomain links `<port>-<podId>.pods.<host>`, once wildcard DNS and a certificate exist (one origin per pod; lifts the app limits in §10.2) |
| P2-5 | (round 2) | | | Billing v2: per-cluster prices, invoices/credits, inference-token cost (spec 12); an optional user-chosen "stop after N h idle" to save money (opt-in, not enforced) |
| P2-6 | (round 2) | | | GPU model list as an admin setting; compute-capability and driver filters |
| P2-7 | (round 2) | | | On-start script; account env/secrets; private registry auth; Jupyter token in a Secret (needs agent Secret RBAC); user templates; recycle; pre-pull + "cached" badge; `hubctl pod cp`; NetworkPolicy self-test; `hostUsers: false` |

### 10.1 Billing v1 (P2-1): GPU and disk

The user's answers (2026-12-01):
- B1: **USD**, calendar months with month boundaries in **Asia/Singapore**;
- B2: **charge disk too**;
- B3: an optional **billing code** per user;
- B4: GPU charged **from bound**, image pull included.

- **Config:** `HUB_BILLING_CURRENCY` (default `USD`) and `HUB_BILLING_TIMEZONE` (default `Asia/Singapore`). One currency hub-wide.
- **Prices:** table `billing_prices(id, kind, model, price_micros, effective_from, created_by, created_at)`.
  - `kind`: `gpu` (per GPU-hour, `model` = A40|H100|H200|B200) or `disk` (per GiB-month, `model` empty).
  - `GET /api/v1/billing/prices`: current and upcoming prices for every signed-in role, because the create form needs the disk price; the full history for admins only. `POST /api/v1/billing/prices` is admin only. It adds a row with `effective_from` now or later; it may not be in the past, with 1 minute of slack.
  - Rows are never edited or deleted. Each change records the event `billing.price_changed`.
  - No price in effect → cost 0, with `unpriced: true` on the line. So time before prices were set is free, and nothing is backfilled.
- **GPU ledger:** the existing `pod_gpu_intervals` (§5.6). Cost = gpus × seconds × the GPU price of the pod's model in effect at each moment.
- **Disk ledger (new):** table `pod_disk_intervals(id, pod_id, owner_id, cluster_id, size_gib, started_at, ended_at)`, with at most one open interval per pod.
  - **Opens** at the first agent report whose `presentPodIds` includes the pod. A PVC-only pod counts as present (P1-2), so the PVC exists. `started_at` is the report time.
  - **Closes** when the pod is absent from `presentPodIds` (PVC and StatefulSet gone after the destroy tombstone), when the pod row is hard-deleted, or when the cluster is deleted.
  - An agent disconnect leaves the interval open, because the disk still exists.
  - Running or stopped makes no difference. Orphaned pods (D8) keep accruing for their owner until an admin destroys them, so the admin All pods view shows the accruing disk cost.
  - **Size:** the requested `diskGiB` (immutable in P1; a future resize closes and reopens the interval). local-path ignores the size, but the requested size is still what's billed.
  - On migration, open intervals for existing pods that are present at the next report. No history before that.
  - Cost = GiB × seconds / (730 × 3600) × the disk price per GiB-month in effect. A fixed **730-hour month**, as cloud providers use, so the price per GiB-hour doesn't change with month length.
- **Splitting:** each interval is split at price changes and at month boundaries in the billing time zone. Open intervals count up to now. Keep micros internally.
  - **The statement is authoritative:** per user, GPU and disk are each rounded half up to cents, and the total is their sum.
  - The CSV carries exact micro amounts, so finance can re-sum without drift.
- **Billing code:** `users.billing_code` (optional, ≤ 64 printable characters), set by admins in the users API and page.
  - The current value goes into statements and exports.
  - Changing it records `auth.user_updated`.
- **API:**
  - `GET /api/v1/billing/usage?from=&to=&by=day|month|user|model|cluster|pod&kind=gpu|disk` gives quantities (GPU-hours, GiB-months) and cost. The owner gets their own; an admin gets everyone's, or `?user=`.
  - `GET /api/v1/billing/usage/export.csv` has one row per pod per month per kind: month, user, billing code, pod ID, pod name, cluster, kind, model, GPUs or GiB, start, end, quantity, unit price, cost, currency, unpriced.
  - `GET /api/v1/billing/statements?month=YYYY-MM` gives per-user totals (GPU, disk, total) with the billing code. Admins see everyone; others see their own.
  - A month is final once it has ended in the billing time zone. Open intervals continue into the next month.
- **Visible price:**
  - offers show `≈ $/h` per GPU;
  - the create summary shows `gpus × GPU price + disk GiB × disk price/730 per hour`, plus "disk is charged while the pod exists, even when stopped";
  - pod detail shows the cost so far (GPU + disk);
  - Stop's confirm text says the disk keeps being charged until Destroy.
- **CLI:** `hubctl billing usage [--from --to --by --kind --user] [-o csv]`, `hubctl billing statement [--month]`, `hubctl billing prices [set gpu MODEL PRICE | set disk PRICE] [--from]` (admin), and `hubctl user update --billing-code`.
- **Portal:**
  - a "Usage & cost" page (GPU and disk; reuses spec 12's usage page layout) with CSV export;
  - admin: a prices form with history, a billing code on the users page, and a statements view per month.
- **Tests (the ledger is money now):**
  - every GPU interval close rule (§5.6) and every disk open/close rule;
  - hub restart while pods run; agent disconnect;
  - cluster delete; destroy → close after the PVC is gone;
  - splitting at price changes and at Asia/Singapore month boundaries (including the UTC 16:00 boundary);
  - the 730-hour proration; unpriced lines; rounding; viewer/user/admin scopes.

### 10.2 Browser links (P2-2): path-based on a separate origin

**Why not the hub's own origin:** a pod's web page on the hub origin could call `/api/v1` with the viewer's session cookie, and the hub's CSRF check (same Origin) would pass.

**Design:**
1. **Origin.** A second hub listener behind the gateway: `HUB_PODS_PUBLIC_URL`, i.e. `https://<host>:8444`.
   - **B5, the user's choice 2026-12-01: port 8444 now.**
   - Using 443 for both would need a second hostname (one DNS record) or subdomains, which is P2-4.
   - Links are `https://<host>:8444/p/<podId>/<port>/…`.
   - The hub's main origin never serves `/p/`, and the pods listener serves nothing else.
   - The port makes it a different origin, so the hub's exact Origin check (`sameOrigin` in authmw.go, port included) rejects cookie-authenticated API calls and WebSocket upgrades from pod pages. Sec-Fetch-Site from there is `same-site`, not `same-origin`, so that's rejected too.
   - Add a test: Origin `https://<host>:8444` gets 403 on a cookie POST and on `/exec`.
2. **Access.** `POST /api/v1/pods/{id}/links?port=` on the main origin (owner only, port declared) returns a 60-second one-time ticket URL.
   - `/p/<podId>/<port>/_hub/auth?ticket=` sets the cookie `hubpod_<podId>_<port>` (HttpOnly, Secure, SameSite=Lax, Path=`/p/<podId>/<port>/`, 12 h, bound to the user and the pod), then redirects to the path root.
   - No cookie or ticket → 404. Another user's cookie → 404.
3. **Owner only.** Admins don't get browser links to other users' pods. They keep terminal, logs and port-forward (D7, audited).
   - **Why:** all pods share the one pods origin. A page from pod A could read pod B's pages in a browser that holds cookies for both. Owner-only means one browser only holds one user's pods, and an attack on yourself gains nothing.
4. **Proxy.** pods listener → tunnel → agent `/svc/hub-u-<owner>/<podId>/<port>/<rest>?<query>` (HTTP and WebSocket). The agent passes `<rest>` through as-is.
   - **Requests to the pod:** strip only the hub's own credentials: the hub session cookie, all `hubpod_*` cookies, `Authorization` **only if** it carries a hub token, and the hub identity headers.
     - The pod app's **own cookies must pass** (Jupyter's login and `_xsrf` cookies).
     - The hub sets `X-Forwarded-Host` (`<host>:8444`), `X-Forwarded-Proto: https` and `X-Forwarded-Prefix: /p/<podId>/<port>`.
   - **Responses from the pod:** drop any `Set-Cookie` that uses the hub session cookie name or a `hubpod_` prefix. In `strip` mode, rewrite an absolute-path `Location: /x` to `/p/<podId>/<port>/x`.
   - **Known limit:** cookies ignore ports, so a pod page's JavaScript can still overwrite the owner's hub cookie on that host. That's harmless to others under owner-only links, and costs at worst the owner's own session. A per-pod origin (P2-4) removes it.
5. **Path handling:** a new field `PodPort.PathMode` in api: `strip` (the default, "") or `keep`.
   - `strip` sends `<rest>` without `/p/<podId>/<port>`. It works for apps with relative links.
   - `keep` sends the full `p/<podId>/<port>/<rest>`, for apps with a base-path setting.
   - **Jupyter template:** port 8888 is `keep`. The hub renders these args:
     - `--ServerApp.base_url=/p/<podId>/8888/`;
     - `--ServerApp.allow_origin=<HUB_PODS_PUBLIC_URL>`, because the kernel WebSocket's Origin is the pods origin;
     - `--ServerApp.trust_xheaders=True`.
     These change Jupyter pods' desired state, so existing Jupyter pods restart once on upgrade, or if `HUB_PODS_PUBLIC_URL` changes.
   - TensorBoard needs `--path_prefix`, Gradio needs `root_path`, and code-server works with `strip`.
   - **App limit:** an app that hard-codes absolute `/…` paths and has no base-path option won't work until P2-4. Document this in the portal and the docs.
6. **Jupyter token:** it **stays in the pod env** for now. A Secret would need the agent to hold cluster-wide Secret permissions, or a bind-based Role per namespace. That's not worth it given the exposure analysis: only the owner and admins can read `hub-u-*`, and ingress comes only from hub-system. The move is deferred to P2-7. After the ticket auth, the hub redirects a Jupyter template's port 8888 to `/p/<podId>/8888/lab?token=<token>`.
7. **Pods and hub-system:** the NetworkPolicy already allows ingress from hub-system (the agent).

### 10.4 SSH and VS Code (P2-3), CLI first

- **Tools:** with `HUB_POD_TOOLS_IMAGE` set (a pinned multi-arch image, built by us, holding static `dropbear`, `dropbearkey` and `busybox`), every pod gets:
  - an init container (same securityContext as the main one) that copies them into an `emptyDir` mounted at `/hub/bin` (read-only in main);
  - a second `emptyDir` at `/hub/ssh`;
  - a main-container `postStart` exec: `/hub/bin/busybox sh /hub/bin/start-sshd || true`.
  - The script makes `/hub/ssh/u` (mode 700, owned by the container user), creates the host key `/workspace/.hub-ssh/host_ed25519` if missing, so it's stable across restarts, and runs `dropbear -p 2222 -s -D /hub/ssh/u -r <hostkey> -P /hub/ssh/dropbear.pid`, which daemonizes.
  - Unset → no SSH and no change to pods. Setting it re-renders pods, so running pods restart once.
- **Port 2222** is reserved: api validation rejects declared ports of 2222. The hub's port-forward allows 2222 on any pod when tools are on.
- **Keys without hub storage:**
  - `hubctl pod ssh <pod>` reads the local public key (`-i key`, else `~/.ssh/id_ed25519.pub` or `id_rsa.pub`) and appends it, if missing, to `/hub/ssh/u/authorized_keys`. It does this through piped exec (`tty=false`, P2-0), with the script on stdin.
  - Then it runs `ssh -o ProxyCommand='hubctl pod ssh-proxy <id>' -o HostKeyAlias=<id> <user>@<id>`.
  - Keys live until the pod restarts and are re-pushed on every `hubctl pod ssh`.
  - Account keys stored in the hub, and the portal pieces, come later.
- **`hubctl pod ssh-proxy <pod>`:** stdio ↔ port-forward to 2222, using the P1-6 port-forward code with a local random port.
- **`hubctl pod ssh-config <pod>`** prints a `Host <name>.gpucloud` block (ProxyCommand, HostKeyAlias, User) for VS Code Remote-SSH. The user first runs `hubctl pod ssh` once, which pushes the key.
- **Login user:** `PodTemplate.User` (api): `jovyan` for Jupyter, `root` for the others. Custom images default to root; `--user` overrides.
- **Limits:**
  - needs the container user to have a passwd entry;
  - a custom image with no `/workspace` write access gets a new host key on each start;
  - dropbear runs inside the pod, so the pod's NetworkPolicy and the owner-or-admin exec/port-forward checks still apply.
- **As built (reviewed 2026-12-01):**
  - dropbear carries a one-line patch: its parent-directory permission walk stops at the `-D` directory. `/hub/ssh/u` must still be owned by the user or root and not group/other-writable. An emptyDir root is always 0777, so unpatched dropbear refuses every login. The init container also makes `/hub/ssh` sticky (1777). Safe because the emptyDir is pod-local and every process in a pod belongs to its owner. Re-check that the patch applies on each dropbear bump (ADR 0002).
  - The container port is named `hub-ssh` (a user port may be called `ssh`). The ssh host and HostKeyAlias are `hubctl-<podId>`; the `ssh-config` block is `Host hubctl-<name>`.
  - `ssh-proxy --key <pub>` re-pushes the key on each connect, so VS Code survives pod restarts. `ssh-config` emits it.
  - Custom templates have no `User`: hubctl asks for `--user`.

### 10.5 Pod access polish (P2-8)

- **Capabilities:** `GET /api/v1/system/status` (every signed-in role) gains `pods: {linksEnabled, linksBaseUrl?, sshEnabled}`. `linksEnabled` = `HUB_PODS_PUBLIC_URL` set; `sshEnabled` = `HUB_POD_TOOLS_IMAGE` set. The portal hides Open/SSH UI from these instead of caching `links_disabled` errors.
- **`hubctl pod cp`:** `hubctl pod cp <local> <pod>:<path>` and `hubctl pod cp <pod>:<path> <local>`, files or directories, over piped exec (P2-0) and tar. In the pod it uses `/hub/bin/busybox tar` when present, else the image's `tar`; with neither, a clear error. The browser exec protocol merges stdout and stderr, so the remote side sends stderr to a file and hubctl reads it only on failure. No hub change; owner-or-admin exec rules apply (admins are audited as `pod.admin_access`).
- **Portal:** a "Connect with SSH / VS Code" box on pod detail (owner, Running, `sshEnabled`) with copyable `hubctl pod ssh <name>` and `hubctl pod ssh-config <name> -i ~/.ssh/id_ed25519 >> ~/.ssh/config` lines, the login user from the template, and a `--user` hint for custom images. A `hubctl pod cp` example sits next to them.
- **`pod cp` as built:**
  - The script prints a nonce marker line before tar runs. hubctl drops the output before it, and sends upload data only after it.
  - The remote tar is `exec`ed, so the shell never reads the data.
  - On download, symlink targets must be relative and contain no `..`. That keeps them inside without a physical check. Hard links may point only to regular files already extracted.
- **Not here:** the Jupyter token Secret stays in P2-7 (low exposure, §10.2 item 6, and it needs agent RBAC).

### 10.3 Decisions for the user (recommended default first)

| # | Question | Recommended default |
|---|---|---|
| B1 | Currency and billing month | **Answered:** USD; calendar months, with boundaries in Asia/Singapore |
| B2 | Charge for disk? | **Answered:** yes, per GiB-month from the requested size while the PVC exists, running or stopped (§10.1) |
| B3 | Billing code per user | **Answered:** yes, optional, set by admins, in statements and CSV |
| B4 (U7) | Charge GPU from bound, image pull included | **Answered:** yes |
| B5 | The second gateway port for pod links | **Answered:** 8444 on the same host. NUS IT must open it on the staging firewall |
