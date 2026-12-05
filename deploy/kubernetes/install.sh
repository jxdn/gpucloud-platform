#!/usr/bin/env bash
# deploy/kubernetes/install.sh: install NUS-IT GPU Cloud (gateway, hub, portal
# and the LiteLLM add-on) into a Kubernetes cluster (ADR 0005,
# docs/install-kubernetes.md). The single-machine install is ../install.sh.
#
# Writes site/ (a kustomization on top of base/ with your settings; no
# secrets), creates the secrets once in the cluster (never replaced), starts
# the gateway, copies its CA to the hub and applies the rest.
# Safe to re-run: settings you don't pass again are kept from site/settings.env.
# Works with bash 3.2 (macOS) and later.
set -euo pipefail
umask 077

K8S_DIR=$(cd "$(dirname "$0")" && pwd)
DEPLOY_DIR=$(dirname "$K8S_DIR")
PLATFORM_DIR=$(dirname "$DEPLOY_DIR")
SITE_DIR=$K8S_DIR/site
SETTINGS=$SITE_DIR/settings.env
VERSIONS_FILE=$PLATFORM_DIR/versions.env
CADDY_ROOT=/data/caddy/pki/authorities/local/root.crt

usage() {
	cat <<'EOF'
Usage: deploy/kubernetes/install.sh --host NAME [options]

Installs (or updates) NUS-IT GPU Cloud in the cluster kubectl points at.

Options:
  --host NAME           name in the hub URL: a DNS name, <a-b-c-d>.sslip.io or an IP
                        (the load balancer's IP, or the node's IP with --expose hostport)
  --expose MODE         how users reach the gateway:
                          loadbalancer (default): a Service of type LoadBalancer
                          hostport: ports on one node (--node), for clusters without a load balancer
                          clusterip: nothing outside; bring your own (or kubectl port-forward)
                          traefik: behind the cluster's Traefik, by host name with TLS passthrough
                            (IngressRouteTCP); the pods origin gets its own name (--pods-host)
  --node NAME           the node for --expose hostport (its IP is usually --host)
  --https-port N        public HTTPS port (default 443)
  --pods-port N         public port of the pods origin for browser links (default 8444; with
                        --expose traefik the gateway Service's port, the public one is 443)
  --pods-host NAME      the pods origin's own name (default: --host; with --expose traefik
                        <first label>-pods.<rest>, e.g. gpucloud-pods.example.org)
  --traefik-entrypoint NAME  Traefik's TLS entrypoint for --expose traefik (default websecure)
  --tls MODE            internal (default): the gateway's own CA
                        files: your certificate (--cert, --key, optional --ca)
  --cert FILE --key FILE  certificate chain and key for --tls files (Secret gateway-certs)
  --ca FILE             CA chain clients need to trust your certificate (--tls files, private CA)
  --extra-names "A B"   more names (or IPs) on the certificate
  --agent-url URL       what cluster agents dial: in-cluster (default with --tls internal:
                        the gateway's Service, for agents in this cluster), public (the hub
                        URL; needed for agents in other clusters) or https://<host>[:port]
  --namespace NAME      namespace (default gpucloud)
  --image-repo REPO     where the gpucloud images are (default ghcr.io/jxdn)
  --image-tag TAG       tag of the hub, portal, agent and mockllm images (default: versions.env)
  --pod-tools-image REF gpucloud-podtools image for SSH into GPU pods (pin it by digest); "-" = off
  --storage-class NAME  StorageClass for the hub's, gateway's and Postgres' disks (default: the cluster's)
  --trusted-proxies CIDRS  addresses whose X-Forwarded-For the hub believes (default: private ranges;
                        NetworkPolicies let only the gateway reach the hub)
  --mock / --no-mock    offer the "mock" runtime (a tiny fake model server, for testing)
  --litellm / --no-litellm  token metering add-on (LiteLLM + Postgres, on by default)
  --context NAME        kubectl context (default: the current one)
  --dry-run             print the manifests it would apply, change nothing
  -h, --help            this help

Examples:
  deploy/kubernetes/install.sh --host 10.0.0.5 --expose hostport --node gpu-node-1 \
    --image-repo registry.example.org/gpucloud --image-tag v0.1.0
  deploy/kubernetes/install.sh --host gpu.example.org --tls files --cert cert.pem --key key.pem
EOF
}

die() {
	echo "install: $*" >&2
	exit 1
}
step() { printf '==> %s\n' "$*"; }
old() { if [[ -f "$SETTINGS" ]]; then sed -n "s/^$1=//p" "$SETTINGS" | tail -n 1; fi; }
version_of() { sed -n "s/^$1=//p" "$VERSIONS_FILE" | tail -n 1; }
valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
rand() { openssl rand -hex "$1"; }

opt_host='' opt_expose='' opt_node='' opt_https='' opt_pods='' opt_tls='' opt_cert='' opt_key='' opt_ca=''
opt_extra='' opt_extra_set=0 opt_agent='' opt_ns='' opt_repo='' opt_tag='' opt_tools='' opt_sc=''
opt_proxies='' opt_mock='' opt_litellm='' opt_context='' opt_pods_host='' opt_entry='' dry_run=0
while (($#)); do
	case "$1" in
	--host) opt_host=${2:?--host needs a value}; shift ;;
	--expose) opt_expose=${2:?}; shift ;;
	--node) opt_node=${2:?}; shift ;;
	--https-port) opt_https=${2:?}; shift ;;
	--pods-port) opt_pods=${2:?}; shift ;;
	--pods-host) opt_pods_host=${2:?}; shift ;;
	--traefik-entrypoint) opt_entry=${2:?}; shift ;;
	--tls) opt_tls=${2:?}; shift ;;
	--cert) opt_cert=${2:?}; shift ;;
	--key) opt_key=${2:?}; shift ;;
	--ca) opt_ca=${2:?}; shift ;;
	--extra-names) opt_extra=${2-}; opt_extra_set=1; shift ;;
	--agent-url) opt_agent=${2:?}; shift ;;
	--namespace) opt_ns=${2:?}; shift ;;
	--image-repo) opt_repo=${2:?}; shift ;;
	--image-tag) opt_tag=${2:?}; shift ;;
	--pod-tools-image) opt_tools=${2:?}; shift ;;
	--storage-class) opt_sc=${2:?}; shift ;;
	--trusted-proxies) opt_proxies=${2:?}; shift ;;
	--mock) opt_mock=true ;;
	--no-mock) opt_mock=false ;;
	--litellm) opt_litellm=true ;;
	--no-litellm) opt_litellm=false ;;
	--context) opt_context=${2:?}; shift ;;
	--dry-run) dry_run=1 ;;
	-h | --help) usage; exit 0 ;;
	*) die "unknown option $1 (see --help)" ;;
	esac
	shift
done

# --- Settings: options, else site/settings.env, else defaults ----------------
host=${opt_host:-$(old HOST)}
expose=${opt_expose:-$(old EXPOSE)}; expose=${expose:-loadbalancer}
node=${opt_node:-$(old NODE)}
https_port=${opt_https:-$(old HTTPS_PORT)}; https_port=${https_port:-443}
pods_port=${opt_pods:-$(old PODS_PORT)}; pods_port=${pods_port:-8444}
pods_host_set=${opt_pods_host:-$(old PODS_HOST)} # saved only when chosen, not when derived
pods_host=$pods_host_set
entry=${opt_entry:-$(old TRAEFIK_ENTRYPOINT)}; entry=${entry:-websecure}
tls=${opt_tls:-$(old TLS)}; tls=${tls:-internal}
if ((opt_extra_set)); then extra=$opt_extra; else extra=$(old EXTRA_NAMES); fi
ns=${opt_ns:-$(old NAMESPACE)}; ns=${ns:-gpucloud}
repo=${opt_repo:-$(old IMAGE_REPO)}; repo=${repo:-ghcr.io/jxdn}
tag=${opt_tag:-$(old IMAGE_TAG)}
tools=${opt_tools:-$(old POD_TOOLS_IMAGE)}; [[ "$tools" != - ]] || tools=''
sc=${opt_sc:-$(old STORAGE_CLASS)}
proxies=${opt_proxies:-$(old TRUSTED_PROXIES)}; proxies=${proxies:-10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,100.64.0.0/10}
mock=${opt_mock:-$(old MOCK)}; mock=${mock:-false}
litellm=${opt_litellm:-$(old LITELLM)}; litellm=${litellm:-true}
context=${opt_context:-$(old CONTEXT)}
agent=${opt_agent:-$(old AGENT_URL)}
if [[ -z "$agent" ]]; then
	if [[ "$tls" == internal ]]; then agent=in-cluster; else agent=public; fi
fi

[[ -n "$host" ]] || die "--host is needed (see --help)"
[[ "$host" =~ ^[A-Za-z0-9.-]+$ ]] || die "--host: a DNS name or an IPv4 address"
case "$expose" in
loadbalancer | clusterip) ;;
hostport) [[ -n "$node" ]] || die "--expose hostport needs --node" ;;
traefik)
	[[ "$host" == *.* && ! "$host" =~ ^[0-9.]+$ ]] || die "--expose traefik routes by name: --host must be a DNS name"
	[[ -n "$pods_host" ]] || pods_host=${host%%.*}-pods.${host#*.}
	[[ "$pods_host" != "$host" ]] || die "--expose traefik: --pods-host must differ from --host (one port, two origins)"
	;;
*) die "--expose: loadbalancer, hostport, clusterip or traefik" ;;
esac
pods_host=${pods_host:-$host}
[[ "$pods_host" =~ ^[A-Za-z0-9.-]+$ ]] || die "--pods-host: a DNS name"
[[ "$entry" =~ ^[A-Za-z0-9_-]+$ ]] || die "--traefik-entrypoint: an entrypoint name"
[[ -z "$node" || "$node" =~ ^[a-z0-9.-]+$ ]] || die "--node: a node name"
valid_port "$https_port" || die "--https-port: a port number"
valid_port "$pods_port" || die "--pods-port: a port number"
[[ "$https_port" != "$pods_port" ]] || die "--https-port and --pods-port must differ"
case "$tls" in internal | files) ;; acme) die "--tls acme isn't supported on Kubernetes yet: use internal or files" ;; *) die "--tls: internal or files" ;; esac
[[ -z "$extra" || "$extra" =~ ^[A-Za-z0-9.\ -]+$ ]] || die "--extra-names: names and IPs separated by spaces"
[[ "$ns" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "--namespace: a DNS label"
[[ "$repo" =~ ^[a-z0-9][a-z0-9./:_-]*$ ]] || die "--image-repo: e.g. ghcr.io/jxdn or registry.example.org/gpucloud"
[[ -z "$tag" || "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "--image-tag: an image tag"
[[ -z "$tools" || "$tools" =~ ^[a-z0-9][A-Za-z0-9./:@_-]*$ ]] || die "--pod-tools-image: an image reference"
[[ -z "$sc" || "$sc" =~ ^[a-z0-9.-]+$ ]] || die "--storage-class: a StorageClass name"
[[ "$proxies" =~ ^[0-9A-Fa-f.:/,]+$ ]] || die "--trusted-proxies: CIDRs separated by commas"
[[ "$context" =~ ^[A-Za-z0-9@._:/-]*$ ]] || die "--context: a kubectl context name"
case "$agent" in in-cluster | public) ;; https://*) [[ "$agent" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "--agent-url: https://<host>[:port]" ;; *) die "--agent-url: in-cluster, public or https://<host>[:port]" ;; esac
[[ "$agent" != in-cluster || "$tls" == internal ]] || die "--agent-url in-cluster needs --tls internal (your certificate doesn't name the Service); use public"
[[ -z "$opt_ca" || -s "$opt_ca" ]] || die "--ca: $opt_ca is empty or missing"
if [[ -n "$opt_cert$opt_key" ]]; then
	[[ "$tls" == files ]] || die "--cert and --key go with --tls files"
	[[ -s "$opt_cert" && -s "$opt_key" ]] || die "--cert and --key: both files are needed"
fi

# Images: one tag for all (--image-tag) or the versions in versions.env.
hub_tag=${tag:-$(version_of HUB_VERSION)}
portal_tag=${tag:-$(version_of PORTAL_VERSION)}
agent_tag=${tag:-$(version_of AGENT_VERSION)}
mock_tag=${tag:-$(version_of MOCKLLM_VERSION)}
# SSH into GPU pods: on the first install, the released gpucloud-podtools
# (afterwards the saved choice; --pod-tools-image - turns it off).
tools_tag=${tag:-$(version_of PODTOOLS_VERSION)}
if [[ -z "$opt_tools" && ! -f "$SETTINGS" && "$tools_tag" != dev ]]; then
	tools=$repo/gpucloud-podtools:$tools_tag
fi
if [[ -z "$tag" && "$hub_tag" == dev ]]; then
	die "versions.env has no released versions yet: build the images (deploy/install.sh --local-images builds
  them on a Docker host), push them to a registry your nodes can pull from (or load them into every node)
  and pass --image-repo and --image-tag"
fi

port_suffix=''
[[ "$https_port" == 443 ]] || port_suffix=":$https_port"
svc=gateway.$ns.svc
public_url=https://$host$port_suffix
if [[ "$expose" == traefik ]]; then
	pods_url=https://$pods_host$port_suffix # its own name on the same public port
else
	pods_url=https://$pods_host:$pods_port
fi
names="$svc $svc.cluster.local${extra:+ $extra}"
if [[ "$tls" == internal ]]; then
	# The certificate names the Service too, so the hub's web shell (and
	# in-cluster agents) reach the gateway without leaving the cluster.
	internal_url=https://$svc$port_suffix
	ca_file=/etc/gpucloud/ca.pem
else
	internal_url=$public_url
	ca_file=''
	[[ -z "$opt_ca$(old CA_SET)" ]] || ca_file=/etc/gpucloud/ca.pem
fi
case "$agent" in in-cluster) agent_url=$internal_url ;; public) agent_url=$public_url ;; *) agent_url=$agent ;; esac

# --- site/: the kustomization with these settings ---------------------------
out=$SITE_DIR
((dry_run)) && out=$K8S_DIR/.site-dry-run
rm -rf "$out.tmp"
mkdir -p "$out.tmp"
cp "$DEPLOY_DIR/gateway/Caddyfile" "$out.tmp/Caddyfile"
{
	echo "GATEWAY_HOST=$host"
	echo "GATEWAY_TLS=$tls"
	echo "GATEWAY_EXTRA_NAMES=$names"
	# Inside the pod; the public ports are the Service's (or hostPorts).
	echo "GATEWAY_HTTPS_PORT=443"
	echo "GATEWAY_PODS_PORT=8444"
	echo "GATEWAY_PODS_HOST=$pods_host"
} >"$out.tmp/gateway.env"
{
	echo "HUB_PUBLIC_URL=$public_url"
	echo "HUB_AGENT_URL=$agent_url"
	echo "HUB_INTERNAL_URL=$internal_url"
	echo "HUB_PODS_PUBLIC_URL=$pods_url"
	echo "HUB_AGENT_CA_FILE=$ca_file"
	echo "HUB_AGENT_IMAGE=$repo/gpucloud-agent:$agent_tag"
	echo "HUB_MOCK_IMAGE=$repo/gpucloud-mockllm:$mock_tag"
	echo "HUB_ENABLE_MOCK_RUNTIME=$mock"
	echo "HUB_TRUSTED_PROXIES=$proxies"
	echo "HUB_POD_TOOLS_IMAGE=$tools"
	if [[ "$litellm" == true ]]; then echo "HUB_LITELLM_URL=http://litellm:4000"; fi
} >"$out.tmp/hub.env"

if [[ "$expose" == traefik ]]; then
	# Traefik routes by SNI and passes TLS through: the gateway keeps its own
	# certificate, and WebSockets and the agent tunnel pass unchanged.
	bt='`'
	cat >"$out.tmp/traefik.yaml" <<EOF
apiVersion: traefik.io/v1alpha1
kind: IngressRouteTCP
metadata:
  name: gateway
  labels:
    app.kubernetes.io/name: gateway
spec:
  entryPoints: [$entry]
  routes:
    - match: HostSNI(${bt}$host${bt})
      services:
        - {name: gateway, port: $https_port}
    - match: HostSNI(${bt}$pods_host${bt})
      services:
        - {name: gateway, port: $pods_port}
  tls:
    passthrough: true
EOF
fi
svc_type=LoadBalancer
[[ "$expose" == loadbalancer ]] || svc_type=ClusterIP
{
	cat <<EOF
# Written by install.sh; re-run it instead of editing (settings: settings.env).
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: $ns
resources:
  - ../base
EOF
	if [[ "$expose" == traefik ]]; then echo "  - traefik.yaml"; fi
	if [[ "$litellm" == true ]]; then printf 'components:\n  - ../litellm\n'; fi
	cat <<EOF
configMapGenerator:
  - name: gateway-caddyfile
    files: [Caddyfile]
    options:
      labels: {app.kubernetes.io/name: gateway}
  - name: gateway-env
    envs: [gateway.env]
    options:
      labels: {app.kubernetes.io/name: gateway}
  - name: hub-env
    envs: [hub.env]
images:
  - name: ghcr.io/jxdn/gpucloud-hub
    newName: $repo/gpucloud-hub
    newTag: "$hub_tag"
  - name: ghcr.io/jxdn/gpucloud-portal
    newName: $repo/gpucloud-portal
    newTag: "$portal_tag"
patches:
  - target: {kind: Service, name: gateway}
    patch: |-
      - {op: replace, path: /spec/type, value: $svc_type}
      - op: replace
        path: /spec/ports
        value:
          - {name: https, port: $https_port, targetPort: https}
          - {name: pods, port: $pods_port, targetPort: pods}
EOF
	if [[ "$expose" == hostport ]]; then
		cat <<EOF
  - target: {kind: Deployment, name: gateway}
    patch: |-
      - op: add
        path: /spec/template/spec/nodeSelector
        value: {kubernetes.io/hostname: $node}
      - op: replace
        path: /spec/template/spec/containers/0/ports
        value:
          - {name: https, containerPort: 443, hostPort: $https_port}
          - {name: pods, containerPort: 8444, hostPort: $pods_port}
EOF
	fi
	if [[ -n "$sc" ]]; then
		cat <<EOF
  - target: {kind: PersistentVolumeClaim}
    patch: |-
      - {op: add, path: /spec/storageClassName, value: $sc}
EOF
	fi
} >"$out.tmp/kustomization.yaml"
{
	echo "HOST=$host"
	echo "EXPOSE=$expose"
	echo "NODE=$node"
	echo "HTTPS_PORT=$https_port"
	echo "PODS_PORT=$pods_port"
	echo "PODS_HOST=$pods_host_set"
	echo "TRAEFIK_ENTRYPOINT=$entry"
	echo "TLS=$tls"
	echo "EXTRA_NAMES=$extra"
	echo "AGENT_URL=$agent"
	echo "NAMESPACE=$ns"
	echo "IMAGE_REPO=$repo"
	echo "IMAGE_TAG=$tag"
	echo "POD_TOOLS_IMAGE=${tools:--}"
	echo "STORAGE_CLASS=$sc"
	echo "TRUSTED_PROXIES=$proxies"
	echo "MOCK=$mock"
	echo "LITELLM=$litellm"
	echo "CONTEXT=$context"
	if [[ -n "$opt_ca$(old CA_SET)" ]]; then echo "CA_SET=1"; fi
} >"$out.tmp/settings.env"
rm -rf "$out"
mv "$out.tmp" "$out"

kube() { if [[ -n "$context" ]]; then kubectl --context "$context" "$@"; else kubectl "$@"; fi; }
kn() { kube -n "$ns" "$@"; }

if ((dry_run)); then
	kube kustomize "$out"
	rm -rf "$out"
	exit 0
fi

step "Settings (saved in $SETTINGS)"
echo "  Hub URL      $public_url"
echo "  Pods origin  $pods_url"
echo "  Agents dial  $agent_url"
echo "  Exposed by   $expose${node:+ (node $node)}"
echo "  Images       $repo/gpucloud-{hub,portal}:$hub_tag, agent $agent_tag"

command -v kubectl >/dev/null || die "kubectl is needed"
command -v openssl >/dev/null || die "openssl is needed"
kube get --raw /readyz --request-timeout=15s >/dev/null || die "can't reach the cluster with kubectl${context:+ (context $context)}"
if [[ "$expose" == traefik ]]; then
	kube get crd ingressroutetcps.traefik.io >/dev/null 2>&1 || die "--expose traefik needs Traefik's CRDs (ingressroutetcps.traefik.io) in the cluster"
fi

# --- Namespace and secrets (created once, never replaced) --------------------
step "Namespace $ns and secrets"
kube get namespace "$ns" >/dev/null 2>&1 || kube create namespace "$ns" --save-config >/dev/null
has_secret() { kn get secret "$1" >/dev/null 2>&1; }
secret_key() { kn get secret "$1" -o "jsonpath={.data.$2}" | openssl base64 -d -A; }
if ! has_secret gpucloud-hub; then
	kn create -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: gpucloud-hub
  labels: {app.kubernetes.io/part-of: gpucloud}
stringData:
  HUB_BOOTSTRAP_ADMIN_PASSWORD: "$(rand 16)"
EOF
	echo "  generated the admin password (user admin) in Secret gpucloud-hub"
fi
if [[ "$litellm" == true ]]; then
	if ! has_secret gpucloud-litellm; then
		db_password=$(rand 24)
		kn create -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: gpucloud-litellm
  labels: {app.kubernetes.io/part-of: gpucloud}
stringData:
  LITELLM_MASTER_KEY: "sk-$(rand 24)"
  LITELLM_SALT_KEY: "sk-$(rand 24)"
  POSTGRES_PASSWORD: "$db_password"
  DATABASE_URL: "postgresql://litellm:$db_password@litellm-db:5432/litellm"
EOF
		unset db_password
		echo "  generated the LiteLLM add-on's secrets in Secret gpucloud-litellm"
	fi
	master_key=$(secret_key gpucloud-litellm LITELLM_MASTER_KEY)
	hub_key=$(secret_key gpucloud-hub HUB_LITELLM_MASTER_KEY 2>/dev/null || true)
	if [[ -z "$hub_key" ]]; then
		kn patch secret gpucloud-hub --type merge --patch-file /dev/stdin >/dev/null <<EOF
{"stringData": {"HUB_LITELLM_MASTER_KEY": "$master_key", "HUB_LITELLM_KEY_SECRET": "$(rand 32)", "HUB_UPSTREAM_KEY": "$(rand 32)"}}
EOF
	elif [[ "$hub_key" != "$master_key" ]]; then
		die "HUB_LITELLM_MASTER_KEY (Secret gpucloud-hub) differs from LITELLM_MASTER_KEY (Secret gpucloud-litellm): make them equal"
	fi
	unset master_key hub_key
fi
if [[ -n "$opt_cert" ]]; then
	verb=create
	has_secret gateway-certs && verb=replace
	kn create secret tls gateway-certs --cert "$opt_cert" --key "$opt_key" --dry-run=client -o yaml |
		kn "$verb" -f - >/dev/null
	echo "  stored the certificate in Secret gateway-certs"
elif [[ "$tls" == files ]] && ! has_secret gateway-certs; then
	die "--tls files needs --cert and --key the first time"
fi

# --- Gateway first: in --tls internal mode it makes the CA the hub needs ------
step "Gateway"
kube apply -k "$out" -l app.kubernetes.io/name=gateway >/dev/null
kn rollout status deployment/gateway --timeout=5m

ca_tmp=$(mktemp)
trap 'rm -f "$ca_tmp"' EXIT
if [[ "$tls" == internal ]]; then
	for _ in $(seq 1 60); do
		kn exec deployment/gateway -c caddy -- cat "$CADDY_ROOT" >"$ca_tmp" 2>/dev/null && [[ -s "$ca_tmp" ]] && break
		sleep 2
	done
	[[ -s "$ca_tmp" ]] || die "the gateway made no CA in 2 minutes: kubectl -n $ns logs deployment/gateway"
elif [[ -n "$opt_ca" ]]; then
	cp "$opt_ca" "$ca_tmp"
else
	kn get configmap gpucloud-ca -o 'jsonpath={.data.ca\.pem}' >"$ca_tmp" 2>/dev/null || true
fi
old_ca=$(kn get configmap gpucloud-ca -o 'jsonpath={.data.ca\.pem}' 2>/dev/null || true)
hub_existed=0
kn get deployment hub >/dev/null 2>&1 && hub_existed=1
if [[ "$old_ca" != "$(cat "$ca_tmp")" ]] || ! kn get configmap gpucloud-ca >/dev/null 2>&1; then
	kn create configmap gpucloud-ca --from-file=ca.pem="$ca_tmp" --dry-run=client -o yaml |
		kube label --local -f - app.kubernetes.io/part-of=gpucloud -o yaml | kn apply -f - >/dev/null
	echo "  CA for agents stored in ConfigMap gpucloud-ca"
	ca_changed=1
else
	ca_changed=0
fi

# --- Everything else -----------------------------------------------------------
step "Hub and portal$([[ "$litellm" == true ]] && echo ", LiteLLM add-on")"
kube apply -k "$out" >/dev/null
# The hub reads the CA at start: restart it when the CA changed under it.
if ((hub_existed && ca_changed)); then kn rollout restart deployment/hub >/dev/null; fi
kn rollout status deployment/hub --timeout=5m
kn rollout status deployment/portal --timeout=3m
if [[ "$litellm" == true ]]; then
	kn rollout status deployment/litellm-db --timeout=5m
	kn rollout status deployment/litellm --timeout=10m || echo "  ! LiteLLM isn't ready yet (first start can take minutes): kubectl -n $ns get pods"
fi

step "Done"
echo "  Portal       $public_url  (user admin)"
echo "  Password     kubectl -n $ns get secret gpucloud-hub -o jsonpath='{.data.HUB_BOOTSTRAP_ADMIN_PASSWORD}' | base64 -d; echo"
if [[ -s "$ca_tmp" ]]; then
	echo "  CA           $public_url/ca.pem  ($(openssl x509 -in "$ca_tmp" -noout -fingerprint -sha256 | sed 's/.*=//'))"
fi
if [[ "$expose" == loadbalancer ]]; then
	lb=''
	for _ in $(seq 1 30); do
		lb=$(kn get service gateway -o 'jsonpath={.status.loadBalancer.ingress[0].ip}{.status.loadBalancer.ingress[0].hostname}')
		[[ -z "$lb" ]] || break
		sleep 2
	done
	if [[ -n "$lb" ]]; then
		echo "  Load balancer $lb  (--host must resolve to it)"
	else
		echo "  ! The Service gateway has no external address yet. Without a load balancer (MetalLB, a cloud),"
		echo "    re-run with --expose hostport --node <node> --host <that node's IP>."
	fi
fi
if [[ "$expose" == traefik ]]; then
	echo "  Names        point $host and $pods_host at Traefik's address (DNS, or a hosts-file line)"
fi
echo "  Next         connect this cluster: portal Admin → Clusters → Add cluster, then run its install command"
echo "               (docs/install-kubernetes.md)."
