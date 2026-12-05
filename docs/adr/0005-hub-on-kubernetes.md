# ADR 0005: The hub on Kubernetes

**Status:** accepted · **Date:** 2026-12-05

## Context

The first real deployment has a single GPU cluster and no separate VM that both users and the cluster can reach. The
hub has to run inside that cluster. Until now the only install was Docker Compose on one machine
(`deploy/install.sh`), and MVP-1 rules out Helm (AGENTS.md).

## Decision

**Plain manifests with kustomize** under `deploy/kubernetes/`. kustomize is built into kubectl, so this adds no new
dependency. **`deploy/kubernetes/install.sh`** writes the site-specific part and applies it.

- **The same components as compose**, in one namespace (default `gpucloud`): the Caddy gateway (the same
  `deploy/gateway/Caddyfile`, which keeps TLS, the pods origin and log redaction in one place), the hub, the portal, and
  the LiteLLM add-on as a kustomize component (`--no-litellm` leaves it out). Images and pins are the same as compose
  (ADR 0002).
- **The hub has one replica and uses the `Recreate` strategy**, with SQLite on a ReadWriteOnce PVC. It runs as uid
  10001 with no capabilities and without the cluster's service-account token: it reaches clusters, this one included,
  only through agents.
- **Users reach the gateway** through a LoadBalancer Service (default), hostPorts on one node (`--expose hostport`, for
  bare-metal clusters without a load balancer), the cluster's Traefik (`--expose traefik`: an IngressRouteTCP with
  SNI routing and TLS passthrough, for clusters reachable only through Traefik on 80/443; the pods origin then gets its
  own name on 443, `GATEWAY_PODS_HOST`, since another host is another origin), or nothing (`--expose clusterip`, bring
  your own). Inside the pod Caddy always listens on 443 and 8444, and the public ports map onto those.
- **TLS:** `internal` (Caddy's CA, on the gateway's PVC) or `files` (Secret `gateway-certs`). ACME is left out for
  now, because it needs port 80 reachable from the internet. With `internal`, the certificate also names the
  gateway's Service. The hub's web shell (`HUB_INTERNAL_URL`) and, by default, agents (`HUB_AGENT_URL`, `--agent-url
  in-cluster`) then reach the hub without leaving the cluster. Agents in other clusters need `--agent-url public`.
- **The installer creates the secrets once**, directly in the cluster (Secrets `gpucloud-hub`, `gpucloud-litellm`), and
  never replaces them. It never applies them with `kubectl apply`, so no secret value lands in a last-applied
  annotation. `site/` holds only settings and is git-ignored.
- **The CA:** the installer starts the gateway first, copies Caddy's root to ConfigMap `gpucloud-ca` (mounted at
  `HUB_AGENT_CA_FILE`), and only then starts the hub. When the CA changes, it restarts the hub.
- **NetworkPolicies:** the namespace denies ingress by default. Only the gateway is open. The hub accepts traffic from
  the gateway (8080, 8082) and from LiteLLM (8081), LiteLLM from the hub, and Postgres from LiteLLM. This is what makes
  the default `HUB_TRUSTED_PROXIES` (private ranges) safe.

## Consequences

- One manifest set, one Caddyfile: changes to routes or TLS apply to both installs.
- The hub lives in the cluster it manages. Hub admins get `cluster-admin` there through the agent, so they can read
  the hub's own Secrets. That's the same trust as running the VM. If the cluster is down, the portal is down too.
- Images must be pullable by the nodes. Until releases are on a registry, build them and push them to a registry
  (or import them into each node's container runtime).
- Helm can come later if a spec needs it; the base manifests convert directly.
