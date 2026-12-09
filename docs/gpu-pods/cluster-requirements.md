# GPU pods: cluster requirements

GPU pods are interactive containers with GPUs that users create from the portal or with `hubctl pod`. The hub runs
them on your connected clusters through the agent. This page lists what a cluster needs before it shows GPU offers,
and the settings an admin can change per cluster. How pods are kept apart is in [security-model.md](security-model.md).

## Checklist

| Need | Why | Check |
|---|---|---|
| Kubernetes 1.30 or newer | Pod terminals and port-forwards use the WebSocket versions of exec and port-forward | `kubectl version` |
| NVIDIA GPU Operator (tested with 26.7.2) | Its GPU Feature Discovery labels nodes with the GPU model, memory, CUDA and driver versions. The hub builds offers only from these labels, and the device plugin provides `nvidia.com/gpu` | `kubectl get nodes -L nvidia.com/gpu.product,nvidia.com/cuda.runtime-version.full` |
| A CNI that enforces NetworkPolicy (Calico, Cilium, kindnet ≥ 1.30, …) | Each user's namespace gets a default policy that blocks internal networks. Without enforcement, pods can reach everything the node can | Create a test policy and check that it blocks |
| A StorageClass: the cluster default, or one chosen in the pod settings | Every pod gets a disk (a PVC mounted at `/workspace`) that survives stop and start | `kubectl get storageclass` |
| The current agent install manifest | GPU pods need RBAC that agents installed before GPU pods existed don't have (creating user namespaces, binding the `hub-pod-user` role) | Offers say **"agent needs re-install"** when it is missing |

### Storage

- **Node-local storage** (local-path, hostPath, or a local PV): the disk stays on the node where the pod first ran. A
  stopped pod can then start again only on that node, and waits if that node's GPUs are busy. Offers note "disk is node-local" for these clusters.
- **Network storage** (Ceph, NFS, a cloud disk): a pod can restart on any node with free GPUs.
- Disk sizes are limited by the cluster's `maxDiskGiB` (default 200 GiB). Some provisioners (local-path among them)
  ignore the requested size.

### Upgrading an agent installed before GPU pods

Get a fresh install command for the cluster and apply it with `kubectl apply -f`, as when you connected it. Re-applying is safe: it updates the agent's RBAC and deployment in place.
The agent re-checks its permissions at start and then every 5 minutes, so the "agent needs re-install" note goes away
within a minute of the new agent starting.

## Pod settings per cluster (admins)

`GET` and `PUT /api/v1/clusters/{id}/pod-settings` (admin token). All fields are optional:

| Field | Default | Meaning |
|---|---|---|
| `storageClass` | the cluster's default class | StorageClass for pod disks |
| `maxDiskGiB` | 200 | Largest disk a user may ask for |
| `runtimeClassName` | none | Set only if your GPU setup needs one (for example `nvidia` with older GPU Operator versions). GPU Operator 26.x injects GPUs through CDI without one |
| `podEgressAllowCidrs` | none | Internal ranges pods may reach, for example a dataset server `10.20.0.0/16` (at most 32). Everything internal is blocked by default |
| `httpProxy`, `httpsProxy`, `noProxy` | none | Proxy settings put into every pod's environment, for clusters that reach the internet only through a proxy |
| `tolerations` | none | Extra tolerations for GPU nodes with taints of their own, for example `borealis.ai/agent=true:NoSchedule` (at most 16). Added after the built-in `nvidia.com/gpu` one to every GPU pod and every GPU inference endpoint on the cluster. Each has a `key` (required), `operator` (`Exists` or `Equal`), `value` (only with `Equal`), `effect` (`NoSchedule`, `PreferNoSchedule`, `NoExecute`, or empty for all) and `tolerationSeconds` (only with `NoExecute`) |

```bash
curl --cacert ca.pem -H "Authorization: Bearer $HUB_TOKEN" -X PUT \
  -H 'Content-Type: application/json' \
  -d '{"maxDiskGiB": 500, "podEgressAllowCidrs": ["10.20.0.0/16"], "httpsProxy": "http://proxy.example.org:3128"}' \
  https://hub.example.org/api/v1/clusters/<cluster-id>/pod-settings
```

The hub applies new settings with the cluster's next desired state: the egress list updates each user's
NetworkPolicy. A pod's environment (the proxy settings) is set when its container starts, so restart a running pod to
pick up proxy changes.

For a GPU node tainted `borealis.ai/agent=true:NoSchedule`:

```bash
curl --cacert ca.pem -H "Authorization: Bearer $HUB_TOKEN" -X PUT \
  -H 'Content-Type: application/json' \
  -d '{"tolerations": [{"key": "borealis.ai/agent", "operator": "Equal", "value": "true", "effect": "NoSchedule"}]}' \
  https://hub.example.org/api/v1/clusters/<cluster-id>/pod-settings
```

A PUT replaces all the settings, so send the other fields you set before as well. Changing the tolerations changes the
pod template: running GPU pods are restarted once (their disk is kept) and GPU endpoints roll to new pods.

## Trying it without GPUs (fake GPU node)

For a test cluster (kind, a VM), you can make a node look like a GPU node. Pods then schedule, but they get no real
GPU, so use the hidden `mock` template (it needs the hub's `HUB_ENABLE_MOCK_RUNTIME=true`). This is how the e2e test
(`make e2e-pods`) runs.

```bash
N=<node name>
# 4 GPUs in the node's capacity (kept across kubelet status updates).
kubectl patch node $N --subresource=status --type=json -p='[
  {"op":"add","path":"/status/capacity/nvidia.com~1gpu","value":"4"},
  {"op":"add","path":"/status/allocatable/nvidia.com~1gpu","value":"4"}]'
# The labels GPU Feature Discovery would set for an H100 80GB HBM3 with CUDA 12.8.
kubectl label node $N --overwrite \
  nvidia.com/gpu.product=NVIDIA-H100-80GB-HBM3 nvidia.com/gpu.memory=81559 nvidia.com/gpu.count=4 \
  nvidia.com/gpu.family=hopper nvidia.com/gpu.compute.major=9 nvidia.com/gpu.compute.minor=0 \
  nvidia.com/cuda.runtime-version.major=12 nvidia.com/cuda.runtime-version.minor=8 \
  nvidia.com/cuda.runtime-version.full=12.8 nvidia.com/cuda.driver-version.full=570.124.06 \
  nvidia.com/gpu.sharing-strategy=none
```

The offer appears within about 15 seconds (the agent's status interval). Remove the fake GPUs with
`kubectl label node $N nvidia.com/gpu.product-` (and the other labels) and a status patch that removes `nvidia.com~1gpu`.

## Why a cluster shows no offers

| Offers show | Cause |
|---|---|
| Nothing for that cluster | No node has a supported GPU model (A40, H100, H200, B200, RTX A6000, RTX 6000 Ada, RTX PRO 6000; MIG slices and other models aren't offered), or the node's CUDA version is below the model's minimum, or GFD hasn't labelled the nodes |
| "agent needs re-install" | The agent's install manifest is older than GPU pods: re-apply it (above) |
| "no StorageClass" | No default StorageClass and none set in the pod settings |
| 0 free | All GPUs of that model are in use, by pods or other workloads, or reserved by pods still waiting to be scheduled (a waiting pod counts its GPUs as taken) |
