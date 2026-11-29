#!/usr/bin/env bash
# up.sh: start the single-VM deployment (compose.yaml). ../install.sh writes
# .env and runs this; it is also fine to run by hand. Generates the admin
# password once (.env.hub, mode 0600; never replaced) and, in
# GATEWAY_TLS=internal mode, copies the gateway's root CA to ./ca/ca.pem before
# the hub starts, so agents and hubctl can trust it.
set -euo pipefail
umask 077
cd "$(dirname "$0")"

[[ -f .env ]] || { echo "run ../install.sh, or copy .env.example to .env and fill it in first" >&2; exit 1; }
# shellcheck disable=SC1091
source .env
# Let's Encrypt needs plain HTTP on port 80 (compose.http.yaml).
if [[ "${GATEWAY_TLS:-}" == acme && ":${COMPOSE_FILE:-compose.yaml}:" != *":compose.http.yaml:"* ]]; then
	export COMPOSE_FILE="${COMPOSE_FILE:-compose.yaml}:compose.http.yaml"
	echo "GATEWAY_TLS=acme: publishing port 80 too (add COMPOSE_FILE=$COMPOSE_FILE to .env to make that explicit)."
fi
mkdir -p ca certs
chmod 0755 ca

if [[ ! -s .env.hub ]]; then
	printf 'HUB_BOOTSTRAP_ADMIN_PASSWORD=%s\n' "$(openssl rand -hex 16)" >.env.hub
	echo "Generated the admin password in $(pwd)/.env.hub (user admin)."
fi
chmod 0600 .env.hub

# Add-on "litellm" (COMPOSE_PROFILES=litellm): its secrets, generated once and
# never replaced. LITELLM_SALT_KEY encrypts what LiteLLM stores, and the hub
# derives every virtual key from HUB_LITELLM_KEY_SECRET (spec 12 §3).
add_hub_secret() { # add_hub_secret <name> <value>: only when .env.hub lacks it
	grep -q "^$1=" .env.hub || printf '%s=%s\n' "$1" "$2" >>.env.hub
}
if [[ ",${COMPOSE_PROFILES:-}," == *",litellm,"* ]]; then
	if [[ ! -s .env.litellm ]]; then
		db_password=$(openssl rand -hex 24)
		{
			printf 'LITELLM_MASTER_KEY=sk-%s\n' "$(openssl rand -hex 24)"
			printf 'LITELLM_SALT_KEY=sk-%s\n' "$(openssl rand -hex 24)"
			printf 'POSTGRES_PASSWORD=%s\n' "$db_password"
			printf 'DATABASE_URL=postgresql://litellm:%s@litellm-db:5432/litellm\n' "$db_password"
		} >.env.litellm
		echo "Generated the LiteLLM add-on's secrets in $(pwd)/.env.litellm."
	fi
	chmod 0600 .env.litellm
	master_key=$(sed -n 's/^LITELLM_MASTER_KEY=//p' .env.litellm)
	add_hub_secret HUB_LITELLM_MASTER_KEY "$master_key"
	add_hub_secret HUB_LITELLM_KEY_SECRET "$(openssl rand -hex 32)"
	add_hub_secret HUB_UPSTREAM_KEY "$(openssl rand -hex 32)"
	[[ "$(sed -n 's/^HUB_LITELLM_MASTER_KEY=//p' .env.hub)" == "$master_key" ]] || {
		echo "HUB_LITELLM_MASTER_KEY in .env.hub differs from LITELLM_MASTER_KEY in .env.litellm: make them equal" >&2
		exit 1
	}
	unset master_key db_password
	# OpenSSL in the LiteLLM image dies with SIGILL on some ARM CPUs that
	# advertise features the VM doesn't allow (seen: Apple M4 under colima).
	# If so, skip its CPU feature probe there; other machines are unchanged.
	if ! grep -q '^OPENSSL_armcap=' .env.litellm &&
		! docker compose run --rm --no-deps -T --entrypoint openssl litellm version >/dev/null 2>&1; then
		printf '# Added by up.sh: OpenSSL in the LiteLLM image crashed on this CPU without it.\nOPENSSL_armcap=0\n' >>.env.litellm
		echo "LiteLLM: OpenSSL crashed on this CPU; set OPENSSL_armcap=0 in .env.litellm to work around it."
	fi
fi

docker compose up -d gateway
if [[ "${GATEWAY_TLS:-}" == internal ]]; then
	root=/data/caddy/pki/authorities/local/root.crt
	for _ in $(seq 1 30); do
		docker compose exec -T gateway test -s "$root" && break
		sleep 2
	done
	docker compose cp "gateway:$root" ca/ca.pem
	chmod 0644 ca/ca.pem
	echo "Gateway CA in $(pwd)/ca/ca.pem, sha256 $(openssl x509 -in ca/ca.pem -noout -fingerprint -sha256 | cut -d= -f2)"
fi
if [[ -n "${HUB_AGENT_CA_FILE:-}" && ! -s ca/ca.pem ]]; then
	echo "HUB_AGENT_CA_FILE is set but ca/ca.pem is missing: add the CA chain, or set it empty for a public CA" >&2
	exit 1
fi
docker compose up -d

# A kind cluster on this Docker host (install.sh --kind): the gateway joins
# Docker network "kind" under GATEWAY_HOST, so agents there reach the hub URL.
# Done here rather than in compose.yaml, which would also give it the alias
# "gateway" on that network, the name dev-up.sh's gateway uses.
if [[ -n "${KIND_CLUSTER:-}" ]]; then
	gw=$(docker compose ps -q gateway)
	if ! docker inspect -f '{{json .NetworkSettings.Networks.kind}}' "$gw" | grep -q "\"$GATEWAY_HOST\""; then
		docker network disconnect kind "$gw" >/dev/null 2>&1 || true
		docker network connect --alias "$GATEWAY_HOST" kind "$gw"
	fi
	echo "Gateway on Docker network kind as $GATEWAY_HOST (kind cluster $KIND_CLUSTER)."
fi
echo "Up: ${HUB_PUBLIC_URL:-https://$GATEWAY_HOST} (user admin)."
