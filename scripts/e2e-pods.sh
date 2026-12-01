#!/usr/bin/env bash
# e2e-pods.sh: GPU pods (spec 13) on the dev environment's kind cluster with
# fake GPUs, against a running `make dev-up`. Every user action goes through
# bin/hubctl or the hub API over the gateway (HTTPS, dev CA); kubectl against
# the kind cluster is used only to set up the fake GPU node and to assert.
#
# The node becomes a fake GPU node: status 4 x nvidia.com/gpu and the GPU
# Feature Discovery labels of an H100 80GB HBM3 (CUDA 12.8). Pods use the
# hub's hidden "mock" template (busybox, side-loaded by dev-up), so nothing
# is pulled. Users get new names each run (login rate limit, as in e2e.sh);
# their pods and the users are removed at the end and before each run.
set -euo pipefail
umask 077

# shellcheck source=scripts/lib/common.sh
source "$(dirname "$0")/lib/common.sh"
# shellcheck source=scripts/lib/e2e.sh
source "$(dirname "$0")/lib/e2e.sh"

NODE="$CLUSTER_NAME-control-plane"
H100=NVIDIA-H100-80GB-HBM3
RBAC_BACKUP="$DEV_DIR/e2e-pods-hub-agent-clusterrole.json"
run_id=$(openssl rand -hex 3)
ALICE=e2e-alice-$run_id
BOB=e2e-bob-$run_id
VERA=e2e-vera-$run_id
LOCAL_PF_PORT=${E2E_PODS_PF_PORT:-28080}

e2e_init
# Restore the agent's ClusterRole if step 19 changed it and the run stopped.
restore_agent_rbac() {
	[[ -s "$RBAC_BACKUP" ]] || return 0
	kc replace -f "$RBAC_BACKUP" >/dev/null 2>&1 && rm -f "$RBAC_BACKUP"
	kc -n hub-system rollout restart deploy/hub-agent >/dev/null 2>&1 || true
}
trap 'rc=$?; restore_agent_rbac; (exit $rc); e2e_on_exit' EXIT
log "e2e-pods against $HUB_PUBLIC_URL, cluster $CLUSTER_NAME"

# --- helpers -------------------------------------------------------------------

# label_gpu <key=value...>: (re)label the fake GPU node.
label_gpu() { kc label node "$NODE" --overwrite "$@" >/dev/null; }

h100_labels() {
	label_gpu nvidia.com/gpu.product=$H100 nvidia.com/gpu.memory=81559 nvidia.com/gpu.count=4 \
		nvidia.com/gpu.family=hopper nvidia.com/gpu.compute.major=9 nvidia.com/gpu.compute.minor=0 \
		nvidia.com/cuda.runtime-version.major=12 nvidia.com/cuda.runtime-version.minor=8 \
		nvidia.com/cuda.runtime-version.full=12.8 nvidia.com/cuda.driver-version.full=570.124.06 \
		nvidia.com/gpu.sharing-strategy=none
}

# offers <user> [hubctl offer flags]: the offers as JSON.
offers() {
	local u=$1
	shift
	as "$u" -o json pod offers "$@"
}
# h100_free: free GPUs of the H100 offer as alice ("none" without one).
h100_free() { offers "$ALICE" | jq -r --arg p "$H100" '[.[] | select(.gpuProduct == $p)][0].gpuFree // "none"'; }
free_is() { [[ "$(h100_free)" == "$1" ]]; }
wait_free() { wait_until 120 "$1 free H100 GPUs in the offers" free_is "$1" || fail "offers show $(h100_free) free, want $1"; }
no_offers() { [[ "$(offers "$ALICE" | jq 'length')" == 0 ]]; }

pod_json() { as "$1" -o json pod get "$2"; }
pod_phase() { pod_json "$1" "$2" | jq -r .phase; }
phase_is() { [[ "$(pod_phase "$1" "$2")" == "$3" ]]; }
wait_phase() { # wait_phase <user> <pod> <phase> [seconds]
	wait_until "${4:-180}" "$2 to be $3" phase_is "$1" "$2" "$3" ||
		fail "$2 is $(pod_json "$1" "$2" | jq -c '{phase, message}'), want $3"
}

# pexec <user> <pod> <shell script>: run it in the pod through hubctl pod exec
# (stdin, no terminal: the hub runs it without a TTY and ends stdin at EOF,
# spec 13 §10). Sets PEXEC_OUT and PEXEC_RC. A session still open after
# PEXEC_TIMEOUT seconds (default 30) fails the run instead of hanging it.
pexec() {
	local out="$E2E_DIR/pexec.out" pid waited=0
	(printf '%s\n' "$3" | as "$1" pod exec "$2" >"$out" 2>&1) &
	pid=$!
	while kill -0 "$pid" 2>/dev/null; do
		if ((waited++ >= ${PEXEC_TIMEOUT:-30})); then
			pkill -P "$pid" 2>/dev/null || true
			kill "$pid" 2>/dev/null || true
			fail "hubctl pod exec $2 still open after ${PEXEC_TIMEOUT:-30}s: $(head -c 300 "$out")"
		fi
		sleep 1
	done
	PEXEC_RC=0
	wait "$pid" || PEXEC_RC=$?
	PEXEC_OUT=$(<"$out")
}

# api_code <user> <method> <path> [curl args]: HTTP status of a hub API call
# with the user's token; the body goes to $E2E_DIR/api.out.
api_code() {
	local u=$1 m=$2 p=$3
	shift 3
	hcurl -o "$E2E_DIR/api.out" -w '%{http_code}' -H @"$(auth_header "$u")" -X "$m" "$@" "$HUB_PUBLIC_URL$p" || true
}

# ws_code <user> <path>: HTTP status of a WebSocket upgrade to the path.
ws_code() {
	hcurl --http1.1 -o /dev/null -w '%{http_code}' --max-time 10 -H @"$(auth_header "$1")" \
		-H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
		-H "Sec-WebSocket-Key: $(openssl rand -base64 16)" "$HUB_PUBLIC_URL$2" || true
}

# cleanup_pods_and_users: delete the pods of e2e pod users, then the users.
cleanup_pods_and_users() {
	local ids id u
	ids=$(as admin -o json pod list --all | jq -r '.[] | select(.ownerName | test("e2e-(alice|bob|vera)-")) | .id')
	for id in $ids; do
		as admin pod delete "$id" --yes >/dev/null 2>&1 || true
	done
	pods_gone() { [[ -z "$(as admin -o json pod list --all | jq -r '.[] | select(.ownerName | test("e2e-(alice|bob|vera)-")) | .id')" ]]; }
	[[ -z "$ids" ]] || wait_until 180 "the e2e pods to go" pods_gone || fail "e2e pods left: $ids"
	for u in $(as admin -o json user list | jq -r '.[].username | select(test("^e2e-(alice|bob|vera)-"))'); do
		as admin user delete "$u" >/dev/null || fail "deleting user $u failed"
	done
}

# --- setup ---------------------------------------------------------------------
step "setup: hub ready, admin login, cluster connected, leftovers removed"
wait_until 60 "hub /readyz" hcurl -f "$HUB_PUBLIC_URL/readyz" || fail "hub not ready"
e2e_logout_users
e2e_admin_login
if ! cluster_connected; then
	e2e_reset_cluster
	e2e_connect_cluster
	e2e_wait_connected 90
fi
restore_agent_rbac
cleanup_pods_and_users
ok_step

step "setup: fake GPU node (4 x $H100, CUDA 12.8)"
kc patch node "$NODE" --subresource=status --type=json -p='[{"op":"add","path":"/status/capacity/nvidia.com~1gpu","value":"4"},{"op":"add","path":"/status/allocatable/nvidia.com~1gpu","value":"4"}]' >/dev/null ||
	fail "patching the node's GPU capacity failed"
h100_labels
# grep without -q reads all input: with pipefail, an early exit would fail kubectl with SIGPIPE.
policy_ready() { kc -n kube-system logs -l app=kindnet --tail=-1 | grep 'Policy engine is ready' >/dev/null; }
wait_until 120 "kindnet's NetworkPolicy engine" policy_ready || fail "kindnet never logged 'Policy engine is ready'"
ok_step

step "setup: users $ALICE and $BOB (user), $VERA (viewer)"
create_user "$ALICE" user
create_user "$BOB" user
create_user "$VERA" viewer
ok_step

# --- 1-3. Offers -----------------------------------------------------------------
step "1. offers: one H100 offer with 4 free; the viewer sees offers but can't create or list pods"
wait_free 4
o=$(offers "$ALICE" --model h100)
jq -e --arg p "$H100" 'length == 1 and .[0].gpuProduct == $p and .[0].gpuFree == 4 and .[0].maxGpusPerPod == 4 and
	.[0].cuda == "12.8" and .[0].cpuPerGpuMilli > 0 and .[0].memoryPerGpuBytes > 0' <<<"$o" >/dev/null ||
	fail "unexpected offers: $o"
log "  $(jq -r '.[0] | "\(.gpuProduct): \(.gpuFree)/\(.gpuTotal) free, max \(.maxGpusPerPod)/pod, CUDA \(.cuda), \(.cpuPerGpuMilli)m CPU and \(.memoryPerGpuBytes / 1073741824 | floor) GiB per GPU"' <<<"$o")"
offers "$VERA" >/dev/null || fail "the viewer can't list offers"
expect_fail '403|[Ff]orbidden' as "$VERA" pod create v1 --cluster "$CLUSTER_NAME" --model H100 --gpus 1 --template mock
[[ "$(api_code "$VERA" GET /api/v1/pods)" == 403 ]] || fail "viewer GET /api/v1/pods: $(head -c 200 "$E2E_DIR/api.out")"
ok_step

step "2. GPUs that aren't offered (RTX A4000, GH200, H100 MIG) give no offer"
for product in NVIDIA-RTX-A4000 NVIDIA-GH200-480GB NVIDIA-H100-80GB-HBM3-MIG-1g.10gb; do
	label_gpu "nvidia.com/gpu.product=$product"
	wait_until 120 "no offers for $product" no_offers || fail "$product is offered: $(offers "$ALICE" | jq -c .)"
	log "  $product: no offer"
	# Back to H100 before the next product, so each check sees a change.
	h100_labels
	wait_free 4
done
ok_step

step "3. CUDA 12.2 is below the H100's minimum: no offer"
label_gpu nvidia.com/cuda.runtime-version.minor=2 nvidia.com/cuda.runtime-version.full=12.2
wait_until 120 "no offers with CUDA 12.2" no_offers || fail "offered with CUDA 12.2: $(offers "$ALICE" | jq -c .)"
h100_labels
wait_free 4
ok_step

# --- 4-7. Create, exec, logs, port-forward -----------------------------------------
step "4. alice creates a1 (2 GPUs, mock template, port 8080); its objects are hardened"
as "$ALICE" pod create a1 --cluster "$CLUSTER_NAME" --model H100 --gpus 2 --disk 10 --template mock --port 8080:http \
	--wait --timeout 5m >/dev/null || fail "a1 did not become Running: $(pod_json "$ALICE" a1 | jq -c '{phase, message}')"
A1=$(pod_json "$ALICE" a1)
A1_ID=$(jq -r .id <<<"$A1")
ALICE_ID=$(jq -r .ownerId <<<"$A1")
NS="hub-u-${ALICE_ID#u-}" # the user ID without its "u-" prefix
[[ "$(kc get ns "$NS" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" == baseline ]] ||
	fail "namespace $NS is missing or not PSA enforce=baseline"
subj=$(kc -n "$NS" get rolebinding hub-pod-user -o json | jq -c '[.subjects[] | {kind, name}]')
[[ "$subj" == "[{\"kind\":\"User\",\"name\":\"hub:local:$ALICE\"}]" ]] || fail "RoleBinding hub-pod-user subjects: $subj"
kc -n "$NS" get networkpolicy hub-pods-default >/dev/null || fail "no NetworkPolicy hub-pods-default"
kc -n "$NS" get pvc "$A1_ID-data" >/dev/null || fail "no PVC $A1_ID-data"
kc -n "$NS" get statefulset "$A1_ID" >/dev/null || fail "no StatefulSet $A1_ID"
spec=$(kc -n "$NS" get pod "$A1_ID-0" -o json | jq '.spec')
jq -e '.containers[0].resources.requests["nvidia.com/gpu"] == "2"' <<<"$spec" >/dev/null || fail "the pod doesn't request 2 GPUs"
jq -e '.containers[0].securityContext as $c | ($c.capabilities.drop | index("NET_RAW")) != null and
	$c.allowPrivilegeEscalation == false' <<<"$spec" >/dev/null || fail "container securityContext: $(jq -c '.containers[0].securityContext' <<<"$spec")"
jq -e '(.containers[0].securityContext.seccompProfile.type // .securityContext.seccompProfile.type) == "RuntimeDefault"' <<<"$spec" >/dev/null ||
	fail "seccomp is not RuntimeDefault"
jq -e '.automountServiceAccountToken == false' <<<"$spec" >/dev/null || fail "automountServiceAccountToken is not false"
log "  $A1_ID in $NS: PSA baseline, owner-only RoleBinding, NetworkPolicy, PVC, 2 GPUs, NET_RAW dropped"
wait_free 2
ok_step

step "5. exec: output comes back and the exit code is the remote shell's"
pexec "$ALICE" a1 'echo ok; exit 3'
[[ "$PEXEC_RC" == 3 && "$PEXEC_OUT" == *ok* ]] || fail "exec: exit $PEXEC_RC, output: ${PEXEC_OUT:0:300}"
pexec "$ALICE" a1 'exit 0'
[[ "$PEXEC_RC" == 0 ]] || fail "exec exit 0 gave $PEXEC_RC: ${PEXEC_OUT:0:300}"
# No explicit exit: the end of stdin ends the shell (spec 13 §10).
pexec "$ALICE" a1 'echo ok'
[[ "$PEXEC_RC" == 0 && "$PEXEC_OUT" == ok ]] || fail "exec 'echo ok': exit $PEXEC_RC, output: ${PEXEC_OUT:0:300}"
ok_step

step "6. logs: --tail works and -f keeps streaming"
as "$ALICE" pod logs a1 --tail 10 >/dev/null || fail "pod logs --tail failed"
start_bg "$E2E_DIR/pod-logs-f.out" as "$ALICE" pod logs a1 -f
pid=$BG_PID
sleep 4
kill -0 "$pid" 2>/dev/null || fail "logs -f ended at once: $(cat "$E2E_DIR/pod-logs-f.out")"
stop_bg "$pid"
ok_step

step "7. port-forward: an undeclared port is refused; data flows on the declared one"
expect_fail '8080' as "$ALICE" pod port-forward a1 9999
pexec "$ALICE" a1 'mkdir -p /tmp/www && echo pf-ok > /tmp/www/index.html && httpd -p 8080 -h /tmp/www </dev/null >/dev/null 2>&1 && echo started'
[[ "$PEXEC_OUT" == *started* ]] || fail "could not start httpd in a1: ${PEXEC_OUT:0:300}"
start_bg "$E2E_DIR/pod-pf.out" as "$ALICE" pod port-forward a1 "$LOCAL_PF_PORT:8080"
pid=$BG_PID
pf_up() { grep -q "Forwarding from 127.0.0.1:$LOCAL_PF_PORT" "$E2E_DIR/pod-pf.out"; }
wait_until 30 "the port-forward" pf_up || { stop_bg "$pid"; fail "port-forward: $(cat "$E2E_DIR/pod-pf.out")"; }
# Plain HTTP to 127.0.0.1 only: the local end of a tunnel that runs over
# HTTPS through the gateway.
out=$(curl -sf --max-time 10 "http://127.0.0.1:$LOCAL_PF_PORT/") || { stop_bg "$pid"; fail "no answer on the forwarded port"; }
stop_bg "$pid"
[[ "$out" == pf-ok ]] || fail "the forwarded port answered: $out"
ok_step

step "7b. browser link (spec 13 §10.2): the ticket sets a cookie on the pods origin and the app answers; nothing else gets in"
# httpd from step 7 still serves pf-ok on 8080.
code=$(api_code "$ALICE" POST "/api/v1/pods/$A1_ID/links" -H 'Content-Type: application/json' -d '{"port":8080}')
[[ "$code" == 201 ]] || fail "alice's link: $code $(head -c 200 "$E2E_DIR/api.out")"
link=$(jq -r .url "$E2E_DIR/api.out")
[[ "$link" == "$HUB_PODS_PUBLIC_URL/p/$A1_ID/8080/_hub/auth?ticket="* ]] || fail "link: ${link%%\?*}"
jar="$E2E_DIR/link.jar"
rm -f "$jar"
code=$(hcurl -L -c "$jar" -b "$jar" -o "$E2E_DIR/link.out" -w '%{http_code}' --max-time 15 "$link" || true)
[[ "$code" == 200 && "$(cat "$E2E_DIR/link.out")" == pf-ok ]] || fail "through the link: $code $(head -c 200 "$E2E_DIR/link.out")"
grep -q "hubpod_${A1_ID}_8080" "$jar" || fail "no pod cookie in the jar"
code=$(hcurl -o /dev/null -w '%{http_code}' -c "$jar" -b "$jar" "$link" || true)
[[ "$code" == 404 ]] || fail "a used ticket: $code"
code=$(hcurl -o /dev/null -w '%{http_code}' "$HUB_PODS_PUBLIC_URL/p/$A1_ID/8080/" || true)
[[ "$code" == 404 ]] || fail "no cookie: $code"
code=$(hcurl -o /dev/null -w '%{http_code}' -H "Cookie: hubpod_${A1_ID}_8080=forged.x" "$HUB_PODS_PUBLIC_URL/p/$A1_ID/8080/" || true)
[[ "$code" == 404 ]] || fail "a forged cookie: $code"
code=$(api_code "$BOB" POST "/api/v1/pods/$A1_ID/links" -H 'Content-Type: application/json' -d '{"port":8080}')
[[ "$code" == 404 ]] || fail "bob's link to alice's pod: $code"
code=$(hcurl -o /dev/null -w '%{http_code}' -b "$jar" "$HUB_PUBLIC_URL/p/$A1_ID/8080/" || true)
[[ "$code" == 404 ]] || fail "the main origin served /p/: $code"
code=$(hcurl -o /dev/null -w '%{http_code}' -H @"$(auth_header "$ALICE")" "$HUB_PODS_PUBLIC_URL/api/v1/auth/me" || true)
[[ "$code" == 404 ]] || fail "the pods origin served /api: $code"
rm -f "$jar"
ok_step

# --- 8-9. Owner isolation -------------------------------------------------------------
step "7c. ssh (spec 13 §10.4): hubctl pod ssh adds a key and runs a command through the hub"
if ! command -v ssh >/dev/null || ! command -v ssh-keygen >/dev/null; then
	fail "ssh and ssh-keygen are needed on this machine"
fi
jq -e '.initContainers[0].name == "hub-tools"' <<<"$spec" >/dev/null ||
	fail "a1 has no hub-tools init container: is HUB_POD_TOOLS_IMAGE set on the hub (dev-up sets it)?"
rm -f "$E2E_DIR/ssh-key" "$E2E_DIR/ssh-key.pub" "$E2E_DIR/known_hosts"
ssh-keygen -q -t ed25519 -N '' -C e2e -f "$E2E_DIR/ssh-key" || fail "ssh-keygen failed"
# A temporary known_hosts: the first run records the pod's host key under
# hubctl-<podId>, later runs must match it (StrictHostKeyChecking=yes).
pod_ssh() {
	as "$ALICE" pod ssh a1 -i "$E2E_DIR/ssh-key" -- -o "UserKnownHostsFile=$E2E_DIR/known_hosts" \
		-o "StrictHostKeyChecking=$1" -o BatchMode=yes -o ConnectTimeout=30 'echo ssh-ok; id -u' 2>"$E2E_DIR/ssh.err"
}
out=$(pod_ssh accept-new) || fail "pod ssh failed: $(tail -5 "$E2E_DIR/ssh.err")"
[[ "$out" == $'ssh-ok\n0' ]] || fail "pod ssh printed: ${out:0:300}"
grep -q "^hubctl-$A1_ID " "$E2E_DIR/known_hosts" || fail "known_hosts has no hubctl-$A1_ID entry"
out=$(pod_ssh yes) || fail "the second pod ssh failed: $(tail -5 "$E2E_DIR/ssh.err")"
[[ "$out" == $'ssh-ok\n0' ]] || fail "the second pod ssh printed: ${out:0:300}"
pexec "$ALICE" a1 'grep -c hubctl /hub/ssh/u/authorized_keys'
[[ "$PEXEC_OUT" == 1 ]] || fail "the key should be added once, authorized_keys has: ${PEXEC_OUT:0:100}"
# Bob gets 404 for a1.
expect_fail 'no pod|not yours|404' as "$BOB" pod ssh-proxy "$A1_ID" </dev/null
as "$ALICE" pod ssh-config a1 -i "$E2E_DIR/ssh-key" | grep -q "ProxyCommand .*pod ssh-proxy $A1_ID --key " ||
	fail "pod ssh-config has no ProxyCommand"
log "  ssh as root through the hub; host key recorded as hubctl-$A1_ID and checked again; key added once"
ok_step

step "7d. cp (spec 13 §10.5): a directory goes up and comes back unchanged; bob gets 404"
rm -rf "$E2E_DIR/cp-src" "$E2E_DIR/cp-back"
mkdir -p "$E2E_DIR/cp-src/sub" "$E2E_DIR/cp-back"
printf 'one\n' >"$E2E_DIR/cp-src/a.txt"
printf "it's two\n" >"$E2E_DIR/cp-src/sub/b c.txt"
chmod 750 "$E2E_DIR/cp-src/a.txt"
as "$ALICE" pod cp "$E2E_DIR/cp-src" a1:/workspace/cp-e2e || fail "pod cp upload failed"
pexec "$ALICE" a1 'ls /workspace/cp-e2e/sub'
[[ "$PEXEC_RC" == 0 && "$PEXEC_OUT" == "b c.txt" ]] || fail "ls in the pod: exit $PEXEC_RC, output: ${PEXEC_OUT:0:300}"
as "$ALICE" pod cp a1:/workspace/cp-e2e "$E2E_DIR/cp-back/got" || fail "pod cp download failed"
diff -r "$E2E_DIR/cp-src" "$E2E_DIR/cp-back/got" || fail "the copy came back different"
[[ $(stat -c %a "$E2E_DIR/cp-back/got/a.txt" 2>/dev/null || stat -f %Lp "$E2E_DIR/cp-back/got/a.txt") == 750 ]] ||
	fail "mode bits were not kept"
expect_fail 'no pod|not yours|404' as "$BOB" pod cp "$E2E_DIR/cp-src" "$A1_ID:/tmp/x"
log "  a directory up and back through the hub with tar (diff -r clean, modes kept); bob refused"
ok_step

step "8. bob can't reach alice's pod through the hub (404), nor /k8s (403)"
for path in "/api/v1/pods/$A1_ID" "/api/v1/pods/$A1_ID/logs" "/api/v1/pods/$A1_ID/events"; do
	code=$(api_code "$BOB" GET "$path")
	[[ "$code" == 404 ]] || fail "bob GET $path: $code"
done
code=$(api_code "$BOB" POST "/api/v1/pods/$A1_ID/portforward?ports=8080")
[[ "$code" == 404 ]] || fail "bob port-forward: $code"
code=$(ws_code "$BOB" "/api/v1/pods/$A1_ID/exec")
[[ "$code" == 404 ]] || fail "bob exec upgrade: $code"
expect_fail 'no pod named|no such pod|not found|404' as "$BOB" pod get "$A1_ID"
as "$BOB" -o json pod list | jq -e --arg id "$A1_ID" 'all(.[]; .id != $id)' >/dev/null || fail "bob's pod list shows a1"
# hubctl refuses the user role before calling the hub; the hub's /k8s route
# must refuse it too.
expect_fail '403|[Ff]orbidden|no kubectl access' as "$BOB" kubectl "$CLUSTER_NAME" -- get pods
code=$(api_code "$BOB" GET "/k8s/$(cluster_json | jq -r .id)/api/v1/namespaces/$NS/pods")
[[ "$code" == 403 ]] || fail "bob on /k8s: $code $(head -c 200 "$E2E_DIR/api.out")"
ok_step

step "9. Kubernetes RBAC: only alice may exec, read logs and port-forward in her namespace"
# (pods/exec style names would be read as a resource name; use --subresource.)
for check in "create exec" "get log" "create portforward"; do
	read -r verb sub <<<"$check"
	[[ "$(kc auth can-i "$verb" pods --subresource="$sub" -n "$NS" --as "hub:local:$BOB" --as-group hub:users 2>/dev/null || true)" == no ]] ||
		fail "bob can $verb pods/$sub in $NS"
	[[ "$(kc auth can-i "$verb" pods --subresource="$sub" -n "$NS" --as "hub:local:$ALICE" --as-group hub:users 2>/dev/null || true)" == yes ]] ||
		fail "alice can't $verb pods/$sub in $NS"
done
ok_step

# --- 10. Network policy ---------------------------------------------------------------
step "10. NetworkPolicy: no kube API from the pod, DNS works, other namespaces can't reach it"
pexec "$ALICE" a1 'if nc -w 3 10.96.0.1 443 </dev/null; then echo api-open; else echo api-blocked; fi'
[[ "$PEXEC_OUT" == *api-blocked* ]] || fail "a1 reached the kube API: ${PEXEC_OUT:0:300}"
pexec "$ALICE" a1 'nslookup kubernetes.default.svc.cluster.local >/dev/null 2>&1 && echo dns-ok || echo dns-fail'
[[ "$PEXEC_OUT" == *dns-ok* ]] || fail "DNS from a1 failed: ${PEXEC_OUT:0:300}"
svc=$(kc -n "$NS" get svc -o json | jq -r '.items[0].metadata.name // empty')
[[ -n "$svc" ]] || fail "a1 has no Service in $NS"
kc -n hub-workloads delete pod np-probe --ignore-not-found --wait >/dev/null
kc -n hub-workloads run np-probe --image="$POD_MOCK_IMAGE" --image-pull-policy=IfNotPresent --restart=Never \
	--command -- sh -c "if nc -w 3 $svc.$NS.svc.cluster.local 8080 </dev/null; then echo open; else echo blocked; fi" >/dev/null
probe_done() { [[ "$(kc -n hub-workloads get pod np-probe -o jsonpath='{.status.phase}')" == Succeeded ]]; }
wait_until 60 "the probe pod" probe_done || fail "probe pod: $(kc -n hub-workloads get pod np-probe -o wide 2>&1)"
probe=$(kc -n hub-workloads logs np-probe)
kc -n hub-workloads delete pod np-probe --wait=false >/dev/null
[[ "$probe" == blocked ]] || fail "a pod in hub-workloads reached a1's Service: $probe"
ok_step

# --- 11. Admin access is audited ---------------------------------------------------------
step "11. admin reads a1's logs: the owner sees a pod.admin_access event"
as admin pod logs "$A1_ID" --tail 1 >/dev/null || fail "admin pod logs failed"
admin_event() {
	[[ "$(api_code "$ALICE" GET "/api/v1/pods/$A1_ID/events")" == 200 ]] &&
		jq -e 'any(.items[]; .type == "pod.admin_access")' "$E2E_DIR/api.out" >/dev/null
}
wait_until 30 "the pod.admin_access event" admin_event || fail "no pod.admin_access event: $(head -c 600 "$E2E_DIR/api.out")"
jq -e '.kubernetesEvents == "available"' "$E2E_DIR/api.out" >/dev/null || fail "kubernetesEvents is not available"
ok_step

# --- 12-16. Scheduling, stop/start, restart, ledger ------------------------------------------
step "12. over-ask: a2 with 4 GPUs stays Pending while a1 holds 2, and reserves them in the offers"
as "$ALICE" pod create a2 --cluster "$CLUSTER_NAME" --gpu-product $H100 --gpus 4 --template mock >/dev/null ||
	fail "creating a2 failed"
wait_phase "$ALICE" a2 Pending 60
sleep 20
a2=$(pod_json "$ALICE" a2)
[[ "$(jq -r .phase <<<"$a2")" == Pending ]] || fail "a2 is $(jq -c '{phase, message}' <<<"$a2")"
log "  a2 Pending: $(jq -r .message <<<"$a2")"
# Spec 13 §5.3: gpuFree also subtracts this hub's unscheduled pods, so the 4
# GPUs a2 waits for count as taken (2 - 4, clamped at 0).
free_is 0 || fail "offers show $(h100_free) free with a2 pending, want 0"
as "$ALICE" pod delete a2 --yes >/dev/null || fail "deleting a2 failed"
wait_free 2
ok_step

step "13. stop a1: GPUs are released, the disk stays"
pexec "$ALICE" a1 'echo keep-me > /workspace/keep.txt && echo written'
[[ "$PEXEC_OUT" == *written* ]] || fail "writing /workspace failed: ${PEXEC_OUT:0:300}"
as "$ALICE" pod stop a1 >/dev/null || fail "stop failed"
wait_phase "$ALICE" a1 Stopped
[[ "$(kc -n "$NS" get statefulset "$A1_ID" -o jsonpath='{.spec.replicas}')" == 0 ]] || fail "the StatefulSet isn't scaled to 0"
kc -n "$NS" get pvc "$A1_ID-data" >/dev/null || fail "the PVC is gone after stop"
wait_free 4
ok_step

step "14. start a1: Running again, /workspace kept"
as "$ALICE" pod start a1 >/dev/null || fail "start failed"
wait_phase "$ALICE" a1 Running
pexec "$ALICE" a1 'cat /workspace/keep.txt'
[[ "$PEXEC_OUT" == *keep-me* ]] || fail "/workspace/keep.txt after start: ${PEXEC_OUT:0:300}"
ok_step

step "15. restart a1: a new Kubernetes pod on the same node"
old_uid=$(kc -n "$NS" get pod "$A1_ID-0" -o jsonpath='{.metadata.uid}')
old_node=$(kc -n "$NS" get pod "$A1_ID-0" -o jsonpath='{.spec.nodeName}')
as "$ALICE" pod restart a1 >/dev/null || fail "restart failed"
new_pod() {
	local uid
	uid=$(kc -n "$NS" get pod "$A1_ID-0" -o jsonpath='{.metadata.uid}' 2>/dev/null)
	[[ -n "$uid" && "$uid" != "$old_uid" ]]
}
wait_until 120 "a new pod for a1" new_pod || fail "the pod UID did not change"
wait_phase "$ALICE" a1 Running
[[ "$(kc -n "$NS" get pod "$A1_ID-0" -o jsonpath='{.spec.nodeName}')" == "$old_node" ]] || fail "a1 moved to another node"
ok_step

step "15b. ssh after the restart: the host key (on the disk) is unchanged and the key is added again"
out=$(pod_ssh yes) || fail "pod ssh after the restart failed: $(tail -5 "$E2E_DIR/ssh.err")"
[[ "$out" == $'ssh-ok\n0' ]] || fail "pod ssh after the restart printed: ${out:0:300}"
ok_step

step "16. ledger: a1 has GPU seconds"
gpu_seconds() { (($(pod_json "$ALICE" a1 | jq -r .gpuSeconds) > 0)); }
wait_until 120 "a1's gpuSeconds" gpu_seconds || fail "gpuSeconds is $(pod_json "$ALICE" a1 | jq -r .gpuSeconds)"
log "  gpuSeconds $(pod_json "$ALICE" a1 | jq -r .gpuSeconds)"
ok_step

# --- 17. Destroy ------------------------------------------------------------------------
step "17. delete a1: its objects, its disk and alice's namespace go"
as "$ALICE" pod delete a1 --yes >/dev/null || fail "delete failed"
a1_listed() { as "$ALICE" -o json pod list | jq -e --arg id "$A1_ID" 'any(.[]; .id == $id)' >/dev/null; }
a1_unlisted() { ! a1_listed; }
wait_until 120 "a1 to leave the list" a1_unlisted || fail "a1 still listed"
ns_gone() { ! kc get ns "$NS" >/dev/null 2>&1; }
wait_until 180 "namespace $NS to go" ns_gone || fail "namespace $NS is still there: $(kc -n "$NS" get all,pvc 2>&1 | head -10)"
wait_free 4
ok_step

# --- 18. Orphaned pods (spec 13 D8) ----------------------------------------------------------
step "18. disabling alice orphans and stops her pod; admin can't start it but can delete it"
as "$ALICE" pod create a3 --cluster "$CLUSTER_NAME" --model H100 --gpus 1 --template mock --wait --timeout 5m >/dev/null ||
	fail "a3 did not become Running"
A3_ID=$(pod_json "$ALICE" a3 | jq -r .id)
as admin user update "$ALICE" --disabled=true >/dev/null || fail "disabling alice failed"
a3_orphan_stopped() { pod_json admin "$A3_ID" | jq -e '.orphaned == true and .phase == "Stopped"' >/dev/null; }
wait_until 180 "a3 to be orphaned and stopped" a3_orphan_stopped ||
	fail "a3: $(pod_json admin "$A3_ID" | jq -c '{orphaned, phase, message}')"
as admin -o json pod list --all | jq -e --arg id "$A3_ID" 'any(.[]; .id == $id and .orphaned == true)' >/dev/null ||
	fail "pod list --all doesn't show a3 as orphaned"
[[ "$(api_code admin POST "/api/v1/pods/$A3_ID/start")" == 409 ]] || fail "admin start of an orphaned pod: $(head -c 300 "$E2E_DIR/api.out")"
as admin pod delete "$A3_ID" --yes >/dev/null || fail "admin delete of a3 failed"
a3_gone() { [[ "$(api_code admin GET "/api/v1/pods/$A3_ID")" == 404 ]]; }
wait_until 120 "a3 to go" a3_gone || fail "a3 is still there"
as admin user update "$ALICE" --disabled=false >/dev/null || fail "enabling alice failed"
ok_step

# --- 19. An agent without the pods RBAC (installed before P1-2) -------------------------------
# The agent checks once per 5 minutes (and at start) that it may create
# namespaces and bind the hub-pod-user ClusterRole; without that it reports
# podsSupported=false and the offers say the agent needs a re-install. Here
# the agent's own ClusterRole loses "create namespaces", the agent restarts,
# and then the saved ClusterRole is put back (as re-applying install.yaml does).
step "19. an agent without the pods RBAC: offers say 'agent needs re-install'; restoring it brings them back"
kc get clusterrole hub-agent -o json | jq 'del(.metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp, .metadata.managedFields)' >"$RBAC_BACKUP"
jq '.rules |= map(if (.resources | index("namespaces")) then .verbs -= ["create"] else . end)' "$RBAC_BACKUP" | kc replace -f - >/dev/null ||
	fail "removing create namespaces from ClusterRole hub-agent failed"
kc -n hub-system rollout restart deploy/hub-agent >/dev/null
reinstall_note() { offers "$ALICE" | jq -e 'length > 0 and all(.[]; .unavailableReason == "agent needs re-install")' >/dev/null; }
wait_until 120 "the re-install note" reinstall_note || fail "offers: $(offers "$ALICE" | jq -c .)"
log "  offers: $(offers "$ALICE" | jq -r '.[0].unavailableReason')"
restore_agent_rbac
# The offer keeps its free count while it is unavailable, so wait for both.
offer_back() { offers "$ALICE" | jq -e 'length == 1 and .[0].gpuFree == 4 and (.[0].unavailableReason // "") == ""' >/dev/null; }
wait_until 120 "the offer to return" offer_back || fail "offers after the restore: $(offers "$ALICE" | jq -c .)"
e2e_wait_connected 90
ok_step

step "cleanup: pods and users"
cleanup_pods_and_users
ok_step

log "total $((SECONDS - SCRIPT_START))s"
printf '\n%sGPU PODS E2E PASSED%s\n' "$C_OK" "$C_OFF"
