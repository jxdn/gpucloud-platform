#!/usr/bin/env bash
# e2e-llamacpp.sh: the e2e inference flow with a real model on CPU (spec 09
# T24): runtime llamacpp with the catalog's default model hint, through the
# gateway, against a running `make dev-up`. The first run pulls the llama.cpp
# image and downloads the model from Hugging Face, so it may take up to
# 15 minutes. Not part of CI or `make demo`. With the LiteLLM add-on on, it
# also checks token metering with the model's own token counts (spec 12 §7.1).
set -euo pipefail
umask 077

# shellcheck source=scripts/lib/common.sh
source "$(dirname "$0")/lib/common.sh"
# shellcheck source=scripts/lib/e2e.sh
source "$(dirname "$0")/lib/e2e.sh"

NAME=qwen-small
TIMEOUT=${LLAMACPP_TIMEOUT:-15m}

e2e_init
log "e2e-llamacpp against $HUB_PUBLIC_URL (deploy timeout $TIMEOUT)"

step "hub ready, admin login"
wait_until 60 "hub /readyz" hcurl -f "$HUB_PUBLIC_URL/readyz" || fail "hub not ready"
e2e_logout_users
e2e_admin_login
ok_step

step "cluster $CLUSTER_NAME connected"
if cluster_connected; then
	CLUSTER_ID=$(cluster_json | jq -r .id)
	log "  reusing the connected cluster $CLUSTER_ID"
else
	e2e_reset_cluster
	e2e_connect_cluster
	e2e_wait_connected 90
fi
if endpoint_listed "$NAME"; then
	as admin inference delete "$CLUSTER_NAME/$NAME" >/dev/null
	wait_until 120 "the old $NAME to disappear" endpoint_gone "$NAME" || fail "old $NAME still present"
fi
ok_step

step "deploy $NAME (llamacpp, default model hint) and wait until Ready"
model=$(as admin -o json runtime list | jq -r '.[] | select(.id == "llamacpp") | .modelHint')
[[ -n "$model" && "$model" != null ]] || fail "no llamacpp runtime or model hint"
log "  model $model"
as admin inference deploy "$NAME" --cluster "$CLUSTER_NAME" --runtime llamacpp --model "$model" \
	--wait --timeout "$TIMEOUT" || fail "$NAME did not become Ready: $(endpoint_json "$NAME" | jq -c '{phase, message}')"
URL=$(endpoint_json "$NAME" | jq -r .url)
log "  Ready at $URL"
ok_step

# Token metering (spec 12 §7.1) with a real model, before any other call to
# it, so the usage API must show exactly these calls. Skipped like in e2e.sh.
step "token metering: the LiteLLM add-on counts the real model's tokens"
if metering_enabled; then
	METERING=checked
	EP_ID=$(endpoint_json "$NAME" | jq -r .id)
	metering_wait_model "$EP_ID"
	e2e_metering_calls "$URL" "$NAME" "$(auth_header admin)" reported
	q="endpointId=$EP_ID&groupBy=user"
	usage_wait "$(auth_header admin)" "$q" "[.rows[] | select(.username == \"local:admin\")][0].requests == $MET_REQUESTS"
	e2e_metering_check_user "$(auth_header admin)" "$q" local:admin "$MET_REQUESTS" 0
else
	METERING="skipped: $METERING_SKIP"
	log "  $METERING"
fi
ok_step

step "/models, chat completion and streaming through the gateway"
check_inference "$URL" "$NAME" "$(auth_header admin)"
ok_step

step "hubctl kubectl logs of the model server"
as admin kubectl "$CLUSTER_NAME" -- -n hub-workloads logs "deploy/inf-$NAME" --tail=3 >/dev/null || fail "logs failed"
ok_step

step "delete $NAME: gone from the API and the cluster"
if [[ "$METERING" == checked ]]; then
	# Also: its LiteLLM model goes and its usage history stays.
	e2e_metering_delete "$NAME" "$EP_ID" "$(auth_header admin)"
else
	as admin inference delete "$CLUSTER_NAME/$NAME" >/dev/null || fail "delete failed"
	wait_until 120 "$NAME to disappear" endpoint_gone "$NAME" || fail "$NAME still present"
fi
ok_step

log "total $((SECONDS - SCRIPT_START))s"
log "token metering: $METERING"
printf '\n%sLLAMACPP E2E PASSED%s\n' "$C_OK" "$C_OFF"
