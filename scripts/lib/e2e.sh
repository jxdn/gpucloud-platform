# Helpers shared by e2e.sh and e2e-llamacpp.sh. Source after common.sh.
# shellcheck shell=bash
# shellcheck disable=SC2034 # BG_PID, CLUSTER_ID, ADMIN_LOGIN and MET_* are read by the scripts that source this file

E2E_DIR="$DEV_DIR/e2e"
STEP_START=$SECONDS
FAILED_STEP=""

# step <title>: start a numbered step; ok_step closes it with its duration.
step() {
	FAILED_STEP=$1
	STEP_START=$SECONDS
	log "… $1"
}
ok_step() {
	ok "$FAILED_STEP ($((SECONDS - STEP_START))s)"
	FAILED_STEP=""
}

fail() {
	err "${FAILED_STEP:+$FAILED_STEP: }$*"
	exit 1
}

# as <user> <hubctl args...>: hubctl with that user's own saved login in
# .dev/e2e/<user>.json, so the user's ~/.config/hubctl is never touched.
as() {
	local user=$1
	shift
	HUBCTL_CONFIG="$E2E_DIR/$user.json" "$HUBCTL" "$@"
}

# expect_fail <regex> <command...>: the command must fail and its output must
# match the extended regex.
expect_fail() {
	local re=$1 out rc
	shift
	if out=$("$@" 2>&1); then
		rc=0
	else
		rc=$?
	fi
	if ((rc == 0)); then
		fail "expected a failure matching /$re/, but it succeeded: ${out:0:400}"
	fi
	grep -Eq -- "$re" <<<"$out" || fail "expected output matching /$re/ (exit $rc), got: ${out:0:400}"
}

# auth_header <user>: write a curl header file with the user's saved API token
# (mode 0600) and print its path. curl reads it with -H @file, so the token is
# never on a command line.
auth_header() {
	local f="$E2E_DIR/$1.auth"
	printf 'Authorization: Bearer %s\n' "$(jq -r .token "$E2E_DIR/$1.json")" >"$f"
	printf '%s' "$f"
}

# cookie_login <user> <password file>: browser-style login (session cookie in
# .dev/e2e/<user>.cookies) for the checks that need a session.
cookie_login() {
	local user=$1 pwfile=$2
	jq -n --arg u "$user" --rawfile p "$pwfile" '{provider: "local", username: $u, password: ($p | rtrimstr("\n"))}' |
		hcurl -f -o /dev/null -c "$E2E_DIR/$user.cookies" -H 'Content-Type: application/json' \
			-H "Origin: $HUB_PUBLIC_URL" --data-binary @- "$HUB_PUBLIC_URL/api/v1/auth/login"
}

# cluster_json prints the hub's view of the e2e cluster.
cluster_json() { as admin -o json cluster get "$CLUSTER_NAME"; }
cluster_connected() { [[ "$(cluster_json | jq -r .status)" == Connected ]]; }

endpoint_json() { as admin -o json inference get "$CLUSTER_NAME/$1"; }
endpoint_phase() { endpoint_json "$1" | jq -r .phase; }
endpoint_listed() { as admin -o json inference list --cluster "$CLUSTER_NAME" | jq -e --arg n "$1" 'any(.[]; .name == $n)' >/dev/null; }
endpoint_gone() { ! endpoint_listed "$1" && ! kc -n hub-workloads get deploy "inf-$1" >/dev/null 2>&1; }

# check_inference <url> <model> <header file>: /models, a non-stream and a
# streamed chat completion through the gateway (spec 09 §11.4 steps 6 to 8).
check_inference() {
	local url=$1 model=$2 hdr=$3 body out
	out=$(hcurl -f -H @"$hdr" "$url/models") || fail "GET $url/models failed"
	jq -e --arg m "$model" 'any(.data[]; .id == $m)' <<<"$out" >/dev/null || fail "/models does not list $model: $out"
	body=$(jq -nc --arg m "$model" '{model: $m, max_tokens: 32, messages: [{role: "user", content: "Say hello in three words"}]}')
	out=$(hcurl -f --max-time 300 -H @"$hdr" -H 'Content-Type: application/json' -d "$body" "$url/chat/completions") ||
		fail "non-stream chat completion failed"
	jq -e '.choices[0].message.content | length > 0' <<<"$out" >/dev/null || fail "empty completion: ${out:0:300}"
	log "  non-stream reply: $(jq -r '.choices[0].message.content' <<<"$out" | tr '\n' ' ' | cut -c1-80)"
	body=$(jq -c '. + {stream: true}' <<<"$body")
	out=$(hcurl -fN --max-time 300 -H @"$hdr" -H 'Content-Type: application/json' -d "$body" "$url/chat/completions") ||
		fail "streamed chat completion failed"
	local n
	n=$(grep -c '^data: ' <<<"$out" || true)
	((n >= 3)) || fail "expected at least 3 SSE data lines, got $n"
	[[ "$(grep '^data: ' <<<"$out" | tail -n1)" == "data: [DONE]" ]] || fail "the stream did not end with data: [DONE]"
	log "  stream: $n data lines, ends with [DONE]"
}

# start_bg <outfile> <command...>: run a command in the background in its own
# process group (so stop_bg reaches kubectl under hubctl); sets BG_PID.
start_bg() {
	local out=$1
	shift
	set -m
	"$@" >"$out" 2>&1 &
	BG_PID=$!
	set +m
}

# stop_bg <pid>: Ctrl-C the process group. hubctl ignores SIGINT, waits for
# kubectl to exit and then deletes its temporary kubeconfig.
stop_bg() {
	local pid=$1
	kill -INT -- "-$pid" 2>/dev/null || true
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		kill -0 "$pid" 2>/dev/null || break
		sleep 0.5
	done
	kill -TERM -- "-$pid" 2>/dev/null || true
	wait "$pid" 2>/dev/null || true
}

# e2e_logout_users: log out every e2e user except admin (revoking their
# tokens and ending their sessions). The admin's hubctl token and session are
# kept in .dev/e2e and reused by the next run, so repeated runs stay under the
# hub's login rate limit (5 attempts per user and IP per minute, doc 10 §8);
# dev-down removes them with the hub.
e2e_logout_users() {
	local f u
	shopt -s nullglob
	for f in "$E2E_DIR"/*.cookies; do
		[[ "$(basename "$f")" == admin.cookies ]] && continue
		hcurl -o /dev/null -b "$f" -H "Origin: $HUB_PUBLIC_URL" -X POST "$HUB_PUBLIC_URL/api/v1/auth/logout" >/dev/null 2>&1 || true
		rm -f "$f"
	done
	for f in "$E2E_DIR"/*.json; do
		u=$(basename "$f" .json)
		[[ "$u" == admin ]] && continue
		as "$u" logout >/dev/null 2>&1 || true
		rm -f "$f"
	done
	rm -f "$E2E_DIR"/*.auth "$E2E_DIR"/*.password "$E2E_DIR"/*.temp
	shopt -u nullglob
}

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

# e2e_admin_login: hubctl as admin (step 1a). Reuses the token of an earlier
# run while it still works; otherwise logs in with the bootstrap password
# (no forced password change, doc 10 §4.2), for one day.
e2e_admin_login() {
	if [[ -s "$E2E_DIR/admin.json" ]] && [[ "$(as admin -o json whoami 2>/dev/null | jq -r .role)" == admin ]]; then
		ADMIN_LOGIN=reused
		return 0
	fi
	rm -f "$E2E_DIR/admin.json"
	as admin login --hub "$HUB_PUBLIC_URL" --ca-file "$CA_FILE" --username admin --password-stdin --expires 24h \
		<"$ADMIN_PASSWORD_FILE" >/dev/null || fail "hubctl login as admin failed"
	[[ "$(as admin -o json whoami | jq -r .role)" == admin ]] || fail "whoami is not admin"
	ADMIN_LOGIN=new
}

# e2e_admin_session: the admin's browser session (cookie) for the web shell
# and cookie checks, reused while it is still valid.
e2e_admin_session() {
	if [[ -s "$E2E_DIR/admin.cookies" ]] &&
		[[ "$(hcurl -o /dev/null -w '%{http_code}' -b "$E2E_DIR/admin.cookies" "$HUB_PUBLIC_URL/api/v1/auth/me")" == 200 ]]; then
		return 0
	fi
	rm -f "$E2E_DIR/admin.cookies"
	cookie_login admin "$ADMIN_PASSWORD_FILE"
}

e2e_reset_cluster() {
	local id
	id=$(as admin -o json cluster list | jq -r --arg n "$CLUSTER_NAME" '.[] | select(.name == $n) | .id')
	if [[ -n "$id" ]]; then
		log "  removing cluster $CLUSTER_NAME ($id) left by an earlier run"
		as admin cluster delete "$id" >/dev/null
	fi
	if kc get ns hub-system >/dev/null 2>&1 || kc get ns hub-workloads >/dev/null 2>&1; then
		log "  removing the agent install left in kind by an earlier run"
		kc delete ns hub-system hub-workloads --ignore-not-found --wait --timeout 180s >/dev/null
		kc delete clusterrolebinding hub-agent hub-admins --ignore-not-found >/dev/null
		kc delete clusterrole hub-agent --ignore-not-found >/dev/null
	fi
}

# e2e_connect_cluster: hubctl cluster add + install the agent from the
# install URL with the dev CA, then wait until Connected (steps 2 and 3, and
# the HTTPS checks of doc 11 §2.5).
e2e_connect_cluster() {
	local resp install_url hub_url
	resp=$(as admin -o json cluster add "$CLUSTER_NAME") || fail "cluster add failed"
	CLUSTER_ID=$(jq -r .cluster.id <<<"$resp")
	install_url=$(jq -r .installUrl <<<"$resp")
	[[ "$(jq -r .caRequired <<<"$resp")" == true ]] || fail "caRequired should be true with the dev CA"
	[[ "$install_url" == "$HUB_PUBLIC_URL/"* ]] || fail "the install URL is not on $HUB_PUBLIC_URL"
	curl -fsSL --cacert "$CA_FILE" "$install_url" | kc apply -f - >/dev/null || fail "installing the agent failed"
	unset install_url resp
	hub_url=$(kc -n hub-system get secret hub-agent -o jsonpath='{.data.HUB_URL}' | base64 -d)
	[[ "$hub_url" == https://* ]] || fail "the install Secret's HUB_URL is not https: $hub_url"
	kc -n hub-system get secret hub-agent -o jsonpath='{.data.HUB_CA_PEM}' | base64 -d | grep -q 'BEGIN CERTIFICATE' ||
		fail "the install Secret has no HUB_CA_PEM"
	log "  agent installed; Secret HUB_URL=$hub_url with HUB_CA_PEM"
}

e2e_wait_connected() {
	wait_until "${1:-90}" "cluster $CLUSTER_NAME to be Connected" cluster_connected || fail "cluster not Connected"
	local c
	c=$(cluster_json)
	(($(jq -r .nodeCount <<<"$c") >= 1)) || fail "nodeCount < 1"
	[[ -n "$(jq -r '.kubernetesVersion // empty' <<<"$c")" ]] || fail "kubernetesVersion is empty"
	log "  Connected over wss with the dev CA: $(jq -r '"\(.nodeCount) node(s), Kubernetes \(.kubernetesVersion)"' <<<"$c")"
}

# e2e_diagnostics: what spec 09 §11.4 asks for on failure. Hub and agent
# logs never contain passwords or tokens (doc 10 §16).
e2e_diagnostics() {
	err "diagnostics follow"
	echo "--- hub logs (last 60 lines)" >&2
	docker logs --tail 60 "$HUB_CONTAINER" >&2 2>&1 || true
	echo "--- agent logs (last 60 lines)" >&2
	kc -n hub-system logs deploy/hub-agent --tail 60 >&2 2>&1 || true
	echo "--- kubectl get all,events -n hub-workloads" >&2
	kc -n hub-workloads get all -o wide >&2 2>&1 || true
	kc -n hub-workloads get events --sort-by=.lastTimestamp >&2 2>&1 | tail -20 >&2 || true
}

# e2e_init: preflight checks and the EXIT trap.
e2e_init() {
	need_tools curl jq kubectl docker openssl
	[[ -s "$CA_FILE" && -s "$ADMIN_PASSWORD_FILE" && -s "$KUBECONFIG_FILE" && -x "$HUBCTL" ]] ||
		die "the dev environment is not up: run make dev-up first"
	# Only the e2e's own settings: never the caller's hubctl token or hub.
	unset HUB_TOKEN HUB_URL HUB_CA_FILE HUBCTL_CONFIG
	mkdir -p "$E2E_DIR"
	chmod 0700 "$E2E_DIR"
	trap e2e_on_exit EXIT
}

e2e_on_exit() {
	local rc=$?
	if ((rc != 0)); then
		[[ -n "$FAILED_STEP" ]] && err "FAILED at: $FAILED_STEP"
		e2e_diagnostics
	fi
	e2e_logout_users
	exit "$rc"
}

# ---------- Token metering: the LiteLLM add-on (spec 12 §7.1) ----------
#
# The checks run when the hub reports the add-on enabled. They are skipped,
# with the reason in METERING_SKIP, while the hub has no GET
# /api/v1/system/status (404: an image without the hub side of spec 12) or
# reports the add-on off (dev-up with DEV_LITELLM=0, MVP-1 mode). A hub that
# disagrees with what dev-up started is an error, so a broken switch can't
# turn the checks off unnoticed. LiteLLM writes spend in batches (about 10 s
# after a call), so usage is polled for up to E2E_METERING_WAIT seconds.

METERING_WAIT=${E2E_METERING_WAIT:-30}
METERING_SKIP=""

metering_healthy() {
	hcurl -f -H @"$(auth_header admin)" "$HUB_PUBLIC_URL/api/v1/system/status" | jq -e '.litellm.healthy == true' >/dev/null
}

# metering_enabled: 0 when the metering checks should run (see above).
metering_enabled() {
	local code running=false
	running=$(docker container inspect -f '{{.State.Running}}' "$LITELLM_CONTAINER" 2>/dev/null || echo false)
	code=$(hcurl -o "$E2E_DIR/status.json" -w '%{http_code}' -H @"$(auth_header admin)" "$HUB_PUBLIC_URL/api/v1/system/status") ||
		fail "GET /api/v1/system/status failed"
	case $code in
	200) ;;
	404)
		METERING_SKIP="the hub has no GET /api/v1/system/status (the hub side of spec 12 is not in this image)"
		return 1
		;;
	*) fail "GET /api/v1/system/status answered $code: $(head -c 300 "$E2E_DIR/status.json")" ;;
	esac
	if [[ "$(jq -r '.litellm.enabled' "$E2E_DIR/status.json")" != true ]]; then
		[[ "$running" != true ]] || fail "container $LITELLM_CONTAINER runs, but the hub reports the add-on off: $(cat "$E2E_DIR/status.json")"
		METERING_SKIP="the LiteLLM add-on is off (dev-up with DEV_LITELLM=0)"
		return 1
	fi
	[[ "$running" == true ]] || fail "the hub reports the add-on on, but container $LITELLM_CONTAINER is not running"
	wait_until 60 "the hub to report LiteLLM healthy" metering_healthy ||
		fail "LiteLLM is not healthy: $(hcurl -H @"$(auth_header admin)" "$HUB_PUBLIC_URL/api/v1/system/status")"
	return 0
}

# litellm_models prints the model names LiteLLM has (one per line), asked
# from inside its container with its own master key, which never leaves it.
# The hub names each model after its endpoint ID (spec 12 §3.2).
litellm_models() {
	docker exec "$LITELLM_CONTAINER" python3 -I -c '
import json, os, urllib.error, urllib.request
req = urllib.request.Request("http://127.0.0.1:4000/v1/models",
    headers={"Authorization": "Bearer " + os.environ["LITELLM_MASTER_KEY"]})
try:
    data = json.load(urllib.request.urlopen(req, timeout=10)).get("data", [])
except urllib.error.HTTPError as e:
    if e.code == 500 and b"not loaded" in e.read():  # LiteLLM says so when it has no models
        data = []
    else:
        raise
for m in data:
    print(m["id"])
'
}
litellm_has_model() { litellm_models | grep -x -- "$1" >/dev/null; }
# litellm_lacks_model <name>: LiteLLM answered, without that model.
litellm_lacks_model() {
	local m
	m=$(litellm_models) || return 1
	! grep -qx -- "$1" <<<"$m"
}

# usage_get <header file> <query>: GET /api/v1/usage?<query> as that caller.
usage_get() { hcurl -f -H @"$1" "$HUB_PUBLIC_URL/api/v1/usage?$2"; }

# usage_counters <header file> <query>: the usage rows' counters and totals,
# without names (which go once an endpoint or token is deleted).
usage_counters() {
	usage_get "$1" "$2" | jq -cS '{rows: [.rows[] | {day, endpointId, userId, tokenId, requests, errors, promptTokens, completionTokens, totalTokens}], totals}'
}

# usage_matches <header file> <query> <jq filter>: the filter is true for
# the usage API's answer.
usage_matches() { usage_get "$1" "$2" | jq -e "$3" >/dev/null; }

# usage_wait <header file> <query> <jq filter>: poll the usage API until the
# filter is true for its answer (up to METERING_WAIT seconds).
usage_wait() {
	local hdr=$1 query=$2 filter=$3
	wait_until "$METERING_WAIT" "usage matching $filter" usage_matches "$hdr" "$query" "$filter" ||
		fail "usage never matched $filter; last answer: $(usage_get "$hdr" "$query" | head -c 600)"
}

# metering_wait_model <endpoint id>: the hub created the endpoint's LiteLLM
# model (reconciled on endpoint changes, at the latest within 60 s).
metering_wait_model() {
	wait_until 90 "LiteLLM model $1" litellm_has_model "$1" ||
		fail "LiteLLM has no model $1; it has: $(litellm_models | tr '\n' ' ')"
}

# sse_usage_chunks <file>: the SSE events of a streamed reply that carry a
# usage object, as a JSON array.
sse_usage_chunks() {
	sed -n 's/^data: \({.*\)$/\1/p' "$1" | jq -s '[.[] | select(.usage != null)]'
}

# sse_models <file> <model>: every event of a streamed reply names <model>.
sse_models() {
	local other
	other=$(sed -n 's/^data: \({.*\)$/\1/p' "$1" | jq -r --arg m "$2" 'select(.model != $m) | .model' | sort -u | tr '\n' ' ')
	[[ -z "$other" ]] || fail "stream events name model $other instead of $2"
}

# e2e_metering_calls <url> <model> <header file> <exact|reported>: the calls
# of spec 12 §7.1 through the metered path: 3 non-stream chat completions,
# then 2 streamed ones with the same prompt, the first with
# stream_options.include_usage, the second without, which must get no usage
# chunk. Sets MET_REQUESTS, MET_PROMPT and MET_COMPLETION, the counts the
# usage API must show for these calls, and MET_COMPLETION_EXACT.
#   exact:    the mock model server, whose usage is the prompt's word count
#             for both input and output; every reported usage is checked too.
#   reported: a real model: the sums of the usage its replies reported. The
#             call without include_usage has the same prompt tokens as the one
#             with it, but its output length is unknown, so MET_COMPLETION is
#             then a lower bound (MET_COMPLETION_EXACT=0).
e2e_metering_calls() {
	local url=$1 model=$2 hdr=$3 mode=$4 prompt words body out p c chunks n
	MET_REQUESTS=0 MET_PROMPT=0 MET_COMPLETION=0 MET_COMPLETION_EXACT=1
	for prompt in "alpha beta gamma" "one two three four" "the quick brown fox jumps"; do
		words=$(wc -w <<<"$prompt" | tr -d ' ')
		body=$(jq -nc --arg m "$model" --arg p "$prompt" '{model: $m, max_tokens: 32, messages: [{role: "user", content: $p}]}')
		out=$(hcurl -f --max-time 300 -H @"$hdr" -H 'Content-Type: application/json' -d "$body" "$url/chat/completions") ||
			fail "metered chat completion failed"
		p=$(jq -r '.usage.prompt_tokens // empty' <<<"$out")
		c=$(jq -r '.usage.completion_tokens // empty' <<<"$out")
		[[ -n "$p" && -n "$c" ]] || fail "the reply has no usage: ${out:0:300}"
		# LiteLLM answers with its own model name (the endpoint ID); the hub puts
		# the served model name back (spec 12 §3.4), so clients see no change.
		[[ "$(jq -r .model <<<"$out")" == "$model" ]] || fail "the reply's model is $(jq -r .model <<<"$out"), not $model"
		if [[ "$mode" == exact ]]; then
			[[ "$p" == "$words" && "$c" == "$words" ]] || fail "usage $p/$c for $words words: ${out:0:300}"
		fi
		MET_PROMPT=$((MET_PROMPT + p)) MET_COMPLETION=$((MET_COMPLETION + c)) MET_REQUESTS=$((MET_REQUESTS + 1))
	done
	log "  3 non-stream calls, model $model in the replies"

	prompt="please repeat exactly these six words"
	words=6
	body=$(jq -nc --arg m "$model" --arg p "$prompt" '{model: $m, max_tokens: 32, stream: true, stream_options: {include_usage: true}, messages: [{role: "user", content: $p}]}')
	hcurl -fN --max-time 300 -o "$E2E_DIR/stream-usage.out" -H @"$hdr" -H 'Content-Type: application/json' -d "$body" \
		"$url/chat/completions" || fail "streamed call with include_usage failed"
	[[ "$(grep '^data: ' "$E2E_DIR/stream-usage.out" | tail -n1)" == "data: [DONE]" ]] || fail "the stream did not end with data: [DONE]"
	chunks=$(sse_usage_chunks "$E2E_DIR/stream-usage.out") || fail "the stream has events that are not JSON"
	sse_models "$E2E_DIR/stream-usage.out" "$model"
	[[ "$(jq length <<<"$chunks")" == 1 ]] || fail "include_usage: expected 1 usage chunk, got: ${chunks:0:400}"
	p=$(jq -r '.[0].usage.prompt_tokens' <<<"$chunks")
	c=$(jq -r '.[0].usage.completion_tokens' <<<"$chunks")
	if [[ "$mode" == exact ]]; then
		[[ "$p" == "$words" && "$c" == "$words" ]] || fail "stream usage $p/$c for $words words"
	fi
	MET_PROMPT=$((MET_PROMPT + p)) MET_COMPLETION=$((MET_COMPLETION + c)) MET_REQUESTS=$((MET_REQUESTS + 1))
	log "  streamed call with include_usage: one usage chunk ($p in, $c out)"

	body=$(jq -c 'del(.stream_options)' <<<"$body")
	hcurl -fN --max-time 300 -o "$E2E_DIR/stream-plain.out" -H @"$hdr" -H 'Content-Type: application/json' -d "$body" \
		"$url/chat/completions" || fail "streamed call without include_usage failed"
	[[ "$(grep '^data: ' "$E2E_DIR/stream-plain.out" | tail -n1)" == "data: [DONE]" ]] || fail "the stream did not end with data: [DONE]"
	chunks=$(sse_usage_chunks "$E2E_DIR/stream-plain.out") || fail "the stream has events that are not JSON"
	sse_models "$E2E_DIR/stream-plain.out" "$model"
	n=$(jq length <<<"$chunks")
	((n == 0)) || fail "a client that didn't ask for usage got $n usage chunk(s): ${chunks:0:400}"
	MET_PROMPT=$((MET_PROMPT + p)) MET_REQUESTS=$((MET_REQUESTS + 1))
	if [[ "$mode" == exact ]]; then
		MET_COMPLETION=$((MET_COMPLETION + words))
	else
		MET_COMPLETION=$((MET_COMPLETION + 1)) MET_COMPLETION_EXACT=0
	fi
	log "  streamed call without include_usage: no usage chunk"
}

# e2e_metering_check_user <header file> <query> <username> <requests> <errors>:
# that user's row of the usage API (grouped by user) shows the calls of
# e2e_metering_calls (MET_*). Token sums are compared for this user only, so
# pass a user whose calls all succeeded: LiteLLM adds estimated prompt tokens
# to failed calls.
e2e_metering_check_user() {
	local hdr=$1 query=$2 user=$3 requests=$4 errors=$5 row
	row=$(usage_get "$hdr" "$query" | jq -c --arg u "$user" '[.rows[] | select(.username == $u)] | .[0] // empty')
	[[ -n "$row" ]] || fail "no usage row for $user"
	[[ "$(jq -r .requests <<<"$row")" == "$requests" && "$(jq -r .errors <<<"$row")" == "$errors" ]] ||
		fail "$user: expected $requests requests and $errors errors, got $row"
	[[ "$(jq -r .promptTokens <<<"$row")" == "$MET_PROMPT" ]] || fail "$user: expected $MET_PROMPT prompt tokens, got $row"
	if ((MET_COMPLETION_EXACT)); then
		[[ "$(jq -r .completionTokens <<<"$row")" == "$MET_COMPLETION" ]] || fail "$user: expected $MET_COMPLETION completion tokens, got $row"
	else
		(($(jq -r .completionTokens <<<"$row") >= MET_COMPLETION)) || fail "$user: expected at least $MET_COMPLETION completion tokens, got $row"
	fi
	jq -e '.totalTokens == .promptTokens + .completionTokens' <<<"$row" >/dev/null || fail "$user: totalTokens is not the sum: $row"
	log "  $user: $(jq -r '"\(.requests) requests, \(.errors) errors, \(.promptTokens) in, \(.completionTokens) out"' <<<"$row")"
}

# e2e_metering_delete <endpoint name> <endpoint id> <header file>: delete the
# endpoint; its LiteLLM model goes and its usage history stays.
e2e_metering_delete() {
	local name=$1 id=$2 hdr=$3 before after
	before=$(usage_counters "$hdr" "endpointId=$id&groupBy=user") || fail "usage query failed"
	as admin inference delete "$CLUSTER_NAME/$name" >/dev/null || fail "delete $name failed"
	wait_until 120 "$name to disappear" endpoint_gone "$name" || fail "$name still present"
	wait_until 90 "LiteLLM model $id to go" litellm_lacks_model "$id" || fail "LiteLLM still has model $id"
	after=$(usage_counters "$hdr" "endpointId=$id&groupBy=user") || fail "usage query after the delete failed"
	[[ "$after" == "$before" ]] || fail "usage changed after the delete: before $before, after $after"
	log "  model $id removed from LiteLLM; usage history unchanged"
}
