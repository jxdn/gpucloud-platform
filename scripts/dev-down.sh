#!/usr/bin/env bash
# dev-down.sh: remove what dev-up.sh created: the gateway, hub, portal and
# LiteLLM add-on containers, the hub's and LiteLLM's data volumes (the usage
# history belongs to that hub's users and endpoints) and the kind cluster.
#
# Kept by default, so the next dev-up has the same CA, admin password and
# add-on secrets: the gateway-data volume (dev CA), .dev/ca.pem,
# .dev/admin-password, .dev/litellm.env and .dev/hub-litellm.env.
# PURGE=1 removes those too (re-run 'make trust-ca' afterwards if you used it).
set -euo pipefail
umask 077

# shellcheck source=scripts/lib/common.sh
source "$(dirname "$0")/lib/common.sh"

need_tools docker kind

docker rm -f "$GATEWAY_CONTAINER" "$HUB_CONTAINER" "$PORTAL_CONTAINER" \
	"$LITELLM_CONTAINER" "$LITELLM_DB_CONTAINER" >/dev/null 2>&1 || true
docker volume rm "$HUB_VOLUME" "$LITELLM_DB_VOLUME" >/dev/null 2>&1 || true
ok "removed containers $GATEWAY_CONTAINER, $HUB_CONTAINER, $PORTAL_CONTAINER, $LITELLM_CONTAINER, $LITELLM_DB_CONTAINER and volumes $HUB_VOLUME, $LITELLM_DB_VOLUME"

if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
	kind delete cluster --name "$CLUSTER_NAME" --kubeconfig "$KUBECONFIG_FILE" >/dev/null 2>&1
	ok "deleted kind cluster $CLUSTER_NAME"
fi
rm -rf "$KUBECONFIG_FILE" "$DEV_DIR/hub.env" "$DEV_DIR/hub-ca" "$DEV_DIR/env" "$DEV_DIR/e2e"

if [[ "${PURGE:-}" == 1 ]]; then
	docker volume rm "$GATEWAY_VOLUME" >/dev/null 2>&1 || true
	rm -f "$CA_FILE" "$ADMIN_PASSWORD_FILE" "$LITELLM_ENV_FILE" "$HUB_LITELLM_ENV_FILE"
	ok "PURGE=1: removed volume $GATEWAY_VOLUME (dev CA), .dev/ca.pem, .dev/admin-password and the LiteLLM secrets"
fi
