# Shared settings and helpers for dev-up.sh, dev-down.sh and the e2e scripts.
# Source it; it does not run anything by itself.
# shellcheck shell=bash
# shellcheck disable=SC2034 # the settings are used by the scripts that source this file

PLATFORM_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
WORKSPACE_DIR=$(cd "$PLATFORM_DIR/.." && pwd)

# Local dev state and secrets (gitignored). Everything in it is private to
# the user: created with umask 077, so files are 0600 and folders 0700.
DEV_DIR="$PLATFORM_DIR/.dev"
CA_FILE="$DEV_DIR/ca.pem"
ADMIN_PASSWORD_FILE="$DEV_DIR/admin-password"
KUBECONFIG_FILE="$DEV_DIR/kind-dev-edge-1.kubeconfig"
HUBCTL="$PLATFORM_DIR/bin/hubctl"

CLUSTER_NAME=dev-edge-1
KUBE_CONTEXT=kind-dev-edge-1
DOCKER_NETWORK=kind
GATEWAY_PORT=8443
HUB_PUBLIC_URL="https://localhost:$GATEWAY_PORT"
# 8445, not 8444: a real install on this machine (deploy/install.sh) holds 8444.
GATEWAY_PODS_PORT=${GATEWAY_PODS_PORT:-8445}
HUB_PODS_PUBLIC_URL="https://localhost:$GATEWAY_PODS_PORT"
# What the agent dials. DEV_AGENT_URL overrides it, e.g. a tunnel's public
# https URL for a real cluster, or https://<gateway IP>:8443 when pods can't
# resolve "gateway" (add the IP to DEV_GATEWAY_NAMES too).
HUB_AGENT_URL="${DEV_AGENT_URL:-https://gateway:$GATEWAY_PORT}"
# Where the hub's web shell reaches the hub's kube proxy: the gateway over
# HTTPS, by its name on the Docker network.
HUB_INTERNAL_URL="https://gateway:$GATEWAY_PORT"
# Where Caddy's internal CA keeps its root certificate (volume gateway-data).
GATEWAY_ROOT_CA=/data/caddy/pki/authorities/local/root.crt

# Containers and volumes on the Docker network "kind".
GATEWAY_CONTAINER=gateway
HUB_CONTAINER=hub
PORTAL_CONTAINER=portal
GATEWAY_VOLUME=gateway-data
HUB_VOLUME=hub-data

# The LiteLLM token-metering add-on (spec 12, ADR 0004), on Docker network
# "kind" too: on unless DEV_LITELLM=0, which runs the hub as in MVP-1 (no
# LiteLLM, no metering). Its secrets are generated once: LiteLLM's (master and
# salt key, database password) in litellm.env, the hub's (key-derivation
# secret, upstream key) in hub-litellm.env.
DEV_LITELLM=${DEV_LITELLM:-1}
LITELLM_CONTAINER=litellm
LITELLM_DB_CONTAINER=litellm-db
LITELLM_DB_VOLUME=litellm-db-data
LITELLM_URL="http://$LITELLM_CONTAINER:4000"
LITELLM_ENV_FILE="$DEV_DIR/litellm.env"
HUB_LITELLM_ENV_FILE="$DEV_DIR/hub-litellm.env"

# shellcheck source=versions.env
source "$PLATFORM_DIR/versions.env"

# local_build says whether images and hubctl are built from the sibling repos:
# with LOCAL=1, and always while a component is still at version "dev" (no
# release has been published for it yet, doc 11 §4).
local_build() {
	[[ "${LOCAL:-}" == 1 ]] && return 0
	local v
	for v in "$HUB_VERSION" "$AGENT_VERSION" "$MOCKLLM_VERSION" "$PORTAL_VERSION" "$CLI_VERSION"; do
		[[ "$v" == dev ]] && return 0
	done
	return 1
}

# Image names: the local builds (make image-load in each repo) or the
# published release images from versions.env.
if local_build; then
	HUB_IMAGE=gpucloud-hub:dev
	AGENT_IMAGE=gpucloud-agent:dev
	MOCKLLM_IMAGE=gpucloud-mockllm:dev
	PORTAL_IMAGE=gpucloud-portal:dev
	PODTOOLS_IMAGE=gpucloud-podtools:dev
else
	HUB_IMAGE="ghcr.io/jxdn/gpucloud-hub:$HUB_VERSION"
	AGENT_IMAGE="ghcr.io/jxdn/gpucloud-agent:$AGENT_VERSION"
	MOCKLLM_IMAGE="ghcr.io/jxdn/gpucloud-mockllm:$MOCKLLM_VERSION"
	PORTAL_IMAGE="ghcr.io/jxdn/gpucloud-portal:$PORTAL_VERSION"
	PODTOOLS_IMAGE="ghcr.io/jxdn/gpucloud-podtools:$PODTOOLS_VERSION"
fi

if [[ -t 1 ]]; then
	C_OK=$'\033[32m' C_ERR=$'\033[31m' C_DIM=$'\033[2m' C_OFF=$'\033[0m'
else
	C_OK='' C_ERR='' C_DIM='' C_OFF=''
fi

SCRIPT_START=$SECONDS

log() { printf '%s[%4ds]%s %s\n' "$C_DIM" "$((SECONDS - SCRIPT_START))" "$C_OFF" "$*"; }
ok() { printf '%s[%4ds]%s %s✔%s %s\n' "$C_DIM" "$((SECONDS - SCRIPT_START))" "$C_OFF" "$C_OK" "$C_OFF" "$*"; }
err() { printf '%s✘ %s%s\n' "$C_ERR" "$*" "$C_OFF" >&2; }
die() {
	err "$*"
	exit 1
}

need_tools() {
	local t
	for t in "$@"; do
		command -v "$t" >/dev/null 2>&1 || die "$t is required but not on PATH"
	done
}

# wait_until <seconds> <description> <command...>: run the command every 2 s
# until it succeeds; fail after the timeout.
wait_until() {
	local timeout=$1 what=$2
	shift 2
	local deadline=$((SECONDS + timeout))
	until "$@" >/dev/null 2>&1; do
		if ((SECONDS >= deadline)); then
			err "timed out after ${timeout}s waiting for $what"
			return 1
		fi
		sleep 2
	done
}

# kc runs kubectl against the kind cluster directly (not through the hub),
# with the cluster's own admin kubeconfig in .dev.
kc() { kubectl --kubeconfig "$KUBECONFIG_FILE" --context "$KUBE_CONTEXT" "$@"; }

# hcurl is curl against the gateway, trusting only the dev CA.
hcurl() { curl --cacert "$CA_FILE" --proto '=https' --silent --show-error "$@"; }

# random_secret prints 32 random hex characters (passwords, never logged).
random_secret() { openssl rand -hex 16; }
