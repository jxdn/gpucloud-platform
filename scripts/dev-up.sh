#!/usr/bin/env bash
# dev-up.sh: the local dev environment (spec 09 §11.3, doc 11 §2.5 and §4).
#
#   kind cluster dev-edge-1 ──┐
#   gateway (Caddy, internal CA, https://localhost:8443) ──> hub:8080, portal:80
#           (and https://localhost:8445, the pods origin for browser links) ──> hub:8082
#   hub ──> litellm:4000 (metered /ep calls) ──> hub:8081 ──> agent tunnel
#   all on Docker network "kind"; the agent dials https://gateway:8443
#
# Idempotent: re-running keeps the kind cluster, the hub's data and the dev CA,
# and recreates the gateway, hub and portal containers from the current images.
#
# Env: LOCAL=1 builds every image and hubctl from the sibling repos (also the
# default while any version in versions.env is "dev"). BUILD_REF=<git ref>
# (e.g. HEAD) builds them from that commit of each repo instead of the working
# tree, so uncommitted work in progress is left out. SKIP_BUILD=1 reuses the
# images already in the local Docker daemon. DEV_AGENT_URL and
# DEV_GATEWAY_NAMES: see scripts/lib/common.sh and the README troubleshooting.
# DEV_LITELLM=0 leaves out the LiteLLM metering add-on (containers litellm and
# litellm-db), so the hub runs as in MVP-1; the add-on's data volume is kept.
set -euo pipefail
umask 077

# shellcheck source=scripts/lib/common.sh
source "$(dirname "$0")/lib/common.sh"

need_tools docker kind kubectl curl jq openssl
kind_version=$(kind version -q 2>/dev/null || true)
[[ "${kind_version#v}" == 0.33.0 ]] || log "warning: kind $kind_version found, ADR 0002 pins v0.33.0"
docker info >/dev/null 2>&1 || die "Docker is not running"

mkdir -p "$DEV_DIR" "$PLATFORM_DIR/bin"
chmod 0700 "$DEV_DIR"

# build_image_at_ref <repo> <dockerfile> <image>: docker build of one commit
# (BUILD_REF) of a sibling repo, with git archive as the build context.
build_image_at_ref() {
	local repo=$1 dockerfile=$2 image=$3 dir="$WORKSPACE_DIR/$1" logf
	logf="$DEV_DIR/build-${image%%:*}.log"
	local version commit
	version=$(git -C "$dir" describe --tags --always "$BUILD_REF")
	commit=$(git -C "$dir" rev-parse --short "$BUILD_REF")
	git -C "$dir" archive --format=tar "$BUILD_REF" |
		docker buildx build --load --build-arg "VERSION=$version" --build-arg "COMMIT=$commit" \
			-t "$image" -f "$dockerfile" - >"$logf" 2>&1 ||
		die "$image build from $repo@$BUILD_REF failed, see $logf"
}

# build_hubctl_at_ref builds bin/hubctl from BUILD_REF of gpucloud-cli, with
# the gpucloud-api version in its go.mod (like the images).
build_hubctl_at_ref() {
	local dir="$WORKSPACE_DIR/gpucloud-cli" src version commit
	src=$(mktemp -d)
	version=$(git -C "$dir" describe --tags --always "$BUILD_REF")
	commit=$(git -C "$dir" rev-parse --short "$BUILD_REF")
	git -C "$dir" archive --format=tar "$BUILD_REF" | tar -x -C "$src"
	(cd "$src" && GOWORK=off CGO_ENABLED=0 go build -trimpath \
		-ldflags "-s -w -X github.com/jxdn/gpucloud-api/version.Version=$version -X github.com/jxdn/gpucloud-api/version.Commit=$commit" \
		-o "$HUBCTL" ./cmd/hubctl) >"$DEV_DIR/build-cli.log" 2>&1 ||
		die "hubctl build from gpucloud-cli@$BUILD_REF failed, see $DEV_DIR/build-cli.log"
	rm -rf "$src"
}

# 1. Images and hubctl.
if [[ "${SKIP_BUILD:-}" == 1 ]]; then
	log "SKIP_BUILD=1: using the images already in Docker and the existing bin/hubctl"
	for img in "$HUB_IMAGE" "$AGENT_IMAGE" "$MOCKLLM_IMAGE" "$PORTAL_IMAGE" "$PODTOOLS_IMAGE"; do
		docker image inspect "$img" >/dev/null 2>&1 || die "image $img is missing: run without SKIP_BUILD"
	done
	[[ -x "$HUBCTL" ]] || die "$HUBCTL is missing: run without SKIP_BUILD"
elif local_build; then
	for repo in gpucloud-hub gpucloud-agent gpucloud-portal gpucloud-cli; do
		[[ -d "$WORKSPACE_DIR/$repo" ]] || die "$WORKSPACE_DIR/$repo is missing: run make workspace"
	done
	if [[ -n "${BUILD_REF:-}" ]]; then
		log "building images and hubctl from $BUILD_REF of the sibling repos ..."
		build_image_at_ref gpucloud-hub Dockerfile "$HUB_IMAGE"
		build_image_at_ref gpucloud-agent Dockerfile.agent "$AGENT_IMAGE"
		build_image_at_ref gpucloud-agent Dockerfile.mockllm "$MOCKLLM_IMAGE"
		build_image_at_ref gpucloud-portal Dockerfile "$PORTAL_IMAGE"
		if git -C "$WORKSPACE_DIR/gpucloud-hub" cat-file -e "$BUILD_REF:Dockerfile.podtools" 2>/dev/null; then
			build_image_at_ref gpucloud-hub Dockerfile.podtools "$PODTOOLS_IMAGE"
		else
			log "gpucloud-hub@$BUILD_REF has no Dockerfile.podtools: pods get no SSH"
			PODTOOLS_IMAGE=""
		fi
		build_hubctl_at_ref
	else
		log "building images from the sibling repos (make image-load) ..."
		make -s -C "$WORKSPACE_DIR/gpucloud-hub" image-load >"$DEV_DIR/build-hub.log" 2>&1 ||
			die "hub image build failed, see $DEV_DIR/build-hub.log"
		make -s -C "$WORKSPACE_DIR/gpucloud-hub" image-load-podtools >"$DEV_DIR/build-podtools.log" 2>&1 ||
			die "pod tools image build failed, see $DEV_DIR/build-podtools.log"
		make -s -C "$WORKSPACE_DIR/gpucloud-agent" image-load >"$DEV_DIR/build-agent.log" 2>&1 ||
			die "agent image build failed, see $DEV_DIR/build-agent.log"
		make -s -C "$WORKSPACE_DIR/gpucloud-portal" image-load >"$DEV_DIR/build-portal.log" 2>&1 ||
			die "portal image build failed, see $DEV_DIR/build-portal.log"
		make -s -C "$WORKSPACE_DIR/gpucloud-cli" build >"$DEV_DIR/build-cli.log" 2>&1 ||
			die "hubctl build failed, see $DEV_DIR/build-cli.log"
		cp "$WORKSPACE_DIR/gpucloud-cli/bin/hubctl" "$HUBCTL"
	fi
	ok "images $HUB_IMAGE, $AGENT_IMAGE, $MOCKLLM_IMAGE, $PORTAL_IMAGE and bin/hubctl built"
else
	log "pulling release images from versions.env ..."
	for img in "$HUB_IMAGE" "$AGENT_IMAGE" "$MOCKLLM_IMAGE" "$PORTAL_IMAGE" "$PODTOOLS_IMAGE"; do
		docker pull -q "$img" >/dev/null
	done
	need_tools go
	GOWORK=off GOBIN="$PLATFORM_DIR/bin" go install "github.com/jxdn/gpucloud-cli/cmd/hubctl@$CLI_VERSION"
	ok "release images and hubctl $CLI_VERSION ready"
fi

# 2. kind cluster (kubeconfig in .dev, so ~/.kube/config is left alone).
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
	kind export kubeconfig --name "$CLUSTER_NAME" --kubeconfig "$KUBECONFIG_FILE" >/dev/null 2>&1
	ok "kind cluster $CLUSTER_NAME already exists"
else
	log "creating kind cluster $CLUSTER_NAME ($KIND_NODE_IMAGE) ..."
	kind create cluster --config "$PLATFORM_DIR/dev/kind/dev-edge-1.yaml" --name "$CLUSTER_NAME" \
		--image "$KIND_NODE_IMAGE" --kubeconfig "$KUBECONFIG_FILE" --wait 180s >"$DEV_DIR/kind-create.log" 2>&1 ||
		die "kind create cluster failed, see $DEV_DIR/kind-create.log"
	ok "kind cluster $CLUSTER_NAME created"
fi
chmod 0600 "$KUBECONFIG_FILE"
# The hub's mock pod template image (busybox) too: Docker Hub pulls from
# inside kind can time out.
docker image inspect "$POD_MOCK_IMAGE" >/dev/null 2>&1 || docker pull -q "$POD_MOCK_IMAGE" >/dev/null
# The pod tools image (SSH in pods) when there is one.
load_images=("$AGENT_IMAGE" "$MOCKLLM_IMAGE" "$POD_MOCK_IMAGE")
[[ -n "$PODTOOLS_IMAGE" ]] && load_images+=("$PODTOOLS_IMAGE")
kind load docker-image --name "$CLUSTER_NAME" "${load_images[@]}" >"$DEV_DIR/kind-load.log" 2>&1 ||
	die "kind load failed, see $DEV_DIR/kind-load.log"
ok "loaded $AGENT_IMAGE, $MOCKLLM_IMAGE, ${POD_MOCK_IMAGE%%@*} and ${PODTOOLS_IMAGE:-no pod tools} into $CLUSTER_NAME"

# 3. Every container is recreated from the current images; volumes are kept.
docker rm -f "$GATEWAY_CONTAINER" "$HUB_CONTAINER" "$PORTAL_CONTAINER" \
	"$LITELLM_CONTAINER" "$LITELLM_DB_CONTAINER" >/dev/null 2>&1 || true

# 3a. The LiteLLM add-on (spec 12, ADR 0004): Postgres, then LiteLLM, started
# first because LiteLLM takes longest to come up (step 6 waits for it). Same
# secrets as deploy/compose/up.sh, generated once into .dev (0600). A database
# volume without its secrets file is reset: Postgres sets its password only
# when it creates the volume, and LITELLM_SALT_KEY encrypts what it stores.
if [[ "$DEV_LITELLM" == 1 ]]; then
	if [[ ! -s "$LITELLM_ENV_FILE" ]]; then
		if docker volume inspect "$LITELLM_DB_VOLUME" >/dev/null 2>&1; then
			log "no $LITELLM_ENV_FILE for the existing LiteLLM data: resetting volume $LITELLM_DB_VOLUME"
			docker volume rm "$LITELLM_DB_VOLUME" >/dev/null
		fi
		db_password=$(openssl rand -hex 24)
		{
			printf 'LITELLM_MASTER_KEY=sk-%s\n' "$(openssl rand -hex 24)"
			printf 'LITELLM_SALT_KEY=sk-%s\n' "$(openssl rand -hex 24)"
			printf 'POSTGRES_PASSWORD=%s\n' "$db_password"
			printf 'DATABASE_URL=postgresql://litellm:%s@%s:5432/litellm\n' "$db_password" "$LITELLM_DB_CONTAINER"
		} >"$LITELLM_ENV_FILE"
		unset db_password
	fi
	if [[ ! -s "$HUB_LITELLM_ENV_FILE" ]]; then
		{
			printf 'HUB_LITELLM_KEY_SECRET=%s\n' "$(openssl rand -hex 32)"
			printf 'HUB_UPSTREAM_KEY=%s\n' "$(openssl rand -hex 32)"
		} >"$HUB_LITELLM_ENV_FILE"
	fi
	chmod 0600 "$LITELLM_ENV_FILE" "$HUB_LITELLM_ENV_FILE"

	docker volume create "$LITELLM_DB_VOLUME" >/dev/null
	docker run -d --name "$LITELLM_DB_CONTAINER" --network "$DOCKER_NETWORK" \
		-v "$LITELLM_DB_VOLUME:/var/lib/postgresql/data" \
		--env-file "$LITELLM_ENV_FILE" -e POSTGRES_USER=litellm -e POSTGRES_DB=litellm \
		--cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --cap-add SETGID --cap-add SETUID \
		"$POSTGRES_IMAGE" >/dev/null
	# Over TCP: while it initialises a new volume, Postgres runs a temporary
	# server on its Unix socket only, then restarts.
	wait_until 90 "the LiteLLM database" docker exec "$LITELLM_DB_CONTAINER" pg_isready -h 127.0.0.1 -U litellm -d litellm ||
		{ docker logs --tail 50 "$LITELLM_DB_CONTAINER" >&2; exit 1; }
	# OPENSSL_armcap=0: OpenSSL in this image dies with SIGILL on some ARM CPUs
	# (Apple Silicon under colima) while probing CPU features (as in compose).
	docker run -d --name "$LITELLM_CONTAINER" --network "$DOCKER_NETWORK" \
		--env-file "$LITELLM_ENV_FILE" -e STORE_MODEL_IN_DB=True -e OPENSSL_armcap=0 \
		--health-cmd "python3 -c \"import urllib.request; urllib.request.urlopen('http://127.0.0.1:4000/health/liveliness', timeout=4)\"" \
		--health-interval 5s --health-timeout 5s --health-retries 5 --health-start-period 240s \
		--cap-drop ALL \
		"$LITELLM_IMAGE" --port 4000 >/dev/null
	ok "LiteLLM add-on starting on $LITELLM_URL (internal only)"
else
	log "DEV_LITELLM=0: no LiteLLM add-on, the hub runs as in MVP-1 (volume $LITELLM_DB_VOLUME kept)"
fi

# 3b. Gateway (Caddy, internal CA). Files go in with docker cp, not bind
# mounts, so this works with any Docker host (colima, Docker Desktop, CI).
docker volume create "$GATEWAY_VOLUME" >/dev/null
docker create --name "$GATEWAY_CONTAINER" --network "$DOCKER_NETWORK" \
	-p "127.0.0.1:$GATEWAY_PORT:$GATEWAY_PORT" \
	-p "127.0.0.1:$GATEWAY_PODS_PORT:$GATEWAY_PODS_PORT" \
	-v "$GATEWAY_VOLUME:/data" \
	-e GATEWAY_TLS=internal -e GATEWAY_HOST=localhost -e "GATEWAY_EXTRA_NAMES=gateway 127.0.0.1${DEV_GATEWAY_NAMES:+ $DEV_GATEWAY_NAMES}" \
	-e "GATEWAY_HTTPS_PORT=$GATEWAY_PORT" -e GATEWAY_HTTP_PORT=8080 \
	-e HUB_UPSTREAM=hub:8080 -e PORTAL_UPSTREAM=portal:80 \
	-e "GATEWAY_PODS_PORT=$GATEWAY_PODS_PORT" -e GATEWAY_PODS_HOST=localhost -e HUB_PODS_UPSTREAM=hub:8082 \
	--cap-drop ALL --cap-add NET_BIND_SERVICE \
	"$GATEWAY_IMAGE" >/dev/null
docker cp "$PLATFORM_DIR/deploy/gateway/Caddyfile" "$GATEWAY_CONTAINER:/etc/caddy/Caddyfile"
docker start "$GATEWAY_CONTAINER" >/dev/null
wait_until 60 "the gateway's internal CA" docker exec "$GATEWAY_CONTAINER" test -s "$GATEWAY_ROOT_CA" ||
	{ docker logs --tail 50 "$GATEWAY_CONTAINER" >&2; exit 1; }
docker cp "$GATEWAY_CONTAINER:$GATEWAY_ROOT_CA" "$CA_FILE.tmp"
mv "$CA_FILE.tmp" "$CA_FILE"
chmod 0644 "$CA_FILE" # a CA certificate is public
ok "gateway on $HUB_PUBLIC_URL, dev CA in .dev/ca.pem (sha256 $(openssl x509 -in "$CA_FILE" -noout -fingerprint -sha256 | cut -d= -f2))"

# 4. Hub. The admin password is generated once and kept in .dev; a hub volume
# without its password file is reset, since the admin is created only once.
if [[ ! -s "$ADMIN_PASSWORD_FILE" ]]; then
	if docker volume inspect "$HUB_VOLUME" >/dev/null 2>&1; then
		log "no $ADMIN_PASSWORD_FILE for the existing hub data: resetting volume $HUB_VOLUME"
		docker volume rm "$HUB_VOLUME" >/dev/null
	fi
	random_secret >"$ADMIN_PASSWORD_FILE"
fi
chmod 0600 "$ADMIN_PASSWORD_FILE"
hub_env="$DEV_DIR/hub.env"
printf 'HUB_BOOTSTRAP_ADMIN_PASSWORD=%s\n' "$(head -n1 "$ADMIN_PASSWORD_FILE")" >"$hub_env"
# The add-on's hub settings (spec 12 §3.1): none at all with DEV_LITELLM=0.
# LiteLLM calls the model servers back through the hub's internal listener,
# by the hub container's name.
if [[ "$DEV_LITELLM" == 1 ]]; then
	{
		printf 'HUB_LITELLM_URL=%s\n' "$LITELLM_URL"
		printf 'HUB_LITELLM_MASTER_KEY=%s\n' "$(sed -n 's/^LITELLM_MASTER_KEY=//p' "$LITELLM_ENV_FILE")"
		cat "$HUB_LITELLM_ENV_FILE"
		printf 'HUB_UPSTREAM_URL=http://%s:8081\n' "$HUB_CONTAINER"
	} >>"$hub_env"
fi
chmod 0600 "$hub_env"

# The gateway is the only proxy whose X-Forwarded-For the hub believes: its
# Docker network (doc 10 §15).
trusted=$(docker network inspect "$DOCKER_NETWORK" --format '{{range .IPAM.Config}}{{.Subnet}},{{end}}')
trusted=${trusted%,}
[[ -n "$trusted" ]] || die "cannot read the subnets of Docker network $DOCKER_NETWORK"

# The web shell's kubeconfig points at HUB_INTERNAL_URL. kubectl (v1.37) sends
# no bearer token to a plain http:// server, so the default loopback URL can't
# authenticate: use the gateway over HTTPS instead, verified with the dev CA
# (the hub writes HUB_AGENT_CA_FILE into that kubeconfig for https URLs).

# The CA goes in as a folder: docker cp creates /etc/gpucloud with these modes.
ca_dir="$DEV_DIR/hub-ca"
rm -rf "$ca_dir"
mkdir -p "$ca_dir"
cp "$CA_FILE" "$ca_dir/ca.pem"
chmod 0755 "$ca_dir"
chmod 0644 "$ca_dir/ca.pem"

docker volume create "$HUB_VOLUME" >/dev/null
docker create --name "$HUB_CONTAINER" --network "$DOCKER_NETWORK" \
	-v "$HUB_VOLUME:/data" \
	--env-file "$hub_env" \
	-e "HUB_PUBLIC_URL=$HUB_PUBLIC_URL" \
	-e "HUB_AGENT_URL=$HUB_AGENT_URL" \
	-e "HUB_INTERNAL_URL=$HUB_INTERNAL_URL" \
	-e HUB_PODS_LISTEN_ADDR=:8082 \
	-e "HUB_PODS_PUBLIC_URL=$HUB_PODS_PUBLIC_URL" \
	-e HUB_AGENT_CA_FILE=/etc/gpucloud/ca.pem \
	-e "HUB_AGENT_IMAGE=$AGENT_IMAGE" \
	-e "HUB_MOCK_IMAGE=$MOCKLLM_IMAGE" \
	-e "HUB_POD_TOOLS_IMAGE=$PODTOOLS_IMAGE" \
	-e HUB_ENABLE_MOCK_RUNTIME=true \
	-e "HUB_TRUSTED_PROXIES=$trusted" \
	--cap-drop ALL \
	"$HUB_IMAGE" >/dev/null
docker cp "$ca_dir" "$HUB_CONTAINER:/etc/gpucloud"
docker start "$HUB_CONTAINER" >/dev/null

# 5. Portal (static files).
docker run -d --name "$PORTAL_CONTAINER" --network "$DOCKER_NETWORK" \
	--cap-drop ALL --cap-add NET_BIND_SERVICE \
	"$PORTAL_IMAGE" >/dev/null

# 6. Wait until both answer through the gateway.
wait_until 60 "hub /readyz through the gateway" hcurl -f "$HUB_PUBLIC_URL/readyz" ||
	{ docker logs --tail 50 "$HUB_CONTAINER" >&2; exit 1; }
wait_until 30 "the portal through the gateway" hcurl -f -o /dev/null "$HUB_PUBLIC_URL/" ||
	{ docker logs --tail 50 "$PORTAL_CONTAINER" >&2; exit 1; }
ok "hub and portal are up behind the gateway"
if [[ "$DEV_LITELLM" == 1 ]]; then
	litellm_healthy() { [[ "$(docker inspect -f '{{.State.Health.Status}}' "$LITELLM_CONTAINER")" == healthy ]]; }
	wait_until 240 "LiteLLM to be healthy" litellm_healthy ||
		{ docker logs --tail 50 "$LITELLM_CONTAINER" >&2; exit 1; }
	ok "LiteLLM add-on healthy (token metering on; DEV_LITELLM=0 turns it off)"
fi

# Settings for hubctl, kubectl and the e2e scripts: source .dev/env.
cat >"$DEV_DIR/env" <<EOF
# Generated by scripts/dev-up.sh. Use: source .dev/env
export HUB_URL=$HUB_PUBLIC_URL
export HUB_CA_FILE=$CA_FILE
export KIND_KUBECONFIG=$KUBECONFIG_FILE
EOF

cat <<EOF

Dev environment is up in $((SECONDS - SCRIPT_START))s.
  Portal:   $HUB_PUBLIC_URL   (user admin, password in .dev/admin-password)
            The browser warns about the dev CA until you run 'make trust-ca' (asks for your password).
  hubctl:   bin/hubctl login --hub $HUB_PUBLIC_URL --ca-file .dev/ca.pem --username admin --password-stdin < .dev/admin-password
  kind:     kubectl --kubeconfig .dev/kind-dev-edge-1.kubeconfig --context $KUBE_CONTEXT get nodes
  metering: $(if [[ "$DEV_LITELLM" == 1 ]]; then echo "LiteLLM add-on on (internal); DEV_LITELLM=0 make dev-up for MVP-1 mode"; else echo "off (DEV_LITELLM=0)"; fi)
  e2e:      make e2e        stop: make dev-down
EOF
