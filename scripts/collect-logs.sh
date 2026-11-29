#!/usr/bin/env bash
# collect-logs.sh <dir>: save the dev environment's logs for debugging a failed
# e2e (the CI artifact): gateway, hub, portal and LiteLLM containers, the agent, the
# hub-workloads objects and events. These logs carry no secrets by design (the
# hub never logs passwords or tokens, the gateway redacts Authorization,
# Cookie and ?token=); every file is filtered once more for token and session
# patterns before it is kept. Never collects Secrets, kubeconfigs or .dev/.
set -uo pipefail
umask 077

# shellcheck source=scripts/lib/common.sh
source "$(dirname "$0")/lib/common.sh"

out=${1:?usage: collect-logs.sh <dir>}
mkdir -p "$out"

redact() {
	sed -E \
		-e 's/hub_pat_[A-Za-z0-9]+/hub_pat_REDACTED/g' \
		-e 's/(hub_session=)[A-Za-z0-9_-]+/\1REDACTED/g' \
		-e 's/([?&]token=)[^&" ]+/\1REDACTED/g' \
		-e 's/(Bearer )[A-Za-z0-9._~+\/=-]+/\1REDACTED/g' \
		-e 's/sk-[A-Za-z0-9_-]+/sk-REDACTED/g' \
		-e 's#([a-z]+://[^:/@ ]+:)[^@ ]+@#\1REDACTED@#g'
}

save() { # save <file> <command...>
	local f=$1
	shift
	"$@" 2>&1 | redact >"$out/$f" || true
}

for c in "$GATEWAY_CONTAINER" "$HUB_CONTAINER" "$PORTAL_CONTAINER"; do
	save "$c.log" docker logs "$c"
done
# The LiteLLM add-on, when dev-up started it (its keys are sk-…, redacted).
for c in "$LITELLM_CONTAINER" "$LITELLM_DB_CONTAINER"; do
	docker container inspect "$c" >/dev/null 2>&1 && save "$c.log" docker logs --tail 2000 "$c"
done
docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' 2>&1 | redact >"$out/containers.txt" || true
if [[ -s "$KUBECONFIG_FILE" ]]; then
	save agent.log kc -n hub-system logs deploy/hub-agent --all-containers --tail=2000
	save agent-previous.log kc -n hub-system logs deploy/hub-agent --previous --tail=2000
	save hub-system.txt kc -n hub-system get deploy,rs,pods -o wide
	save hub-workloads.txt kc -n hub-workloads get deploy,rs,pods,svc -o wide
	save events.txt kc get events -A --sort-by=.lastTimestamp
	save nodes.txt kc describe nodes
fi
ls -l "$out"
