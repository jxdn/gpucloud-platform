#!/usr/bin/env bash
# e2e.sh: the MVP-1 acceptance test (spec 09 §11.4, doc 11 §2.5 HTTPS checks,
# doc 10 AUTH-11 role checks) against a running `make dev-up`, plus the token
# metering checks of spec 12 §7.1 when the LiteLLM add-on is on (steps M0-M7).
#
# Everything goes through the gateway on https://localhost:8443 and trusts only
# the dev CA (.dev/ca.pem); nothing disables certificate checks. Logins are
# kept in .dev/e2e (never ~/.config/hubctl) and logged out at the end.
# Re-runnable: leftovers of an earlier run are removed first. The admin's
# token and session are reused between runs and the viewer and operator get
# new names each run, so back-to-back runs stay under the hub's login rate
# limit (5 attempts per user per minute). Per run: admin 0 (2 on the first
# run), viewer 4, operator 4 login attempts.
set -euo pipefail
umask 077

# shellcheck source=scripts/lib/common.sh
source "$(dirname "$0")/lib/common.sh"
# shellcheck source=scripts/lib/e2e.sh
source "$(dirname "$0")/lib/e2e.sh"

need_tools python3
e2e_init
log "e2e against $HUB_PUBLIC_URL (hubctl $("$HUBCTL" version 2>/dev/null | head -n1))"

# --- 1. Hub ready, HTTPS only, anonymous access refused ----------------------
step "1. hub /readyz through the gateway"
wait_until 60 "hub /readyz" hcurl -f "$HUB_PUBLIC_URL/readyz" || fail "hub not ready"
ok_step

step "1. HTTPS only: plain HTTP on the gateway port gets no hub content"
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://localhost:$GATEWAY_PORT/api/v1/clusters" || true)
[[ "$code" == 000 || "$code" == 400 || "$code" == 30[178] ]] || fail "http:// answered $code"
log "  http://localhost:$GATEWAY_PORT answered $code (refused)"
ok_step

step "AUTH-11: anonymous GET /api/v1/clusters is 401"
code=$(hcurl -o /dev/null -w '%{http_code}' "$HUB_PUBLIC_URL/api/v1/clusters")
[[ "$code" == 401 ]] || fail "anonymous request got $code"
ok_step

# --- 1a. Admin login (password from HUB_BOOTSTRAP_ADMIN_PASSWORD) ------------
step "1a. hubctl login as admin (no forced password change)"
e2e_logout_users
e2e_admin_login
log "  admin token: $ADMIN_LOGIN"
ok_step

step "1a. cleanup of an earlier run"
for u in $(as admin -o json user list | jq -r '.[].username | select(test("^e2e-(viewer|operator)-"))'); do
	as admin user delete "$u" >/dev/null
	log "  deleted user $u"
done
e2e_reset_cluster
ok_step

# --- 2-4. Connect the kind cluster -------------------------------------------
step "2. hubctl cluster add $CLUSTER_NAME and install the agent with the dev CA"
e2e_connect_cluster
ok_step

step "3. cluster Connected (the agent trusted the CA over wss://)"
e2e_wait_connected 90
ok_step

step "4. hubctl kubectl get nodes through the hub"
out=$(as admin kubectl "$CLUSTER_NAME" -- get nodes) || fail "get nodes failed: $out"
grep -q "$CLUSTER_NAME-control-plane" <<<"$out" || fail "no $CLUSTER_NAME-control-plane in: $out"
ok_step

# Started now, checked in step 14: Unschedulable is reported after 2 minutes.
step "14a. deploy vllm --gpus 1 (kind has no GPUs; checked later)"
as admin inference deploy gpu-fail --cluster "$CLUSTER_NAME" --runtime vllm --model Qwen/Qwen2.5-1.5B-Instruct \
	--gpus 1 >/dev/null || fail "deploy gpu-fail failed"
GPU_FAIL_START=$SECONDS
ok_step

# --- 5-8. Mock inference -----------------------------------------------------
step "5. hubctl inference deploy echo (mock) --wait"
as admin inference deploy echo --cluster "$CLUSTER_NAME" --runtime mock --model test --wait --timeout 3m >/dev/null ||
	fail "echo did not become Ready"
[[ "$(endpoint_phase echo)" == Ready ]] || fail "echo is not Ready"
URL=$(endpoint_json echo | jq -r .url)
[[ "$URL" == "$HUB_PUBLIC_URL/ep/"*/v1 ]] || fail "unexpected endpoint URL $URL"
log "  Ready at $URL"
ok_step

step "6-8. /models, chat completion and streaming through the gateway /ep URL"
ADMIN_HDR=$(auth_header admin)
check_inference "$URL" echo "$ADMIN_HDR"
ok_step

step "AUTH-11: /ep without a token is 401 in OpenAI format"
body=$(hcurl -w '\n%{http_code}' "$URL/models")
[[ "$(tail -n1 <<<"$body")" == 401 ]] || fail "got $(tail -n1 <<<"$body")"
sed '$d' <<<"$body" | jq -e '.error.code == "invalid_api_key"' >/dev/null || fail "not an OpenAI error: $body"
ok_step

# --- 9-10. kubectl through the hub: logs, logs -f, exec, port-forward --------
step "9. hubctl kubectl logs --tail=5"
as admin kubectl "$CLUSTER_NAME" -- -n hub-workloads logs deploy/inf-echo --tail=5 >/dev/null || fail "logs failed"
ok_step

step "9. hubctl kubectl logs -f streams and stays open (bounded to 5 s)"
start_bg "$E2E_DIR/logs-f.out" as admin kubectl "$CLUSTER_NAME" -- -n hub-workloads logs -f deploy/inf-echo
pid=$BG_PID
sleep 5
kill -0 "$pid" 2>/dev/null || fail "logs -f ended early: $(cat "$E2E_DIR/logs-f.out")"
stop_bg "$pid"
grep -q 'mockllm listening' "$E2E_DIR/logs-f.out" || fail "logs -f showed no log lines"
ok_step

step "10. hubctl kubectl exec: /mockllm --version"
out=$(as admin kubectl "$CLUSTER_NAME" -- -n hub-workloads exec deploy/inf-echo -- /mockllm --version) ||
	fail "exec failed: $out"
[[ -n "$out" ]] || fail "empty --version output"
log "  $out"
ok_step

step "10. hubctl kubectl port-forward to the mock server"
start_bg "$E2E_DIR/port-forward.out" as admin kubectl "$CLUSTER_NAME" -- -n hub-workloads port-forward deploy/inf-echo :8000
pid=$BG_PID
pf_ready() { grep -Eq 'Forwarding from 127\.0\.0\.1:[0-9]+' "$E2E_DIR/port-forward.out"; }
wait_until 20 "port-forward" pf_ready || { stop_bg "$pid"; fail "port-forward: $(cat "$E2E_DIR/port-forward.out")"; }
port=$(grep -Eo 'Forwarding from 127\.0\.0\.1:[0-9]+' "$E2E_DIR/port-forward.out" | head -n1 | cut -d: -f2)
# Plain HTTP to 127.0.0.1 only: kubectl's local end of a tunnel that runs
# over HTTPS through the gateway.
out=$(curl -sf --max-time 10 "http://127.0.0.1:$port/v1/models") || { stop_bg "$pid"; fail "no answer on the forwarded port"; }
stop_bg "$pid"
jq -e 'any(.data[]; .id == "echo")' <<<"$out" >/dev/null || fail "unexpected answer: $out"
log "  127.0.0.1:$port → inf-echo:8000 answered /v1/models"
ok_step

# --- 11. Web shell and /k8s auth -----------------------------------------------
step "11. web shell as admin: kubectl get ns shows hub-workloads"
e2e_admin_session || fail "admin cookie login failed"
python3 -I "$PLATFORM_DIR/scripts/lib/wsprobe.py" --url "wss://localhost:$GATEWAY_PORT/api/v1/clusters/$CLUSTER_ID/shell" \
	--origin "$HUB_PUBLIC_URL" --cafile "$CA_FILE" --cookie-jar "$E2E_DIR/admin.cookies" \
	--send 'kubectl get ns' --expect hub-workloads --timeout 20 || fail "web shell smoke test failed"
ok_step

# ws_probe <cookie jar> <origin>: HTTP status of a WebSocket upgrade to the
# web shell (curl, no WebSocket client needed for a refusal).
ws_probe() {
	hcurl --http1.1 -o /dev/null -w '%{http_code}' --max-time 10 -b "$1" \
		-H "Origin: $2" -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
		-H "Sec-WebSocket-Key: $(openssl rand -base64 16)" \
		"$HUB_PUBLIC_URL/api/v1/clusters/$CLUSTER_ID/shell" || true
}

step "AUTH-11: web shell upgrade from a foreign Origin is refused (CSRF)"
code=$(ws_probe "$E2E_DIR/admin.cookies" https://evil.example)
[[ "$code" == 403 ]] || fail "got $code"
ok_step

step "AUTH-11: /k8s without a token, and with a session cookie, is 401"
code=$(hcurl -o "$E2E_DIR/k8s.out" -w '%{http_code}' "$HUB_PUBLIC_URL/k8s/$CLUSTER_ID/api")
[[ "$code" == 401 ]] || fail "no token: got $code"
jq -e '.kind == "Status"' "$E2E_DIR/k8s.out" >/dev/null || fail "not a Kubernetes Status: $(cat "$E2E_DIR/k8s.out")"
code=$(hcurl -o /dev/null -w '%{http_code}' -b "$E2E_DIR/admin.cookies" "$HUB_PUBLIC_URL/k8s/$CLUSTER_ID/api")
[[ "$code" == 401 ]] || fail "cookie: got $code"
ok_step

step "AUTH-11: /ep with the admin's session cookie works (portal Try it)"
code=$(hcurl -o /dev/null -w '%{http_code}' -b "$E2E_DIR/admin.cookies" "$URL/models")
[[ "$code" == 200 ]] || fail "got $code"
ok_step

# --- AUTH-11: viewer and operator ----------------------------------------------
# Fresh names each run: the login rate limit is per username, and a deleted
# user's attempts still count for a minute.
run_id=$(openssl rand -hex 3)
VIEWER=e2e-viewer-$run_id
OPERATOR=e2e-operator-$run_id

# create_user <name> <role> [check-temp]: admin creates the user with a
# temporary password, the user changes it (hubctl user passwd) and logs in
# with hubctl. With check-temp, first prove that hubctl login refuses the
# temporary password (one more login attempt).
create_user() {
	local u=$1 role=$2
	random_secret >"$E2E_DIR/$u.temp"
	random_secret >"$E2E_DIR/$u.password"
	as admin user create "$u" --role "$role" --password-stdin <"$E2E_DIR/$u.temp" >/dev/null ||
		fail "create $u failed"
	if [[ "${3:-}" == check-temp ]]; then
		expect_fail 'change your password|password_change_required|must change' \
			as "$u" login --hub "$HUB_PUBLIC_URL" --ca-file "$CA_FILE" --username "$u" --password-stdin <"$E2E_DIR/$u.temp"
	fi
	cat "$E2E_DIR/$u.temp" "$E2E_DIR/$u.password" |
		as "$u" user passwd --hub "$HUB_PUBLIC_URL" --ca-file "$CA_FILE" --username "$u" --password-stdin >/dev/null ||
		fail "$u could not change the temporary password"
	as "$u" login --hub "$HUB_PUBLIC_URL" --ca-file "$CA_FILE" --username "$u" --password-stdin \
		<"$E2E_DIR/$u.password" >/dev/null || fail "$u login failed"
	[[ "$(as "$u" -o json whoami | jq -r .role)" == "$role" ]] || fail "$u is not $role"
	rm -f "$E2E_DIR/$u.temp"
}

step "AUTH-11: admin creates a viewer and an operator; they change their temporary passwords"
create_user "$VIEWER" viewer check-temp
create_user "$OPERATOR" operator
log "  $VIEWER, $OPERATOR"
ok_step

step "AUTH-11: a second hubctl login gets a new token name (name clash)"
first=$(jq -r .tokenName "$E2E_DIR/$OPERATOR.json")
as "$OPERATOR-2" login --hub "$HUB_PUBLIC_URL" --ca-file "$CA_FILE" --username "$OPERATOR" --password-stdin \
	<"$E2E_DIR/$OPERATOR.password" >/dev/null || fail "second login failed"
second=$(jq -r .tokenName "$E2E_DIR/$OPERATOR-2.json")
[[ "$first" == hubctl@* && "$second" == "$first"-* ]] || fail "token names: first $first, second $second"
as "$OPERATOR-2" logout >/dev/null
rm -f "$E2E_DIR/$OPERATOR-2.json"
log "  first login: $first, second login: $second (then logged out)"
ok_step

step "AUTH-11: viewer cannot deploy (hub 403)"
expect_fail 'HTTP 403' as "$VIEWER" inference deploy nope --cluster "$CLUSTER_NAME" --runtime mock --model test
ok_step

step "AUTH-11: viewer kubectl get pods works in hub-workloads; create is Forbidden by Kubernetes"
out=$(as "$VIEWER" kubectl "$CLUSTER_NAME" -- get pods) || fail "viewer get pods failed: $out"
grep -q 'inf-echo' <<<"$out" || fail "viewer does not see inf-echo: $out"
expect_fail "[Ff]orbidden.*User \"hub:local:$VIEWER\"" \
	as "$VIEWER" kubectl "$CLUSTER_NAME" -- create deployment viewer-test --image="$MOCKLLM_IMAGE"
ok_step

step "AUTH-11: viewer can call /ep with a token"
code=$(hcurl -o /dev/null -w '%{http_code}' -H @"$(auth_header "$VIEWER")" "$URL/models")
[[ "$code" == 200 ]] || fail "got $code"
ok_step

step "AUTH-11: web shell upgrade as a viewer is refused"
cookie_login "$VIEWER" "$E2E_DIR/$VIEWER.password" || fail "viewer cookie login failed"
code=$(ws_probe "$E2E_DIR/$VIEWER.cookies" "$HUB_PUBLIC_URL")
[[ "$code" == 403 ]] || fail "got $code"
ok_step

step "AUTH-11: operator can deploy and delete (echo-op)"
as "$OPERATOR" inference deploy echo-op --cluster "$CLUSTER_NAME" --runtime mock --model test --wait --timeout 3m >/dev/null ||
	fail "operator deploy failed"
as "$OPERATOR" kubectl "$CLUSTER_NAME" -- get deploy inf-echo-op >/dev/null || fail "operator cannot see inf-echo-op"
as "$OPERATOR" inference delete "$CLUSTER_NAME/echo-op" >/dev/null || fail "operator delete failed"
ok_step

step "AUTH-11: operator is Forbidden on hub-system secrets and on get pods -A"
expect_fail "[Ff]orbidden.*User \"hub:local:$OPERATOR\"" as "$OPERATOR" kubectl "$CLUSTER_NAME" -- -n hub-system get secret hub-agent
expect_fail "[Ff]orbidden.*User \"hub:local:$OPERATOR\"" as "$OPERATOR" kubectl "$CLUSTER_NAME" -- get pods -A
ok_step

# --- Token metering: the LiteLLM add-on (spec 12 §7.1) -----------------------
# Skipped, with the reason, while the hub has no system status (the hub side
# of spec 12 isn't in the image) or the add-on is off (DEV_LITELLM=0): the
# rest of this test is then the unchanged MVP-1 acceptance test.
step "M0. token metering: is the LiteLLM add-on on?"
if metering_enabled; then
	METERING=checked
	log "  on: running the metering checks"
else
	METERING="skipped: $METERING_SKIP"
	log "  metering checks $METERING"
fi
ok_step

if [[ "$METERING" == checked ]]; then
	step "M1. deploy meter (mock); the hub creates its LiteLLM model"
	as admin inference deploy meter --cluster "$CLUSTER_NAME" --runtime mock --model test --wait --timeout 3m >/dev/null ||
		fail "meter did not become Ready"
	METER_ID=$(endpoint_json meter | jq -r .id)
	METER_URL=$(endpoint_json meter | jq -r .url)
	metering_wait_model "$METER_ID"
	log "  $METER_ID is a LiteLLM model"
	ok_step

	step "M2. as admin: 3 non-stream and 2 streamed calls; a usage chunk only when asked"
	e2e_metering_calls "$METER_URL" meter "$ADMIN_HDR" exact
	ok_step

	step "M3. as viewer: one call that works and one the model server refuses"
	VIEWER_HDR=$(auth_header "$VIEWER")
	body=$(jq -nc '{model: "meter", messages: [{role: "user", content: "hello there"}]}')
	hcurl -f -o /dev/null -H @"$VIEWER_HDR" -H 'Content-Type: application/json' -d "$body" "$METER_URL/chat/completions" ||
		fail "the viewer's call failed"
	# No user message: the mock model server answers 400.
	body=$(jq -nc '{model: "meter", messages: [{role: "system", content: "no user message"}]}')
	code=$(hcurl -o "$E2E_DIR/bad-call.out" -w '%{http_code}' -H @"$VIEWER_HDR" -H 'Content-Type: application/json' -d "$body" \
		"$METER_URL/chat/completions")
	[[ "$code" == 400 ]] || fail "expected 400 for a call without a user message, got $code: $(head -c 300 "$E2E_DIR/bad-call.out")"
	ok_step

	step "M4. usage API: the admin's calls with the mock's token counts; the viewer's with 1 error"
	q="endpointId=$METER_ID&groupBy=user"
	usage_wait "$ADMIN_HDR" "$q" "([.rows[] | select(.username == \"local:admin\")][0].requests == $MET_REQUESTS) and ([.rows[] | select(.username == \"local:$VIEWER\")][0].requests == 2)"
	e2e_metering_check_user "$ADMIN_HDR" "$q" local:admin "$MET_REQUESTS" 0
	usage=$(usage_get "$ADMIN_HDR" "$q")
	VIEWER_ROW=$(jq -c --arg u "local:$VIEWER" '[.rows[] | select(.username == $u)][0]' <<<"$usage")
	[[ "$(jq -r .errors <<<"$VIEWER_ROW")" == 1 ]] || fail "the viewer's row should show 1 error: $VIEWER_ROW"
	jq -e --argjson n $((MET_REQUESTS + 2)) '.totals.requests == $n' <<<"$usage" >/dev/null || fail "totals: $(jq -c .totals <<<"$usage")"
	ADMIN_ID=$(jq -r '[.rows[] | select(.username == "local:admin")][0].userId' <<<"$usage")
	VIEWER_ID=$(jq -r .userId <<<"$VIEWER_ROW")
	log "  $VIEWER: 2 requests, 1 error"
	ok_step

	step "M5. a viewer sees only their own usage; another user's is 403"
	usage=$(usage_get "$VIEWER_HDR" "groupBy=user") || fail "the viewer's usage query failed"
	jq -e --arg v "$VIEWER_ID" '(.rows | length) >= 1 and all(.rows[]; .userId == $v) and .totals.requests == 2' <<<"$usage" >/dev/null ||
		fail "the viewer sees more than their own usage: ${usage:0:600}"
	code=$(hcurl -o /dev/null -w '%{http_code}' -H @"$VIEWER_HDR" "$HUB_PUBLIC_URL/api/v1/usage?userId=$ADMIN_ID")
	[[ "$code" == 403 ]] || fail "the viewer asking for the admin's usage got $code"
	code=$(hcurl -o /dev/null -w '%{http_code}' -H @"$VIEWER_HDR" "$HUB_PUBLIC_URL/api/v1/usage/export.csv?userId=$ADMIN_ID")
	[[ "$code" == 403 ]] || fail "the viewer asking for the admin's CSV got $code"
	hcurl -f -o "$E2E_DIR/usage.csv" -H @"$ADMIN_HDR" "$HUB_PUBLIC_URL/api/v1/usage/export.csv?$q" || fail "CSV export failed"
	(($(wc -l <"$E2E_DIR/usage.csv") >= 3)) || fail "the CSV should have a header and 2 rows: $(head -c 400 "$E2E_DIR/usage.csv")"
	if "$HUBCTL" usage --help >/dev/null 2>&1; then
		out=$(as admin -o json usage --endpoint "$METER_ID" --by user) || fail "hubctl usage failed: $out"
		jq -e --argjson n $((MET_REQUESTS + 2)) '.totals.requests == $n' <<<"$out" >/dev/null || fail "hubctl usage: ${out:0:400}"
		log "  hubctl usage agrees"
	else
		log "  hubctl has no usage command yet: skipped that check"
	fi
	ok_step

	step "M6. hub restart: the usage numbers are unchanged"
	before=$(usage_counters "$ADMIN_HDR" "$q") || fail "usage query failed"
	docker restart "$HUB_CONTAINER" >/dev/null
	wait_until 60 "hub /readyz after the restart" hcurl -f "$HUB_PUBLIC_URL/readyz" || fail "hub not ready after the restart"
	same_usage() { [[ "$(usage_counters "$ADMIN_HDR" "$q")" == "$before" ]]; }
	wait_until "$METERING_WAIT" "the same usage after the restart" same_usage ||
		fail "usage changed: before $before, after $(usage_counters "$ADMIN_HDR" "$q")"
	e2e_wait_connected 90
	ok_step

	step "M7. delete meter: its LiteLLM model goes, its usage history stays"
	e2e_metering_delete meter "$METER_ID" "$ADMIN_HDR"
	ok_step
fi

# --- 12. Agent restart -------------------------------------------------------
step "12. agent restart: reconnects, endpoint stays Ready"
old_pods=$(kc -n hub-system get pods -o name | sort)
kc -n hub-system rollout restart deploy/hub-agent >/dev/null
kc -n hub-system rollout status deploy/hub-agent --timeout 90s >/dev/null || fail "agent rollout failed"
# Only the new pod is left once the old one has terminated; it must have
# opened its own tunnel.
only_new_pod() {
	local p
	p=$(kc -n hub-system get pods -o name | sort)
	[[ -n "$p" && $(wc -l <<<"$p") -eq 1 && "$p" != "$old_pods" ]]
}
wait_until 60 "the old agent pod to go" only_new_pod || fail "the agent pod was not replaced"
new_pod=$(kc -n hub-system get pods -o name)
new_tunnel() { kc -n hub-system logs "$new_pod" | grep -q 'tunnel connected'; }
wait_until 60 "the new agent pod's tunnel" new_tunnel || fail "$new_pod did not connect"
log "  ${old_pods#pod/} replaced by ${new_pod#pod/}, which reconnected"
e2e_wait_connected 60
echo_ready() { [[ "$(endpoint_phase echo)" == Ready ]]; }
wait_until 30 "echo Ready" echo_ready ||
	fail "echo not Ready after the restart"
hcurl -f -o /dev/null -H @"$ADMIN_HDR" "$URL/models" || fail "/ep does not work over the new tunnel"
ok_step

# --- 13. Delete ----------------------------------------------------------------
step "13. hubctl inference delete echo: gone from the API and the cluster"
as admin inference delete "$CLUSTER_NAME/echo" >/dev/null || fail "delete failed"
wait_until 60 "echo to disappear" endpoint_gone echo || fail "echo still present"
wait_until 60 "echo-op to disappear" endpoint_gone echo-op || fail "echo-op still present"
ok_step

# --- 14. Failure reporting -----------------------------------------------------
step "14. vllm with --gpus 1 on kind: Failed with Unschedulable"
gpu_failed() { endpoint_json gpu-fail | jq -e '.phase == "Failed" and (.message | test("Unschedulable"))' >/dev/null; }
wait_until $((240 - (SECONDS - GPU_FAIL_START))) "gpu-fail to be Failed: Unschedulable" gpu_failed ||
	fail "gpu-fail: $(endpoint_json gpu-fail | jq -c '{phase, message}')"
log "  $(endpoint_json gpu-fail | jq -r '.message' | cut -c1-120)"
as admin inference delete "$CLUSTER_NAME/gpu-fail" >/dev/null
wait_until 60 "gpu-fail to disappear" endpoint_gone gpu-fail || fail "gpu-fail still present"
ok_step

log "total $((SECONDS - SCRIPT_START))s"
log "token metering: $METERING"
printf '\n%sMVP-1 DEMO PASSED%s\n' "$C_OK" "$C_OFF"
