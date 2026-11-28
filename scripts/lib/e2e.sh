# Helpers shared by e2e.sh and e2e-llamacpp.sh. Source after common.sh.
# shellcheck shell=bash
# shellcheck disable=SC2034 # BG_PID, CLUSTER_ID and ADMIN_LOGIN are read by the scripts that source this file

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
