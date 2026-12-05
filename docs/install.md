# Installing NUS-IT GPU Cloud

This guide installs the hub (gateway, hub and portal) on one machine with one command, connects a Kubernetes cluster
and deploys a first model. To try everything on a laptop without installing, use `make demo` instead (see the
[README](../README.md#quickstart)).

To run the hub **inside a Kubernetes cluster** instead (for example the GPU cluster itself), see
[install-kubernetes.md](install-kubernetes.md).

> **Pre-alpha.** Fine for a trial on a private network. Don't expose it to the internet with real users or data yet.

1. [Requirements](#1-requirements)
2. [Install with one command](#2-install-with-one-command)
3. [Sign in to the portal](#3-sign-in-to-the-portal)
4. [Trust the CA](#4-trust-the-ca)
5. [Install hubctl](#5-install-hubctl)
6. [Connect a cluster](#6-connect-a-cluster)
7. [Deploy a first model](#7-deploy-a-first-model)
8. [Upgrade](#8-upgrade)
9. [Back up and restore](#9-back-up-and-restore)
10. [Uninstall](#10-uninstall)

[Token metering (LiteLLM add-on)](#token-metering-litellm-add-on) · [Troubleshooting](#troubleshooting) ·
[Installer options](#installer-options) · [What the installer writes](#what-the-installer-writes)

## 1. Requirements

**The hub machine** (a VM is best; a Mac or Linux laptop works for a trial):

- Linux (Ubuntu 22.04/24.04, Debian 12, RHEL 9 or similar) or macOS, with 2 CPUs, 4 GiB of memory and 20 GB of disk.
  Models run on your clusters, not here. The token metering add-on (on by default) uses about 700 MB of that memory
  and 1.5 GB of disk for its images.
- Docker Engine with the Compose v2 plugin (`docker compose version` works), plus `git`, `openssl` and `curl`.
  On a VM, add your user to the `docker` group (then log in again) or run the installer with `sudo`.
- Users and cluster nodes reach this machine on TCP 443 (or the port you pick). Clusters only need **outbound** HTTPS to
  the hub; nothing has to reach the clusters.
- Users also reach TCP **8444** (`GATEWAY_PODS_PORT`): the pods origin for browser links to GPU pods (`https://<host>:8444/p/...`), with the same certificate as 443. Open it wherever 443 is open; cluster nodes don't need it. Apps that hard-code absolute `/...` paths and have no base-path setting don't work through these links yet; use `hubctl pod port-forward` for them.
- SSH into GPU pods (`hubctl pod ssh`, VS Code Remote-SSH) needs no extra port: it runs through the hub's port-forward. Set `HUB_POD_TOOLS_IMAGE` in `.env` to the `gpucloud-podtools` image (pinned by digest); cluster nodes must be able to pull it. Setting or changing it restarts running pods once.
- For Let's Encrypt certificates (`--tls acme`): a public DNS name for this machine and ports 80 and 443 open to the
  internet.

**Images.** The installer pulls the released images from `ghcr.io/jxdn` (the versions in `versions.env`). To run
unreleased changes, build them on the hub machine with `--local-images`, which also needs the source checkouts (below)
and about 10 GB more disk. Go 1.27 or later is optional: with it, the installer also builds `hubctl`.

**Clusters to connect:** any recent Kubernetes (kubeadm, k3s, kind, EKS, AKS, GKE, ...), and `kubectl` with
cluster-admin rights for the one-time agent install. GPU clusters need the NVIDIA device plugin or the NVIDIA GPU
Operator installed (the hub requests GPUs as `nvidia.com/gpu`).

## 2. Install with one command

Get the source and run the installer:

```bash
mkdir -p ~/gpucloud && cd ~/gpucloud
git clone https://github.com/jxdn/gpucloud-platform.git
make -C gpucloud-platform workspace           # clones the other repos next to it (needed for --local-images)
gpucloud-platform/deploy/install.sh --local-images
```

Once release images exist, `--local-images` and `make workspace` are no longer needed:
`gpucloud-platform/deploy/install.sh` pulls the versions listed in `versions.env`.

The installer:

1. checks for Docker, Compose v2, openssl and curl;
2. asks for the **host name** in the hub URL and proposes `<a-b-c-d>.sslip.io` for this machine's IP;
3. uses the gateway's own certificate authority (`--tls internal`) unless you choose otherwise;
4. writes the settings to `deploy/compose/.env` (mode 0600), with the versions from `versions.env`;
5. builds or pulls the images, starts gateway, hub and portal, plus the token metering add-on
   ([LiteLLM](#token-metering-litellm-add-on), turn it off with `--no-litellm`), and waits until they are ready;
6. prints the portal URL, where the admin password is, the CA file and its SHA-256 fingerprint, and the next steps.

It never prints the admin password. It's safe to run again: settings you don't pass again are kept from `.env`, the
admin password (`.env.hub`) is never regenerated and the hub's data is kept. `--dry-run` shows what it would do.

### Choosing the host name

| Host name | When | Notes |
|---|---|---|
| `10-0-0-5.sslip.io` (the default proposal) | Private network, no DNS record | sslip.io turns the name into the IP inside it. Some company DNS servers block such names: test with `nslookup 10-0-0-5.sslip.io` from a cluster node and a laptop |
| `gpu.example.org` | You have a DNS record | Needed for `--tls acme` |
| `10.0.0.5` | sslip.io is blocked, or the hub is reached through an SSH SOCKS proxy | Works everywhere; nobody needs DNS (spec 11 §2.5) |

On a Mac running Docker with colima, published ports are only reachable on the Mac itself: use
`--host gpucloud.localhost` for a trial there.

### Choosing the TLS mode

| `--tls` | Certificate | Who must trust a CA |
|---|---|---|
| `internal` (default) | The gateway's own CA issues it (Caddy `tls internal`) | Browsers, hubctl and agents. Agents get the CA in their install command; for browsers and hubctl see [4. Trust the CA](#4-trust-the-ca) |
| `acme` | Let's Encrypt, renewed automatically | Nobody. Needs a public name and ports 80 + 443 open |
| `files` | Your organisation's certificate: `--cert fullchain.pem --key key.pem`, plus `--ca chain.pem` if it isn't publicly trusted | As for `internal` when you pass `--ca` |

### Examples

```bash
deploy/install.sh                                              # asks; internal CA
deploy/install.sh --host 10-0-0-5.sslip.io --yes               # no questions
deploy/install.sh --host 10.0.0.5 --https-port 8443 --yes      # another port
deploy/install.sh --host gpu.example.org --tls acme --yes      # Let's Encrypt
deploy/install.sh --tls files --cert fullchain.pem --key key.pem --ca chain.pem --host gpu.corp.example --yes
deploy/install.sh --local-images --build-ref HEAD --yes        # build from the last commit of each repo
```

Port 80 is published only for `--tls acme` (Let's Encrypt needs it) or when you pass `--http-port 80`; it only
redirects to HTTPS. So the installer doesn't clash with something else on port 80.

## 3. Sign in to the portal

Open the URL the installer printed, for example `https://10-0-0-5.sslip.io`, and sign in as **admin**. The password is
in `deploy/compose/.env.hub`; show it with

```bash
sed -n 's/^HUB_BOOTSTRAP_ADMIN_PASSWORD=//p' deploy/compose/.env.hub
```

Then change it: in the portal (your account menu, **Change password**) or with `hubctl user passwd`. The hub reads
`.env.hub` only when it first starts, so after you change the password the file no longer works; keep the file anyway
(Compose expects it).

Create accounts for other people under **Users** (or `hubctl user create <name> --role viewer|operator|admin`). Each
gets a temporary password that they change at first sign-in.

## 4. Trust the CA

Only for `--tls internal`, or `--tls files` with a private CA. Until you trust the CA, browsers warn about the
certificate and hubctl and curl need `--ca-file` / `--cacert`.

**Get the CA file.** On the hub machine it is `deploy/compose/ca/ca.pem`. Copy it to your computer (for example
`scp hub-vm:gpucloud/gpucloud-platform/deploy/compose/ca/ca.pem gpucloud-ca.pem`), or download it with the portal's
**Download CA** button (in **Add cluster**). Then check that its fingerprint matches the one the installer printed (also
shown in **Add cluster**):

```bash
openssl x509 -in gpucloud-ca.pem -noout -fingerprint -sha256
```

**macOS** (Safari, Chrome, Edge): add it to your login keychain. macOS asks for your password.

```bash
security add-trusted-cert -r trustRoot -k ~/Library/Keychains/login.keychain-db gpucloud-ca.pem
```

To remove it later, delete "Caddy Local Authority" in Keychain Access.

**Linux**, system-wide (curl, Go programs, most tools):

```bash
# Debian, Ubuntu
sudo cp gpucloud-ca.pem /usr/local/share/ca-certificates/gpucloud-ca.crt && sudo update-ca-certificates
# RHEL, Fedora, Rocky
sudo cp gpucloud-ca.pem /etc/pki/ca-trust/source/anchors/gpucloud-ca.pem && sudo update-ca-trust
```

Chrome and Chromium on Linux use their own store: `certutil -d sql:$HOME/.pki/nssdb -A -t C,, -n gpucloud -i gpucloud-ca.pem`
(from package `libnss3-tools`), or Settings → Privacy and security → Security → Manage certificates → Authorities → Import.

**Windows** (Edge, Chrome), in PowerShell; Windows asks you to confirm:

```powershell
Import-Certificate -FilePath gpucloud-ca.pem -CertStoreLocation Cert:\CurrentUser\Root
```

**Firefox** (every OS) has its own store: Settings → Privacy & Security → Certificates → View Certificates →
Authorities → Import, and tick "Trust this CA to identify websites".

**hubctl** doesn't need the system store: `hubctl login --ca-file gpucloud-ca.pem` saves the path, and the kubeconfigs
it writes embed the CA. For **curl**, pass `--cacert gpucloud-ca.pem`. Never turn certificate checks off: there is no
`--insecure` in hubctl on purpose.

## 5. Install hubctl

hubctl is the command-line client: clusters, models, users, tokens, and kubectl through the hub. Pick one:

- `deploy/install.sh --local-images` already built it, when Go is installed: `gpucloud-platform/bin/hubctl`.
- With Go 1.27 or later: `GOWORK=off go install github.com/jxdn/gpucloud-cli/cmd/hubctl@latest` (it lands in
  `$(go env GOPATH)/bin`).
- From source: `make -C gpucloud-cli build` in the workspace, then use `gpucloud-cli/bin/hubctl`.

Pre-built binaries come with the first release. Put `hubctl` on your `PATH`, then log in once:

```bash
hubctl login --hub https://10-0-0-5.sslip.io --ca-file gpucloud-ca.pem --username admin
hubctl whoami
```

Login saves the hub URL, the CA path and an API token (never the password) in `~/.config/hubctl/config.json`. The
[gpucloud-cli README](https://github.com/jxdn/gpucloud-cli#command-reference) lists every command. If the hub is only
reachable through an SSH SOCKS proxy (`ssh -D 1080 jump-host`), add `--proxy-url socks5://127.0.0.1:1080`.

## 6. Connect a cluster

The cluster runs a small agent that dials **out** to the hub over HTTPS; nothing has to reach the cluster. Check
first that a cluster node can resolve the hub's host name and reach it on its HTTPS port.

**In the portal:** **Clusters → Add cluster**, enter a name. The dialog shows an install command (and, with a private
CA, a **Download CA** button and the fingerprint). **With hubctl:**

```bash
hubctl cluster add edge-1        # prints the install command; the token in it is shown only this once
```

Download the CA next to where you run the command (it is called `gpucloud-ca.pem` there) and run it with `kubectl`
pointed at the cluster:

```bash
curl -fsSL --cacert gpucloud-ca.pem '<install URL>' | kubectl apply -f -
hubctl cluster list              # Pending, then Connected within a minute
```

It creates namespaces `hub-system` (the agent) and `hub-workloads` (your models) and the RBAC that lets the agent act
for hub users: admins get `cluster-admin`, operators `edit` and viewers `view` (the last two only in `hub-workloads`).

**A kind cluster on the hub machine itself** can't reach the hub's published port by name. Run the installer once more
with `--kind <cluster name>`: the gateway joins Docker network `kind` under the hub's host name (remembered in `.env`),
and with `--local-images` the agent images are loaded into the cluster. Then add the cluster as above.

**GPU clusters:** install the [NVIDIA GPU Operator](https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/getting-started.html)
or the NVIDIA device plugin first, otherwise vLLM endpoints stay `Failed: Unschedulable`.

To disconnect a cluster: `hubctl cluster delete edge-1` (or the portal), then remove the agent from it as in
[10. Uninstall](#10-uninstall).

## 7. Deploy a first model

**On CPU with llama.cpp** (any cluster; the first deploy downloads the image and the model, 5 to 15 minutes):

```bash
hubctl runtime list              # runtimes and an example model for each
hubctl inference deploy qwen-small --cluster edge-1 --runtime llamacpp \
  --model Qwen/Qwen2.5-0.5B-Instruct-GGUF:qwen2.5-0.5b-instruct-q4_k_m.gguf --wait
```

**On GPUs with vLLM:** `--runtime vllm --model <Hugging Face model> --gpus 1`.

**Without a real model** (testing only): install with `--mock`, then
`hubctl inference deploy echo --cluster edge-1 --runtime mock --model test --wait`.

Every endpoint gets an OpenAI-compatible URL on the hub. Calls need an API token:

```bash
hubctl token create my-laptop > ~/.gpucloud-token        # the secret is printed once
chmod 600 ~/.gpucloud-token
URL=$(hubctl inference url edge-1/qwen-small)
curl --cacert gpucloud-ca.pem "$URL/chat/completions" \
  -H "Authorization: Bearer $(cat ~/.gpucloud-token)" -H 'Content-Type: application/json' \
  -d '{"model":"qwen-small","messages":[{"role":"user","content":"Hello"}]}'
```

Add `"stream": true` (and `curl -N`) for streaming. OpenAI client libraries work with `base_url=$URL` and the token as
the API key; with a private CA, point them at it (for the Python client: `SSL_CERT_FILE=gpucloud-ca.pem`). Each
endpoint's page in the portal shows the same URL and lets you try a chat. Delete it with `hubctl inference delete edge-1/qwen-small`.

## Token metering (LiteLLM add-on)

The hub counts the input and output tokens of every model call, per user, API token, endpoint and model (spec 12).
The portal's **Usage** page and `hubctl usage` show them. The counting is done by [LiteLLM](https://github.com/BerriAI/litellm)
(MIT licence) and its Postgres database, installed as an **add-on** ([ADR 0004](adr/0004-add-ons.md)): the compose
profile `litellm`, on by default.

- **Internal only.** LiteLLM has no published port and no route through the gateway. Clients keep using the hub's
  endpoint URLs and hub tokens; the hub sends metered calls (chat, completions, embeddings) through LiteLLM and keeps
  its users, keys and models in sync. If LiteLLM is down, metered calls get a 503 `metering_unavailable` instead of
  going through uncounted.
- **Turn it off** with `deploy/install.sh --no-litellm --yes` (the hub then works exactly as without it; its data
  stays in the volume), and on again with `--litellm`.
- **Secrets** are in `deploy/compose/.env.litellm` and `.env.hub`, generated once (mode 0600). Never change
  `LITELLM_SALT_KEY`: it encrypts what LiteLLM stores.
- **Data:** the Docker volume `gpucloud_litellm-db-data`. Back it up with the hub ([9](#9-back-up-and-restore)).

**LiteLLM's own admin UI (admins only).** It isn't exposed, on purpose. To look at it (spend logs, keys), forward it
to the hub machine's loopback, then through SSH to your computer:

```bash
# on the hub machine; stop it with Ctrl-C (the image is the gateway's, already there)
docker run --rm --network gpucloud_default -p 127.0.0.1:4000:4000 \
  caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0 \
  caddy reverse-proxy --from :4000 --to litellm:4000
# on your computer (skip it when you are on the hub machine)
ssh -L 4000:127.0.0.1:4000 <hub machine>
```

Open `http://localhost:4000/ui` and sign in as `admin` with the master key:
`sed -n 's/^LITELLM_MASTER_KEY=//p' deploy/compose/.env.litellm`. Use it to look, not to change things: the hub owns
LiteLLM's users, keys and models and puts back anything that drifts. Features marked Enterprise need a LiteLLM licence
and stay off unless the user decides otherwise (ADR 0004). With `--project`, the network is `<project>_default`.

## 8. Upgrade

```bash
cd ~/gpucloud/gpucloud-platform
git pull                          # a new versions.env
deploy/install.sh --yes           # pulls the new images and restarts; settings and data are kept
```

With `--local-images`: update the checkouts (`git -C ../gpucloud-hub pull`, and so on), then
`deploy/install.sh --local-images --yes`. The hub upgrades its database on start, so [back it up](#9-back-up-and-restore)
first. Agents keep running and reconnect after the restart; the hub logs a warning when an agent's version is too far
from its own (re-run that cluster's install command to update it).

## 9. Back up and restore

Everything the hub knows (users, tokens, clusters, endpoints) is in its SQLite database in the Docker volume
`gpucloud_hub-data` (`<project>_hub-data` with `--project`). The gateway's volume `gpucloud_gateway-data` holds the
internal CA's private key: if you lose it, the CA changes and every agent and browser must trust the new one. Back up
both, plus `deploy/compose/.env`, `.env.hub`, `ca/` and `certs/`. With the metering add-on, also back up its database
(with `pg_dump`, which is consistent while it runs) and `.env.litellm`. **Treat backups as secrets.**

```bash
cd ~/gpucloud/gpucloud-platform/deploy/compose
mkdir -p ~/gpucloud-backups
docker compose stop hub           # a few seconds of downtime for a consistent copy
for v in hub-data gateway-data; do
  docker run --rm -v "gpucloud_$v:/data:ro" -v ~/gpucloud-backups:/backup \
    caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0 \
    tar czf "/backup/$v-$(date +%F).tgz" -C /data .
done
docker compose start hub
docker compose exec -T litellm-db pg_dump -U litellm litellm | gzip > ~/gpucloud-backups/litellm-db-$(date +%F).sql.gz
tar czf ~/gpucloud-backups/compose-$(date +%F).tgz .env .env.hub .env.litellm ca certs
```

(Leave out the `pg_dump` line and `.env.litellm` when the add-on is off.)

(The image is the gateway's, already on the machine.) To restore: `docker compose down`, unpack the volumes the same way
(`tar xzf /backup/hub-data-<date>.tgz -C /data` into an emptied volume) and the compose files, then
`deploy/install.sh --yes`. For LiteLLM, restore `.env.litellm` before the first start (same salt key), then, with only
`litellm-db` running on an empty volume, `gunzip -c litellm-db-<date>.sql.gz | docker compose exec -T litellm-db psql -U
litellm litellm` and start the rest.

## 10. Uninstall

Stop it but keep the data (start again with `deploy/install.sh --yes`):

```bash
cd ~/gpucloud/gpucloud-platform/deploy/compose && docker compose down
```

Remove everything, including the hub's data, the CA and the settings (cannot be undone):

```bash
cd ~/gpucloud/gpucloud-platform/deploy/compose
docker compose --profile litellm down --volumes
rm -rf .env .env.hub .env.backup .env.litellm ca certs build-logs
```

On each connected cluster, remove the agent and its RBAC:

```bash
kubectl delete namespace hub-system hub-workloads
kubectl delete clusterrolebinding hub-agent hub-admins
kubectl delete clusterrole hub-agent
```

Finally remove the CA from the computers that trusted it, and local images if you built them
(`docker image rm ghcr.io/jxdn/gpucloud-{hub,agent,mockllm,portal}:local`).

## Troubleshooting

| Problem | What to do |
|---|---|
| `versions.env has no released versions yet` | No images are published yet: add `--local-images` (after `make workspace`) |
| `port 443 is already in use` | Something else listens there. Pick another port with `--https-port 8443`, or stop it |
| `the hub did not answer ... within 3 minutes` | The installer shows the hub and gateway logs. `cd deploy/compose && docker compose logs hub` for more. With `--tls acme`, the certificate may still be on its way (see below) |
| Browser: "Your connection is not private" | Trust the CA ([4](#4-trust-the-ca)), or click through for a quick look |
| `x509: certificate signed by unknown authority` (hubctl, curl) | `--ca-file gpucloud-ca.pem` / `--cacert gpucloud-ca.pem` |
| Installer warns that this machine can't reach the hub by its name | The name doesn't resolve here (sslip.io blocked: use `--host <ip>`), or a firewall blocks the port. On a Mac with colima, use `--host gpucloud.localhost` |
| Cluster stays `Pending` | Look at the agent: `kubectl -n hub-system logs deploy/hub-agent`. `lookup ... no such host` or `i/o timeout`: the nodes can't resolve the hub's name (use the bare IP: `deploy/install.sh --host <ip>`, then add the cluster again). `x509` errors: the CA changed since the install command was made; run a new one. `connection refused` / timeouts: open TCP 443 (or your port) from the nodes to the hub |
| A kind cluster on the hub machine stays `Pending` | `deploy/install.sh --kind <cluster>`, then add it again ([6](#6-connect-a-cluster)) |
| kind: kube-proxy or other pods fail with `too many open files` | Several kind/k3d clusters on one Docker host (for example this install's cluster plus `make dev-up`'s `dev-edge-1`) exceed the inotify limits; the default of 128 instances fits about two. Raise `fs.inotify.max_user_instances` (for example to 512) where the containers run, then recreate the failing cluster. Linux: `sudo sysctl -w fs.inotify.max_user_instances=512`, and the same line without `sudo sysctl -w` in `/etc/sysctl.d/99-inotify.conf` to keep it. colima: `colima ssh -- sudo sysctl -w fs.inotify.max_user_instances=512`; this resets when colima restarts (to keep it, add the command as a `provision` script with `colima start --edit`). Docker Desktop: set it inside its VM as kind's "Known Issues" page describes; it also resets on restart |
| `--tls acme`: no certificate | Ports 80 and 443 must be reachable from the internet and the name must point at this machine. Let's Encrypt limits certificates for busy shared domains such as sslip.io; use your own name, or `--tls internal` |
| llama.cpp endpoint `Deploying` for a long time | The first deploy downloads the image and the model (a few hundred MB each for the 0.5B example): about 5 minutes, up to 15 on a slow line. The phase message shows progress |
| vLLM endpoint `Failed: Unschedulable` | No free `nvidia.com/gpu` on the cluster: install the GPU Operator or device plugin, or use llama.cpp on CPU |
| HTTP 429 when signing in | 5 failed sign-ins per user per minute: wait a minute |
| Installer: `LiteLLM is not healthy yet`, or model calls answer 503 `metering_unavailable` | `cd deploy/compose && docker compose logs litellm litellm-db`. Its first start sets up the database (about a minute). Exit code 132 (illegal instruction, no log output) means OpenSSL in the image crashed on the CPU (seen on Apple Silicon under colima): compose sets `OPENSSL_armcap=0` on the litellm container for that; check it is still there if you edited `compose.yaml`. To run without metering: `--no-litellm` |
| Web terminal shows 401 on every kubectl command | The hub reaches itself through the gateway (`HUB_INTERNAL_URL`, the hub URL); with a bare-IP host the hub machine must reach its own IP on the HTTPS port |

## Installer options

`deploy/install.sh --help` shows them all.

| Option | Default | Meaning |
|---|---|---|
| `--host NAME` | asked; proposes `<ip>.sslip.io` | Host in the hub URL |
| `--tls internal\|acme\|files` | `internal` | Certificate mode ([section 2](#choosing-the-tls-mode)) |
| `--cert`, `--key`, `--ca FILE` | | Certificate, key and CA chain for `--tls files` |
| `--https-port N` | 443 | HTTPS port (same inside and outside the container) |
| `--http-port N\|off` | 80 for acme, else off | Plain HTTP port that redirects to HTTPS |
| `--extra-names "A B"` | | More names or IPs on the certificate |
| `--agent-url URL` | the hub URL | What agents dial, when they reach the hub at another address |
| `--mock` / `--no-mock` | off | Offer the mock runtime (testing) |
| `--no-litellm` / `--litellm` | on | The token metering add-on (LiteLLM + Postgres) |
| `--kind CLUSTER` / `--no-kind` | | Connect a kind cluster on this Docker host / forget it |
| `--local-images` | | Build the images (and hubctl) from the sibling checkouts |
| `--build-ref REF` | working tree | Build that git ref of each repo instead |
| `--workspace DIR` | the folder above gpucloud-platform | Where the sibling checkouts are |
| `--project NAME` | `gpucloud` | Docker Compose project name (two installs on one machine need different names, ports and subnets) |
| `--subnet CIDR` | `172.30.250.0/24`, or the next free one | Docker network of the stack |
| `--dry-run` | | Show the settings and the `.env`, change nothing |
| `-y`, `--yes` | | Don't ask; without a terminal it never asks |

## What the installer writes

All in `deploy/compose/` and gitignored:

| File | What |
|---|---|
| `.env` | Settings (mode 0600). Re-run the installer to change them; it keeps keys it doesn't manage and saves the previous file as `.env.backup` |
| `.env.hub` | The first admin password and the hub's add-on secrets (mode 0600), generated once, never replaced |
| `.env.litellm` | The LiteLLM add-on's master key, salt key and database password (mode 0600), generated once |
| `ca/ca.pem` | The CA clients trust (`internal` mode: exported from the gateway) |
| `certs/` | Your certificate and key (`files` mode) |
| `build-logs/` | Image build logs (`--local-images`) |

`compose.yaml` is the stack (add-ons are profiles in it, listed in `COMPOSE_PROFILES`) and `compose.http.yaml` adds
port 80; the installer lists the files in use in `COMPOSE_FILE`, so plain `docker compose ps`, `logs` and `down` in that folder work. To restart with changed settings,
use `deploy/install.sh` or `deploy/compose/up.sh` rather than `docker compose up`: up.sh also attaches the gateway to a
kind cluster's network (`--kind`).
