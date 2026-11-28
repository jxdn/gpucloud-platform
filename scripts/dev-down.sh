#!/usr/bin/env bash
# dev-down.sh: remove what dev-up.sh created: the gateway, hub and portal
# containers, the hub's data volume and the kind cluster.
#
# Kept by default, so the next dev-up has the same CA and admin password:
# the gateway-data volume (dev CA), .dev/ca.pem and .dev/admin-password.
# PURGE=1 removes those too (re-run 'make trust-ca' afterwards if you used it).
set -euo pipefail
umask 077

# shellcheck source=scripts/lib/common.sh
source "$(dirname "$0")/lib/common.sh"

need_tools docker kind

docker rm -f "$GATEWAY_CONTAINER" "$HUB_CONTAINER" "$PORTAL_CONTAINER" >/dev/null 2>&1 || true
docker volume rm "$HUB_VOLUME" >/dev/null 2>&1 || true
ok "removed containers $GATEWAY_CONTAINER, $HUB_CONTAINER, $PORTAL_CONTAINER and volume $HUB_VOLUME"

if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
	kind delete cluster --name "$CLUSTER_NAME" --kubeconfig "$KUBECONFIG_FILE" >/dev/null 2>&1
	ok "deleted kind cluster $CLUSTER_NAME"
fi
rm -rf "$KUBECONFIG_FILE" "$DEV_DIR/hub.env" "$DEV_DIR/hub-ca" "$DEV_DIR/env" "$DEV_DIR/e2e"

if [[ "${PURGE:-}" == 1 ]]; then
	docker volume rm "$GATEWAY_VOLUME" >/dev/null 2>&1 || true
	rm -f "$CA_FILE" "$ADMIN_PASSWORD_FILE"
	ok "PURGE=1: removed volume $GATEWAY_VOLUME (dev CA), .dev/ca.pem and .dev/admin-password"
fi
