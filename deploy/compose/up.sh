#!/usr/bin/env bash
# up.sh: start the single-VM deployment (compose.yaml). Generates the admin
# password once (.env.hub, mode 0600) and, in GATEWAY_TLS=internal mode,
# copies the gateway's root CA to ./ca/ca.pem before the hub starts, so agents
# and hubctl can trust it.
set -euo pipefail
umask 077
cd "$(dirname "$0")"

[[ -f .env ]] || { echo "copy .env.example to .env and fill it in first" >&2; exit 1; }
# shellcheck disable=SC1091
source .env
mkdir -p ca certs
chmod 0755 ca

if [[ ! -s .env.hub ]]; then
	printf 'HUB_BOOTSTRAP_ADMIN_PASSWORD=%s\n' "$(openssl rand -hex 16)" >.env.hub
	echo "Generated the admin password in $(pwd)/.env.hub (user admin)."
fi
chmod 0600 .env.hub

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
echo "Up: https://$GATEWAY_HOST (user admin)."
