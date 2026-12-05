# Installing NUS-IT GPU Cloud on Kubernetes

This guide runs the hub (gateway, hub, portal and the LiteLLM add-on) **inside a Kubernetes cluster**, typically the
same GPU cluster it manages. Use it when there is no separate machine that both users and the cluster can reach. The
single-machine install with Docker Compose is [install.md](install.md); after the install the two work the same way
(portal, hubctl, connecting clusters, models). Design: [ADR 0005](adr/0005-hub-on-kubernetes.md).

> **Pre-alpha.** Fine for a trial on a private network. Don't expose it to the internet with real users or data yet.

## 1. Requirements

- Kubernetes 1.30 or newer and `kubectl` with cluster-admin rights, run from any machine (with `openssl` and `git`).
- A default StorageClass, or one you name with `--storage-class`. The hub needs 5 GiB, the gateway 1 GiB, and Postgres
  5 GiB (with the add-on).
- A CNI that enforces NetworkPolicy (Calico, Cilium, kindnet ≥ 1.30, k3s's built-in one…): the namespace relies on it.
- A way in for users on TCP 443 and 8444 (the pods origin for browser links):
  - **a load balancer** (MetalLB, a cloud): `--expose loadbalancer` (default), or
  - **one node's IP**: `--expose hostport --node <node>`, the simple choice on bare metal. Ports 443 and 8444 must be
    free on that node; if an ingress controller already holds 443 there, pick `--https-port 9443`.
  - **the cluster's Traefik**: `--expose traefik`, when users reach the cluster only through Traefik on 80/443 (no
    other ports or addresses). Traefik routes two names by SNI and passes TLS through to the gateway: the hub
    (`--host`) and the pods origin (`--pods-host`, default `<first label>-pods.<rest>`). Needs Traefik's CRDs
    (`ingressroutetcps.traefik.io`) and both names pointing at Traefik's address.
- GPU nodes: the NVIDIA GPU Operator, as for any connected cluster ([cluster requirements](gpu-pods/cluster-requirements.md)).

## 2. Images

The nodes pull the released images from `ghcr.io/jxdn` (public; the versions are in `versions.env`): `gpucloud-hub`,
`gpucloud-portal`, `gpucloud-agent`, `gpucloud-mockllm` and `gpucloud-podtools` (SSH into pods), each for amd64 and
arm64. The gateway, LiteLLM and Postgres images are public too, pinned by digest. Nodes need outbound HTTPS to
`ghcr.io` and Docker Hub (or a mirror).

**Nodes without internet, or unreleased changes:** build the images on a Docker host of the nodes' architecture from
the source checkouts, then push them to your registry (`--image-repo <registry>/<path> --image-tag <tag>`) or import
them on every node (`--image-tag local`):

```bash
git clone https://github.com/jxdn/gpucloud-platform && make -C gpucloud-platform workspace
make -C gpucloud-hub image-load HUB_IMAGE=ghcr.io/jxdn/gpucloud-hub:local
make -C gpucloud-hub image-load-podtools PODTOOLS_IMAGE=ghcr.io/jxdn/gpucloud-podtools:local
make -C gpucloud-agent image-load AGENT_IMAGE=ghcr.io/jxdn/gpucloud-agent:local MOCKLLM_IMAGE=ghcr.io/jxdn/gpucloud-mockllm:local
make -C gpucloud-portal image-load PORTAL_IMAGE=ghcr.io/jxdn/gpucloud-portal:local
docker save ghcr.io/jxdn/gpucloud-{hub,portal,agent,mockllm,podtools}:local -o gpucloud-images.tar
# on each node (containerd):
sudo ctr -n k8s.io images import gpucloud-images.tar                 # kubeadm
sudo k3s ctr images import gpucloud-images.tar                       # k3s
sudo /var/lib/rancher/rke2/bin/ctr --address /run/k3s/containerd/containerd.sock -n k8s.io images import gpucloud-images.tar  # RKE2
```

## 3. Install

From the `gpucloud-platform` checkout, with `kubectl` pointed at the cluster:

```bash
# bare metal, users reach node gpu-node-1 at 10.0.0.5
deploy/kubernetes/install.sh --host 10.0.0.5 --expose hostport --node gpu-node-1

# with a load balancer and a DNS name pointing at it
deploy/kubernetes/install.sh --host gpu.example.org

# behind the cluster's Traefik: gpu.example.org and gpu-pods.example.org both point at Traefik
deploy/kubernetes/install.sh --host gpu.example.org --expose traefik
```

It writes `deploy/kubernetes/site/` (settings only; git-ignored), creates namespace `gpucloud` and the secrets once,
starts the gateway, copies its CA to the hub, starts the rest and prints the URL. Re-running it is safe: the options
you don't pass again are kept, and the secrets and data are never replaced. `--dry-run` prints the manifests and
changes nothing.

The admin password (user `admin`):

```bash
kubectl -n gpucloud get secret gpucloud-hub -o jsonpath='{.data.HUB_BOOTSTRAP_ADMIN_PASSWORD}' | base64 -d; echo
```

Trust the CA on your computer as in [install.md §4](install.md#4-trust-the-ca) (`https://<host>/ca.pem`).

## 4. Connect the cluster

The same as for any cluster ([install.md §6](install.md#6-connect-a-cluster)): **Admin → Clusters → Add cluster**,
download the CA, and run the install command with `kubectl` pointed at this cluster. The agent dials the gateway's
Service (`https://gateway.gpucloud.svc`), so it doesn't depend on the node IP or the load balancer.

To connect **other clusters** later, they must dial the public URL: re-run the installer with `--agent-url public`
(then re-apply the install command in the clusters already connected).

## 5. Upgrade, back up, uninstall

- **Upgrade:** `git pull` the platform repo (new `versions.env`), then `deploy/kubernetes/install.sh`. With your own
  images: `--image-tag <new>`. The hub upgrades
  its database on start: back it up first.
- **Back up** the hub's database (SQLite in PVC `hub-data`):
  ```bash
  kubectl -n gpucloud exec deploy/hub -- sh -c 'cat /data/hub.db' > hub-$(date +%F).db   # stop users first, or copy while idle
  ```
  Keep the Secrets too (`kubectl -n gpucloud get secret gpucloud-hub gpucloud-litellm -o yaml`, stored safely):
  without `HUB_LITELLM_KEY_SECRET` and `LITELLM_SALT_KEY`, LiteLLM's data can't be used.
- **Uninstall:** remove the agent from connected clusters ([install.md §10](install.md#10-uninstall)), then
  `kubectl delete namespace gpucloud`. That deletes the data, CA and secrets too.

## What runs

| Object | What |
|---|---|
| Deployment/Service `gateway`, PVC `gateway-data` | Caddy: HTTPS on 443 and 8444, its CA (`--tls internal`) |
| Deployment/Service `hub`, PVC `hub-data` | The hub (1 replica, SQLite) |
| Deployment/Service `portal` | The web portal |
| Deployments `litellm`, `litellm-db`, PVC `litellm-db-data` | Token metering add-on |
| Secrets `gpucloud-hub`, `gpucloud-litellm`, `gateway-certs` | Created once by the installer |
| ConfigMaps `gpucloud-ca`, `hub-env-*`, `gateway-env-*`, `gateway-caddyfile-*` | CA for agents, settings, Caddyfile |
| NetworkPolicies | Ingress only to the gateway; hub only from the gateway and LiteLLM |

## Troubleshooting

| Symptom | Fix |
|---|---|
| Pods in `ErrImagePull` / `ImagePullBackOff` | A node can't get the image: push it to a registry or import it on that node (§2) |
| `The Service gateway has no external address` | No load balancer in the cluster: use `--expose hostport --node <node> --host <node IP>` |
| Gateway pod `Pending` with hostport | Port 443 or 8444 is taken on that node: pick `--https-port` / `--pods-port`, or another node |
| PVCs `Pending` | No default StorageClass: pass `--storage-class` |
| `--expose traefik`: the browser gets Traefik's own certificate | The name doesn't match the IngressRouteTCP (`kubectl -n gpucloud get ingressroutetcp gateway -o yaml`), or the request went to another entrypoint than `--traefik-entrypoint` |
| `--expose traefik`: logins fail with `rate_limited` | Behind passthrough every user has Traefik's IP, and the hub allows 30 logins a minute per IP: wait a minute |
| Cluster stays **Pending** after the install command | `kubectl -n hub-system logs deploy/hub-agent`; with `--agent-url public` the node must reach the public URL |
