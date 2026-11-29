#!/usr/bin/env bash
# install.sh: install NUS-IT GPU Cloud on one machine with one command
# (docs/install.md): gateway (Caddy, HTTPS), hub and portal with Docker Compose
# (deploy/compose). Writes deploy/compose/.env, starts the stack with up.sh,
# waits until the hub is ready and prints what to do next.
#
# Safe to re-run: settings you don't pass again are kept from .env, the admin
# password (.env.hub) is never regenerated and the hub's data is kept.
# Run with --help for the options. Works with bash 3.2 (macOS) and later.
set -euo pipefail
umask 077

DEPLOY_DIR=$(cd "$(dirname "$0")" && pwd)
PLATFORM_DIR=$(dirname "$DEPLOY_DIR")
COMPOSE_DIR=$DEPLOY_DIR/compose
ENV_FILE=$COMPOSE_DIR/.env
VERSIONS_FILE=$PLATFORM_DIR/versions.env
IMAGE_REPO=ghcr.io/jxdn
LOCAL_TAG=local

usage() {
	cat <<'EOF'
Usage: deploy/install.sh [options]

Installs (or updates) NUS-IT GPU Cloud on this machine with Docker Compose.
Without options it asks for the host name (default: <this machine's IP>.sslip.io)
and uses its own certificate authority (--tls internal).

Options:
  --host NAME          name in the hub URL: a DNS name, <a-b-c-d>.sslip.io or the bare IP
  --tls MODE           internal (default): the gateway's own CA, for private networks
                       acme: Let's Encrypt, needs public ports 80 and 443 and a public name
                       files: your certificate (--cert, --key, optional --ca)
  --cert FILE          certificate chain for --tls files (copied to deploy/compose/certs/)
  --key FILE           its private key
  --ca FILE            CA chain that clients need to trust it (files mode, private CA)
  --https-port N       HTTPS port (default 443)
  --http-port N|off    plain HTTP port that redirects to HTTPS (default: 80 for acme, off otherwise)
  --extra-names "A B"  more names (or IPs) on the certificate
  --agent-url URL      what cluster agents dial, if not the hub URL
  --mock / --no-mock   offer the "mock" runtime (a tiny fake model server, for testing)
  --no-litellm         turn off the token metering add-on (LiteLLM + Postgres, on by default);
                       --litellm turns it on again. Its data is kept either way
  --kind CLUSTER       also connect a kind cluster that runs on this Docker host
                       (gateway joins Docker network "kind"; with --local-images the
                       agent images are loaded into it); --no-kind forgets it
  --local-images       build the images from the sibling checkouts (../gpucloud-hub,
                       ../gpucloud-agent, ../gpucloud-portal, ../gpucloud-cli) instead of
                       pulling released ones; also builds bin/hubctl when Go is installed
  --build-ref REF      with --local-images: build that git ref (e.g. HEAD) of each repo
                       instead of the working tree
  --workspace DIR      folder with the sibling checkouts (default: the folder above this repo)
  --project NAME       Docker Compose project name (default gpucloud)
  --subnet CIDR        Docker network for the stack (default: 172.30.250.0/24, or a free one)
  --dry-run            show the settings and the .env it would write, change nothing
  -y, --yes            don't ask: take the defaults and the values from .env
  -h, --help           this help

Examples:
  deploy/install.sh
  deploy/install.sh --host 10-0-0-5.sslip.io --yes
  deploy/install.sh --host gpu.example.org --tls acme --yes
  deploy/install.sh --local-images --host gpucloud.localhost --https-port 9443 --mock --yes
EOF
}

if [[ -t 1 ]]; then
	B=$'\033[1m' G=$'\033[32m' Y=$'\033[33m' R=$'\033[31m' O=$'\033[0m'
else
	B='' G='' Y='' R='' O=''
fi
step() { printf '%s==>%s %s\n' "$B" "$O" "$*"; }
ok() { printf '  %s✔%s %s\n' "$G" "$O" "$*"; }
warn() { printf '  %s!%s %s\n' "$Y" "$O" "$*" >&2; }
die() {
	printf '%serror:%s %s\n' "$R" "$O" "$*" >&2
	exit 1
}

# --- Options ------------------------------------------------------------------
opt_host='' opt_tls='' opt_cert='' opt_key='' opt_ca='' opt_https_port='' opt_http_port=''
opt_extra_names='' opt_extra_set=0 opt_agent_url='' opt_agent_set=0 opt_mock='' opt_kind='' opt_litellm=''
opt_local=0 opt_build_ref='' opt_workspace='' opt_project='' opt_subnet='' opt_dry=0 opt_yes=0

while (($#)); do
	if [[ "$1" == --*=* ]]; then
		set -- "${1%%=*}" "${1#*=}" "${@:2}"
	fi
	case "$1" in
	--host | --tls | --cert | --key | --ca | --https-port | --http-port | --extra-names | --agent-url | \
		--kind | --build-ref | --workspace | --project | --subnet)
		(($# >= 2)) || die "$1 needs a value"
		case "$1" in
		--host) opt_host=$2 ;;
		--tls) opt_tls=$2 ;;
		--cert) opt_cert=$2 ;;
		--key) opt_key=$2 ;;
		--ca) opt_ca=$2 ;;
		--https-port) opt_https_port=$2 ;;
		--http-port) opt_http_port=$2 ;;
		--extra-names) opt_extra_names=$2 opt_extra_set=1 ;;
		--agent-url) opt_agent_url=$2 opt_agent_set=1 ;;
		--kind) opt_kind=$2 ;;
		--build-ref) opt_build_ref=$2 ;;
		--workspace) opt_workspace=$2 ;;
		--project) opt_project=$2 ;;
		--subnet) opt_subnet=$2 ;;
		esac
		shift 2
		;;
	--mock) opt_mock=true && shift ;;
	--no-mock) opt_mock=false && shift ;;
	--no-kind) opt_kind=- && shift ;;
	--litellm) opt_litellm=1 && shift ;;
	--no-litellm) opt_litellm=0 && shift ;;
	--local-images) opt_local=1 && shift ;;
	--dry-run) opt_dry=1 && shift ;;
	-y | --yes) opt_yes=1 && shift ;;
	-h | --help) usage && exit 0 ;;
	*) die "unknown option $1 (see --help)" ;;
	esac
done
[[ -z "$opt_build_ref" || $opt_local == 1 ]] || die "--build-ref needs --local-images"

interactive=0
[[ -t 0 && $opt_yes == 0 && $opt_dry == 0 ]] && interactive=1

ask() { # ask <prompt> <default>: the answer, or the default
	local answer
	read -r -p "$1 [$2]: " answer
	printf '%s' "${answer:-$2}"
}

# env_old <key>: its value in the existing .env (quotes removed), or empty.
env_old() {
	[[ -f "$ENV_FILE" ]] || return 0
	sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1 | sed -e 's/^"//' -e 's/"$//'
}

versions_get() { # versions_get <key>: from versions.env
	sed -n "s/^$1=//p" "$VERSIONS_FILE" | tail -n 1
}

valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && (($1 >= 1 && $1 <= 65535)); }
is_ipv4() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; }

# detect_ip: this machine's main IPv4 address (the one with the default route).
detect_ip() {
	local ip='' iface
	if command -v ip >/dev/null 2>&1; then
		ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit }}')
	fi
	if [[ -z "$ip" ]] && command -v route >/dev/null 2>&1 && command -v ipconfig >/dev/null 2>&1; then
		iface=$(route -n get default 2>/dev/null | awk '/interface:/ { print $2 }')
		[[ -z "$iface" ]] || ip=$(ipconfig getifaddr "$iface" 2>/dev/null || true)
	fi
	if [[ -z "$ip" ]]; then
		ip=$(hostname -I 2>/dev/null | awk '{ print $1 }' || true)
	fi
	printf '%s' "$ip"
}

# gateway_container: the running gateway of this project, if any.
gateway_container() {
	docker ps -q --filter "label=com.docker.compose.project=$project" \
		--filter "label=com.docker.compose.service=gateway" 2>/dev/null | head -n 1
}

port_busy() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

# pick_subnet: the subnet this project's network already has, else the first
# free 172.30.x.0/24 (exact matches only).
pick_subnet() {
	local s used i
	s=$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' "${project}_default" 2>/dev/null || true)
	if [[ -n "$s" ]]; then
		printf '%s' "$s"
		return
	fi
	used=" $(docker network ls -q | xargs docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>/dev/null | tr '\n' ' ') "
	for i in 250 251 252 253 254 249 248 247; do
		s=172.30.$i.0/24
		[[ "$used" == *" $s "* ]] || {
			printf '%s' "$s"
			return
		}
	done
	die "no free 172.30.x.0/24 subnet for the stack: pass --subnet"
}

# --- 1. Prerequisites -----------------------------------------------------------
step "Checking prerequisites"
for t in docker openssl curl; do
	command -v "$t" >/dev/null 2>&1 || die "$t is not installed"
done
docker info >/dev/null 2>&1 ||
	die "Docker is not running, or this user may not use it (add the user to the docker group, then log in again)"
compose_version=$(docker compose version --short 2>/dev/null) ||
	die "Docker Compose v2 is missing (the 'docker compose' plugin, e.g. package docker-compose-plugin)"
compose_major=${compose_version#v}
compose_major=${compose_major%%.*}
if ! [[ "$compose_major" =~ ^[0-9]+$ ]] || ((compose_major < 2)); then
	die "Docker Compose $compose_version is too old: v2 or later is needed"
fi
[[ -f "$VERSIONS_FILE" && -f "$COMPOSE_DIR/compose.yaml" ]] || die "run this from a gpucloud-platform checkout (versions.env, deploy/compose)"
if ((opt_local)); then
	for t in git make; do
		command -v "$t" >/dev/null 2>&1 || die "--local-images needs $t"
	done
	docker buildx version >/dev/null 2>&1 || die "--local-images needs docker buildx"
fi
ok "docker $(docker version --format '{{.Server.Version}}' 2>/dev/null), compose $compose_version, openssl, curl"

# --- 2. Settings ------------------------------------------------------------------
fresh=1
[[ -f "$ENV_FILE" ]] && fresh=0

project=${opt_project:-$(env_old COMPOSE_PROJECT_NAME)}
project=${project:-gpucloud}
[[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "--project: lowercase letters, digits, - and _ only"

host=${opt_host:-$(env_old GATEWAY_HOST)}
if [[ -z "$host" ]]; then
	ip=$(detect_ip)
	proposed=''
	[[ -z "$ip" ]] || proposed="${ip//./-}.sslip.io"
	if ((interactive)); then
		[[ -n "$ip" ]] && echo "  This machine's IP looks like $ip. <a-b-c-d>.sslip.io names resolve to the IP in them."
		host=$(ask "  Host name for the hub URL (DNS name, sslip.io name or IP)" "${proposed:-}")
	else
		host=$proposed
	fi
	[[ -n "$host" ]] || die "could not detect this machine's IP: pass --host"
fi
host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
[[ "$host" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die "--host '$host': a DNS name or an IPv4 address, without https:// or a port"

tls=${opt_tls:-$(env_old GATEWAY_TLS)}
if [[ -z "$tls" ]]; then
	tls=internal
	((interactive)) && tls=$(ask "  TLS: internal (own CA, private network), acme (Let's Encrypt, public) or files" internal)
fi
case "$tls" in
internal | acme | files) ;;
*) die "--tls must be internal, acme or files" ;;
esac

https_port=${opt_https_port:-$(env_old GATEWAY_HTTPS_PORT)}
https_port=${https_port:-443}
valid_port "$https_port" || die "--https-port: a port number"

# Plain HTTP: on when asked, or when .env had it, or for acme.
if [[ -n "$opt_http_port" ]]; then
	http_port=$opt_http_port
	[[ "$http_port" == off ]] && http_port=''
elif ((fresh)); then
	http_port=''
else
	http_port=''
	if [[ ":$(env_old COMPOSE_FILE):" == *":compose.http.yaml:"* ]]; then
		http_port=$(env_old GATEWAY_HTTP_PORT)
		http_port=${http_port:-80}
	fi
fi
if [[ "$tls" == acme ]]; then
	[[ -z "$http_port" || "$http_port" == 80 ]] || die "--tls acme needs --http-port 80 (Let's Encrypt checks port 80)"
	http_port=80
	if is_ipv4 "$host" || [[ "$host" == *.localhost || "$host" == localhost ]]; then
		die "--tls acme needs a public DNS name (or <a-b-c-d>.sslip.io of a public IP), not $host"
	fi
fi
[[ -z "$http_port" ]] || valid_port "$http_port" || die "--http-port: a port number or off"
[[ "$http_port" != "$https_port" ]] || die "--http-port and --https-port must differ"

if ((opt_extra_set)); then extra_names=$opt_extra_names; else extra_names=$(env_old GATEWAY_EXTRA_NAMES); fi
[[ -z "$extra_names" || "$extra_names" =~ ^[A-Za-z0-9.\ -]+$ ]] || die "--extra-names: names and IPs separated by spaces"

if ((opt_agent_set)); then agent_url=$opt_agent_url; else agent_url=$(env_old HUB_AGENT_URL); fi
[[ -z "$agent_url" || "$agent_url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "--agent-url: https://<host>[:port]"

mock=${opt_mock:-$(env_old HUB_ENABLE_MOCK_RUNTIME)}
mock=${mock:-false}

kind_cluster=${opt_kind:-$(env_old KIND_CLUSTER)}
[[ "$kind_cluster" != - ]] || kind_cluster=''

# Add-ons are compose profiles (ADR 0004). LiteLLM (token metering, spec 12)
# is on for new installs; other profiles in .env are kept.
old_profiles=$(env_old COMPOSE_PROFILES)
litellm=$opt_litellm
if [[ -z "$litellm" ]]; then
	litellm=1
	((fresh)) || [[ ",$old_profiles," == *",litellm,"* ]] || litellm=0
fi
profiles=$(printf '%s' "$old_profiles" | tr ',' '\n' | grep -vx -e litellm -e '' | paste -sd, - || true)
((litellm)) && profiles=${profiles:+$profiles,}litellm

subnet=${opt_subnet:-$(env_old COMPOSE_SUBNET)}
[[ -n "$subnet" ]] || subnet=$(pick_subnet)
[[ "$subnet" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] || die "--subnet: a CIDR such as 172.30.250.0/24"

public_url="https://$host"
[[ "$https_port" == 443 ]] || public_url="https://$host:$https_port"

# Images: --local-images builds them; a previous local install keeps its
# images; otherwise the release in versions.env.
images=release
if ((opt_local)) || [[ "$(env_old HUB_VERSION)" == "$LOCAL_TAG" ]]; then
	images=local
fi
if [[ $images == local ]]; then
	hub_v=$LOCAL_TAG agent_v=$LOCAL_TAG mockllm_v=$LOCAL_TAG portal_v=$LOCAL_TAG
else
	hub_v=$(versions_get HUB_VERSION) agent_v=$(versions_get AGENT_VERSION)
	mockllm_v=$(versions_get MOCKLLM_VERSION) portal_v=$(versions_get PORTAL_VERSION)
	for v in "$hub_v" "$agent_v" "$mockllm_v" "$portal_v"; do
		[[ -n "$v" && "$v" != dev ]] || die "versions.env has no released versions yet (\"dev\"), so there are no images to pull.
  Build them from the source checkouts instead: deploy/install.sh --local-images (docs/install.md)."
	done
fi

# Certificates (files mode).
ca_needed=0
case "$tls" in
internal) ca_needed=1 ;;
files)
	[[ -z "$opt_cert" || -n "$opt_key" ]] || die "--cert needs --key"
	[[ -n "$opt_cert" || -s "$COMPOSE_DIR/certs/cert.pem" ]] ||
		die "--tls files needs --cert and --key (or deploy/compose/certs/cert.pem and key.pem)"
	[[ -z "$opt_cert" ]] || {
		[[ -s "$opt_cert" && -s "$opt_key" ]] || die "--cert or --key: file not found"
		openssl x509 -in "$opt_cert" -noout 2>/dev/null || die "--cert $opt_cert is not a PEM certificate"
	}
	[[ -z "$opt_ca" ]] || [[ -s "$opt_ca" ]] || die "--ca $opt_ca: file not found"
	if [[ -n "$opt_ca" || -s "$COMPOSE_DIR/ca/ca.pem" ]]; then ca_needed=1; fi
	;;
esac
ca_file_env=''
((ca_needed)) && ca_file_env=/etc/gpucloud/ca.pem

compose_file=compose.yaml
[[ -z "$http_port" ]] || compose_file="$compose_file:compose.http.yaml"

render_env() {
	echo "# Written by deploy/install.sh; re-run it to change these. Keys it doesn't manage"
	echo "# are kept at the end. .env.example explains each one."
	echo "COMPOSE_PROJECT_NAME=$project"
	echo "COMPOSE_FILE=$compose_file"
	[[ -z "$profiles" ]] || echo "COMPOSE_PROFILES=$profiles"
	echo "HUB_VERSION=$hub_v"
	echo "AGENT_VERSION=$agent_v"
	echo "MOCKLLM_VERSION=$mockllm_v"
	echo "PORTAL_VERSION=$portal_v"
	echo "GATEWAY_HOST=$host"
	echo "GATEWAY_TLS=$tls"
	echo "GATEWAY_EXTRA_NAMES=\"$extra_names\""
	echo "GATEWAY_HTTPS_PORT=$https_port"
	[[ -z "$http_port" ]] || echo "GATEWAY_HTTP_PORT=$http_port"
	[[ "$https_port" == 443 ]] || echo "HUB_PUBLIC_URL=$public_url"
	[[ -z "$agent_url" ]] || echo "HUB_AGENT_URL=$agent_url"
	echo "HUB_AGENT_CA_FILE=$ca_file_env"
	echo "HUB_ENABLE_MOCK_RUNTIME=$mock"
	echo "COMPOSE_SUBNET=$subnet"
	[[ -z "$kind_cluster" ]] || echo "KIND_CLUSTER=$kind_cluster"
	((litellm)) && echo "HUB_LITELLM_URL=http://litellm:4000"
	if [[ -f "$ENV_FILE" ]]; then
		grep -vE '^(#|$|(COMPOSE_PROJECT_NAME|COMPOSE_FILE|HUB_VERSION|AGENT_VERSION|MOCKLLM_VERSION|PORTAL_VERSION|GATEWAY_HOST|GATEWAY_TLS|GATEWAY_EXTRA_NAMES|GATEWAY_HTTPS_PORT|GATEWAY_HTTP_PORT|HUB_PUBLIC_URL|HUB_AGENT_URL|HUB_AGENT_CA_FILE|HUB_ENABLE_MOCK_RUNTIME|COMPOSE_SUBNET|KIND_CLUSTER|COMPOSE_PROFILES|HUB_LITELLM_URL)=)' "$ENV_FILE" || true
	fi
}

echo
echo "  Hub URL       $public_url"
case "$tls" in
internal) tls_note="internal (the gateway's own CA)" ;;
acme) tls_note="acme (Let's Encrypt)" ;;
*) tls_note="files (your certificate$( ((ca_needed)) && echo ", private CA"))" ;;
esac
if [[ $images == local ]]; then
	images_note="built locally: $IMAGE_REPO/gpucloud-*:$LOCAL_TAG"
else
	images_note="release: hub $hub_v, agent $agent_v, mockllm $mockllm_v, portal $portal_v"
fi
echo "  TLS           $tls_note"
echo "  HTTP port     ${http_port:-off}"
echo "  Images        $images_note"
echo "  Mock runtime  $mock"
echo "  Metering      $( ((litellm)) && echo "on (LiteLLM add-on, internal only)" || echo off)"
[[ -z "$kind_cluster" ]] || echo "  kind cluster  $kind_cluster (gateway on Docker network kind as $host)"
echo "  Compose       project $project, network $subnet, settings in $ENV_FILE"
((fresh)) || echo "  (re-run: the admin password and the hub's data are kept)"
echo

if ((opt_dry)); then
	echo "--dry-run: the .env it would write:"
	render_env | sed 's/^/    /'
	exit 0
fi
if ((interactive)); then
	answer=$(ask "  Continue?" Y)
	[[ "$answer" =~ ^[Yy] ]] || die "stopped, nothing changed"
fi

old_host=$(env_old GATEWAY_HOST)
old_port=$(env_old GATEWAY_HTTPS_PORT)
if ((!fresh)) && [[ -n "$old_host" && ("$old_host" != "$host" || "${old_port:-443}" != "$https_port") ]]; then
	warn "the hub URL changes: clusters connected before keep dialing the old one; re-run their install command"
fi

# Ports must be free, unless this project's gateway already has them.
if [[ -z "$(gateway_container)" ]]; then
	for p in "$https_port" ${http_port:+"$http_port"}; do
		port_busy "$p" && die "port $p is already in use on this machine: stop what uses it, or pick another with --https-port / --http-port${http_port:+ (or --http-port off)}"
	done
fi
if [[ -n "$kind_cluster" ]]; then
	docker network inspect kind >/dev/null 2>&1 || die "Docker network kind not found for kind cluster $kind_cluster (create it first, or --no-kind)"
fi

# --- 3. Write .env -----------------------------------------------------------------
step "Writing $ENV_FILE"
mkdir -p "$COMPOSE_DIR/ca" "$COMPOSE_DIR/certs"
chmod 0755 "$COMPOSE_DIR/ca"
if [[ "$tls" == files && -n "$opt_cert" ]]; then
	cp "$opt_cert" "$COMPOSE_DIR/certs/cert.pem"
	cp "$opt_key" "$COMPOSE_DIR/certs/key.pem"
	chmod 0644 "$COMPOSE_DIR/certs/cert.pem"
	chmod 0600 "$COMPOSE_DIR/certs/key.pem"
	ok "certificate and key copied to $COMPOSE_DIR/certs/"
fi
if [[ "$tls" == files && -n "$opt_ca" ]]; then
	cp "$opt_ca" "$COMPOSE_DIR/ca/ca.pem"
	chmod 0644 "$COMPOSE_DIR/ca/ca.pem"
fi
tmp=$(mktemp "$COMPOSE_DIR/.env.XXXXXX")
render_env >"$tmp"
chmod 0600 "$tmp"
if [[ -f "$ENV_FILE" ]] && ! cmp -s "$tmp" "$ENV_FILE"; then
	cp -p "$ENV_FILE" "$ENV_FILE.backup"
	ok "previous settings saved in $ENV_FILE.backup"
fi
mv "$tmp" "$ENV_FILE"
ok "settings written (mode 0600)"

# --- 4. Images -----------------------------------------------------------------------
if [[ $images == local ]]; then
	workspace=${opt_workspace:-$(dirname "$PLATFORM_DIR")}
	logs=$COMPOSE_DIR/build-logs
	img_hub=$IMAGE_REPO/gpucloud-hub:$LOCAL_TAG img_agent=$IMAGE_REPO/gpucloud-agent:$LOCAL_TAG
	img_mock=$IMAGE_REPO/gpucloud-mockllm:$LOCAL_TAG img_portal=$IMAGE_REPO/gpucloud-portal:$LOCAL_TAG
	if ((opt_local)); then
		for r in gpucloud-hub gpucloud-agent gpucloud-portal; do
			[[ -d "$workspace/$r/.git" ]] || die "$workspace/$r not found: clone the repos next to gpucloud-platform (make workspace), or pass --workspace"
		done
		mkdir -p "$logs"
		build_at_ref() { # build_at_ref <repo> <dockerfile> <image>
			local dir=$workspace/$1 version commit
			version=$(git -C "$dir" describe --tags --always "$opt_build_ref")
			commit=$(git -C "$dir" rev-parse --short "$opt_build_ref")
			git -C "$dir" archive --format=tar "$opt_build_ref" |
				docker buildx build --load --build-arg "VERSION=$version" --build-arg "COMMIT=$commit" \
					-t "$3" -f "$2" - >"$logs/${1#gpucloud-}-${2##*.}.log" 2>&1 ||
				die "building $3 from $1@$opt_build_ref failed, see $logs/"
		}
		if [[ -n "$opt_build_ref" ]]; then
			step "Building the images from $opt_build_ref of $workspace/gpucloud-* (a few minutes the first time)"
			build_at_ref gpucloud-hub Dockerfile "$img_hub"
			build_at_ref gpucloud-agent Dockerfile.agent "$img_agent"
			build_at_ref gpucloud-agent Dockerfile.mockllm "$img_mock"
			build_at_ref gpucloud-portal Dockerfile "$img_portal"
		else
			step "Building the images from $workspace/gpucloud-* (a few minutes the first time)"
			make -s -C "$workspace/gpucloud-hub" image-load HUB_IMAGE="$img_hub" >"$logs/hub.log" 2>&1 ||
				die "hub image build failed, see $logs/hub.log"
			make -s -C "$workspace/gpucloud-agent" image-load AGENT_IMAGE="$img_agent" MOCKLLM_IMAGE="$img_mock" >"$logs/agent.log" 2>&1 ||
				die "agent image build failed, see $logs/agent.log"
			make -s -C "$workspace/gpucloud-portal" image-load PORTAL_IMAGE="$img_portal" >"$logs/portal.log" 2>&1 ||
				die "portal image build failed, see $logs/portal.log"
		fi
		ok "built $IMAGE_REPO/gpucloud-{hub,agent,mockllm,portal}:$LOCAL_TAG"
		if [[ -d "$workspace/gpucloud-cli/.git" ]] && command -v go >/dev/null 2>&1; then
			mkdir -p "$PLATFORM_DIR/bin"
			src=$workspace/gpucloud-cli
			if [[ -n "$opt_build_ref" ]]; then
				src=$(mktemp -d)
				git -C "$workspace/gpucloud-cli" archive --format=tar "$opt_build_ref" | tar -x -C "$src"
			fi
			(cd "$src" && GOWORK=off CGO_ENABLED=0 go build -trimpath -o "$PLATFORM_DIR/bin/hubctl" ./cmd/hubctl) >"$logs/hubctl.log" 2>&1 ||
				die "hubctl build failed, see $logs/hubctl.log"
			[[ -z "$opt_build_ref" ]] || rm -rf "$src"
			ok "built $PLATFORM_DIR/bin/hubctl"
		else
			warn "hubctl not built (needs Go and $workspace/gpucloud-cli); see docs/install.md#5-install-hubctl"
		fi
	else
		for img in "$img_hub" "$img_agent" "$img_mock" "$img_portal"; do
			docker image inspect "$img" >/dev/null 2>&1 || die "image $img is missing: re-run with --local-images"
		done
		ok "using the local images built earlier (--local-images rebuilds them)"
	fi
	if [[ -n "$kind_cluster" ]]; then
		command -v kind >/dev/null 2>&1 || die "loading the local images into kind needs the kind CLI"
		kind get clusters 2>/dev/null | grep -qx "$kind_cluster" || die "no kind cluster named $kind_cluster (deleted? --no-kind forgets it)"
		kind load docker-image --name "$kind_cluster" "$img_agent" "$img_mock" >/dev/null 2>&1 ||
			die "kind load docker-image into $kind_cluster failed"
		ok "loaded the agent and mockllm images into kind cluster $kind_cluster"
	fi
	third_party=gateway
	((litellm)) && third_party="$third_party litellm litellm-db"
	step "Pulling the third-party images ($third_party)"
	# shellcheck disable=SC2086 # a list of service names
	(cd "$COMPOSE_DIR" && docker compose pull --quiet $third_party) ||
		die "pulling the images failed: check that this machine can reach Docker Hub and ghcr.io"
	ok "images ready"
else
	step "Pulling the images"
	(cd "$COMPOSE_DIR" && docker compose pull --quiet) ||
		die "pulling the images failed: check the versions in versions.env and that this machine can reach ghcr.io"
	ok "images ready"
fi

# --- 5. Start --------------------------------------------------------------------------
step "Starting gateway, hub and portal$( ((litellm)) && echo ", LiteLLM and its database")"
"$COMPOSE_DIR/up.sh" | sed 's/^/  /'
if ((!litellm)); then
	# Turned off: stop its containers (the database volume stays).
	if [[ -n "$(cd "$COMPOSE_DIR" && docker compose --profile litellm ps -aq litellm litellm-db 2>/dev/null)" ]]; then
		(cd "$COMPOSE_DIR" && docker compose --profile litellm rm -sf litellm litellm-db >/dev/null 2>&1)
		ok "LiteLLM add-on stopped (its data in volume ${project}_litellm-db-data is kept)"
	fi
fi

ca_pem=$COMPOSE_DIR/ca/ca.pem
curl_ca=()
((ca_needed)) && curl_ca=(--cacert "$ca_pem")
step "Waiting for the hub"
ready=0
for _ in $(seq 1 60); do
	if curl -fsS --max-time 5 ${curl_ca[@]+"${curl_ca[@]}"} --resolve "$host:$https_port:127.0.0.1" \
		"$public_url/readyz" >/dev/null 2>&1; then
		ready=1
		break
	fi
	sleep 3
done
if ((!ready)); then
	(cd "$COMPOSE_DIR" && docker compose ps && docker compose logs --tail 20 hub gateway) >&2 || true
	die "the hub did not answer on $public_url/readyz within 3 minutes (logs above; docs/install.md#troubleshooting)"
fi
ok "hub ready at $public_url"
if ((litellm)); then
	step "Waiting for the LiteLLM add-on (its first start sets up the database, about a minute)"
	health=''
	for _ in $(seq 1 80); do
		cid=$(cd "$COMPOSE_DIR" && docker compose ps -q litellm 2>/dev/null)
		health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$cid" 2>/dev/null || true)
		[[ "$health" == healthy ]] && break
		sleep 3
	done
	if [[ "$health" == healthy ]]; then
		ok "LiteLLM ready (token metering on)"
	else
		(cd "$COMPOSE_DIR" && docker compose ps litellm litellm-db && docker compose logs --tail 20 litellm) >&2 || true
		warn "LiteLLM is not healthy yet (status: ${health:-none}): metered model calls answer 503 until it is"
		warn "(docker compose logs litellm in $COMPOSE_DIR; docs/install.md#token-metering-litellm-add-on)"
	fi
fi
if ! curl -fsS --max-time 5 ${curl_ca[@]+"${curl_ca[@]}"} "$public_url/readyz" >/dev/null 2>&1; then
	warn "this machine can't reach $public_url by its name. Check that $host resolves here"
	warn "(some networks block sslip.io: use --host <ip>) and that port $https_port is open."
fi

# --- 6. Next steps --------------------------------------------------------------------
fingerprint=''
if ((ca_needed)) && [[ -s "$ca_pem" ]]; then
	fingerprint=$(openssl x509 -in "$ca_pem" -noout -fingerprint -sha256 | cut -d= -f2)
fi
hubctl_cmd=hubctl
[[ -x "$PLATFORM_DIR/bin/hubctl" ]] && hubctl_cmd=$PLATFORM_DIR/bin/hubctl
ca_flag=''
((ca_needed)) && ca_flag=" --ca-file $ca_pem"

cat <<EOF

${B}NUS-IT GPU Cloud is running.${O}

  Portal     $public_url
  Sign in    user admin. The password is HUB_BOOTSTRAP_ADMIN_PASSWORD in
             $COMPOSE_DIR/.env.hub
             (show it: sed -n 's/^HUB_BOOTSTRAP_ADMIN_PASSWORD=//p' $COMPOSE_DIR/.env.hub)
EOF
if [[ -n "$fingerprint" ]]; then
	cat <<EOF
  CA         $ca_pem
             SHA-256 $fingerprint
             Browsers warn until you trust it: docs/install.md#4-trust-the-ca
EOF
fi
cat <<EOF
  hubctl     $hubctl_cmd login --hub $public_url$ca_flag --username admin

  Next steps (docs/install.md):
    1. Sign in to the portal and change the password (or: hubctl user passwd).
    2. Add a cluster: portal > Clusters > Add cluster, or: hubctl cluster add <name>.
       Run the install command it shows with kubectl pointed at that cluster.
    3. Deploy a model and call its OpenAI-compatible URL (docs/install.md#7-deploy-a-first-model).

  Token metering: $( ((litellm)) && echo "on, LiteLLM add-on (usage in the portal and hubctl usage)" || echo "off (--litellm turns it on)")
  Change settings or update: run deploy/install.sh again. Settings: $ENV_FILE
EOF
