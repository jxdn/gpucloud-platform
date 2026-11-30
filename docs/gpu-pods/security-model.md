# GPU pods: security model

How the platform keeps one user's GPU pods away from other users, and what it doesn't protect against. For operators
deciding whether to offer GPU pods on a cluster, and for users who want to know who can see their work. Cluster
prerequisites are in [cluster-requirements.md](cluster-requirements.md).

## Who can do what

| Role | GPU pods |
|---|---|
| viewer | Sees offers; can't create or list pods |
| user | Creates pods from the curated templates, and uses only their own pods: terminal, logs, port-forward, stop, start, delete. No `hubctl kubectl` and no web shell for the cluster |
| operator | As user, plus custom images when the hub allows them (below) |
| admin | Every pod, including other users' (audited, below), and the per-cluster pod settings |

## Layers

### 1. The hub is the only way in

Users never get Kubernetes credentials. Every pod action goes to the hub's `/api/v1/pods/...` endpoints, which check
the caller's token or session and that the caller **owns** the pod (or is an admin). For anyone else the pod doesn't
exist: the hub answers **404**, so pod IDs can't be probed. The hub then forwards terminals, logs and port-forwards
through the agent's tunnel, impersonating the caller, to fixed paths for that one pod only.

### 2. A namespace per user, with an owner-only role

Each user's pods live in their own namespace, `hub-u-<user id>`, created with the first pod and deleted with the last
one (the pod disks go with them). In it, the RoleBinding `hub-pod-user` binds the `hub-pod-user` ClusterRole to
**one subject**: that user. So even with Kubernetes impersonation, another user can't exec into, read logs of, or
port-forward to these pods.

### 3. Hardened pods

- Namespaces enforce Pod Security Admission **baseline**: no privileged containers, host namespaces or host paths.
- Containers drop `NET_RAW`, can't gain privileges (`allowPrivilegeEscalation: false`), and run with the
  `RuntimeDefault` seccomp profile.
- No service-account token is mounted, and no service links are injected, so a pod learns nothing about the
  cluster's API or other services from its environment.
- Requests and limits are fixed per GPU from the offer: a pod gets the CPU and memory share that comes with its GPUs.

### 4. Network policy

Each user namespace has the NetworkPolicy `hub-pods-default`:

- **Ingress:** only from the agent's namespace. Terminals and port-forwards go through the Kubernetes API and kubelet,
  so they work regardless; pods of other users and other namespaces can't connect.
- **Egress:** DNS to `kube-system`, and the internet, **except** internal ranges: `10.0.0.0/8`, `172.16.0.0/12`,
  `192.168.0.0/16`, `100.64.0.0/10` (CGNAT) and `169.254.0.0/16` (cloud metadata). This also blocks the Kubernetes API.
- An admin can open internal ranges per cluster (`podEgressAllowCidrs`) and set proxy variables, for example to reach a
  dataset server: see [cluster-requirements.md](cluster-requirements.md#pod-settings-per-cluster-admins).

The policy only works if the cluster's CNI enforces NetworkPolicy.

### 5. Curated images

Users pick a template: CUDA base, PyTorch, Jupyter with PyTorch, or vLLM, each a pinned image. Operators and admins may
use their own image only when the hub runs with `HUB_PODS_ALLOW_CUSTOM_IMAGES=true` (off by default).

### 6. Admin access is visible to the owner

Admins can open a terminal, read logs and port-forward on any pod, for support. Each time an admin who isn't the owner
does so, the hub records a `pod.admin_access` event. The owner sees it in the pod's events (the pod's page in the
portal, or `GET /api/v1/pods/{id}/events`).

### 7. Orphaned pods

When a user is disabled or deleted, their pods are marked orphaned and stopped, which frees the GPUs. Nobody can start
them again; an admin can delete them. The disks stay until then.

## Known limits

- **Shared GPUs aren't isolated.** On a cluster with time-slicing or MPS, pods share a GPU's memory and compute with
  other pods. Offers mark these "shared GPU". Use dedicated GPUs (`sharing-strategy=none`) when that matters.
- **Cluster admins can read pod disks.** The data on `/workspace` is a normal PersistentVolume; anyone with admin access
  to the cluster or the storage can read it.
- **The Jupyter token is in the pod spec.** Only the owner and admins can read the pod spec, and the hub shows the token
  only to them. It moves to a Kubernetes Secret in a later release.
- **Egress to the internet is open** by default, apart from the internal ranges above. Use the cluster's own egress
  controls if users must not reach the internet.
- **Kubernetes admins bypass all of this.** These layers protect users from each other, not from the cluster's own
  administrators.
