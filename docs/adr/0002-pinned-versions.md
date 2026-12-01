# ADR 0002: Pinned versions

**Status:** living document · **Started:** 2026-11-27

Every version is pinned exactly (spec 09 §0 rule 4). Update this file whenever a pin changes, in the same commit.

## Toolchains

| Tool | Version | Where it is pinned |
|---|---|---|
| Go language version | 1.27.0 | `go` directive in each `go.mod` |
| Go toolchain | go1.27.4 | `toolchain` directive in each `go.mod` (fetched automatically by older local Go) |
| Node.js | 26.13.1 (LTS) | `gpucloud-portal/.nvmrc` |
| golangci-lint | v2.15.0 | CI (`golangci-lint-action` `version:`); local install should match |
| kind | v0.33.0 (released 2026-08-26). linux/amd64 binary sha256 `aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d` (from the release's `kind-linux-amd64.sha256sum`) | local install; `scripts/dev-up.sh` (T24) warns on another version. gpucloud-platform CI `e2e` job (T25): downloaded and checked with `sha256sum -c` (`KIND_VERSION`, `KIND_SHA256_AMD64`). Its node image is pinned below (`KIND_NODE_IMAGE`) |
| shellcheck | preinstalled on `ubuntu-24.04` runners; 0.11.0 locally | gpucloud-platform CI |
| kubectl (hub image) | v1.37.2 (released 2026-10-28; v1.37.3, 2026-11-25, was under two weeks old). sha256 linux/amd64 `c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4`, linux/arm64 `fcc16f63186659d9722014b7e02d5fdd2d4e669cb8c0ab66365d7d3b8ba03509` (from `dl.k8s.io/.../kubectl.sha256`, checked with `sha256sum -c` at build time) | gpucloud-hub `Dockerfile` (T23): `KUBECTL_VERSION` and `KUBECTL_SHA256_*` build args; installed at `/opt/hub-shell/bin/kubectl` for the web shell. Matches the client-go minor (v0.37). gpucloud-platform CI `e2e` job (T25): the same linux/amd64 binary and sha256 (`KUBECTL_VERSION`, `KUBECTL_SHA256_AMD64`) |
| Docker buildx | v0.39.1 locally; preinstalled on `ubuntu-24.04` runners | `make images` in gpucloud-hub and gpucloud-agent (T23) |

## GitHub Actions

| Action | Version |
|---|---|
| actions/checkout | v7.0.1 |
| actions/setup-go | v7.0.0 (v7.1.0 was under two weeks old at pin time) |
| actions/setup-node | v7.1.0 |
| golangci/golangci-lint-action | v9.3.0 |
| actions/upload-artifact | v7.0.2 (released 2026-10-07): gpucloud-platform CI `e2e` job (T25), the `e2e-logs` artifact on failure |
| docker/setup-qemu-action | v4.4.0 (released 2026-09-15), with `image: tonistiigi/binfmt:qemu-v10.2.3@sha256:...` (Container images below). gpucloud-hub and gpucloud-agent CI `images` job (T23), gpucloud-portal CI `images` job (T24) |
| Runner image | ubuntu-24.04 |

## Go modules

| Module | Version | Used by |
|---|---|---|
| github.com/spf13/cobra | v1.10.2 (released 2025-12-03) | gpucloud-cli (T09: command tree) |
| k8s.io/apimachinery | v0.37.2 (v0.37.3 was under two weeks old) | gpucloud-api (quantity parsing); gpucloud-agent (T06). Hub and agent use the same minor for client-go and api |
| k8s.io/client-go | v0.37.2 (released 2026-10-28; matches apimachinery) | gpucloud-agent (T06): clientset, discovery, fake clientset in tests. Its own go.mod fixes the indirect versions (golang.org/x/net v0.57.0, golang.org/x/oauth2 v0.36.0, k8s.io/klog/v2 v2.140.0, ...) |
| k8s.io/api | v0.37.2 (released 2026-10-28) | gpucloud-agent (T06): core/v1 types |
| github.com/jxdn/gpucloud-api | v0.3.0 (hub, agent; T07) and v0.2.0 (cli) | gpucloud-hub (v0.1.0 from T03, v0.2.0 from AUTH-01, v0.3.0 from T07); gpucloud-agent (T06, v0.3.0 from T07); gpucloud-cli (T09, v0.2.0). v0.0.1 was withdrawn (same code, rewritten commit metadata) |
| modernc.org/sqlite | v1.62.0 (v1.63.0 was under two weeks old) | gpucloud-hub (pure Go, no CGO) |
| github.com/stretchr/testify | v1.12.1 | gpucloud-hub, gpucloud-agent and gpucloud-cli tests (`require`) |
| github.com/go-chi/chi/v5 | v5.5.0 | gpucloud-hub (HTTP router) |
| golang.org/x/crypto | v0.59.0 (released 2026-11-11) | gpucloud-hub: `argon2` only (password hashing, doc 10 §4.1). Raises the hub's indirect golang.org/x/sys to v0.50.0 (2026-11-06) |
| github.com/coder/websocket | v1.8.15 (released 2026-06-15) | gpucloud-api `tunnel` (T07): WebSocket accept/dial, `NetConn` for yamux; hub and agent through it. Agent tests use it for WebSocket echoes |
| github.com/hashicorp/yamux | v0.1.2 (released 2024-09-06, the latest tag) | gpucloud-api `tunnel` (T07): stream multiplexing over the WebSocket |
| k8s.io/streaming, github.com/mxk/go-flowrate | v0.37.2 (released 2026-08-09) and v0.0.0-20140419014527-cca7078d478f (2014-04-19); indirect, not chosen | gpucloud-agent (T08): pulled in by apimachinery v0.37.2 `pkg/util/proxy` (`UpgradeAwareHandler`, the kube proxy). Versions fixed by apimachinery's go.mod |
| golang.org/x/term | v0.48.0 (released 2026-11-09) | gpucloud-cli: hidden password prompt for `hubctl login` and `hubctl user passwd` (doc 10 §0.1). Requires golang.org/x/sys v0.50.0 (2026-11-06) |
| github.com/creack/pty | v1.1.24 (released 2024-10-31, the latest v1 tag; the stray v2.0.1 module tag from 2023 is not used) | gpucloud-hub `internal/shell` (T18): PTY for the web shell (spec 09 §3). With it the hub also imports github.com/coder/websocket v1.8.15 directly (same pin as above) |

## npm packages (gpucloud-portal)

Exact versions are recorded in `gpucloud-portal/package.json` and `package-lock.json`, installed with
`npm install --save-exact --before=<date two weeks earlier>` so nothing newer than two weeks is pulled in.

| Package | Version (published) | Used for |
|---|---|---|
| react-router | 8.5.1 (2026-10-27) | T19: routing (`createBrowserRouter`) |
| @tanstack/react-query | 5.107.1 (2026-11-06) | T19: server state, polling |
| tailwindcss, @tailwindcss/vite (dev) | 4.3.5 (2026-11-06) | T19: styling (Tailwind v4 Vite plugin) |
| @radix-ui/react-slot | 1.5.0 (2026-10-12) | T19: shadcn/ui runtime dependency (`asChild`) |
| class-variance-authority | 0.7.1 (2024-11-26) | T19: shadcn/ui runtime dependency (variants) |
| clsx | 2.1.1 (2024-04-23) | T19: shadcn/ui runtime dependency (`cn`) |
| tailwind-merge | 3.7.0 (2026-09-12) | T19: shadcn/ui runtime dependency (`cn`) |
| lucide-react | 1.72.0 (2026-11-11) | T19: icons (shadcn/ui's default icon library) |
| @types/node (dev) | 26.6.6 (2026-10-28) | T19: types for `vite.config.ts` and the `node:test` unit tests |
| @radix-ui/react-dialog | 1.3.1 (2026-10-12) | T20: shadcn/ui Dialog (Add cluster, Delete cluster); pulls in Radix internals plus react-remove-scroll, aria-hidden, focus guards, all resolved with `--before` |
| @radix-ui/react-tabs | 1.2.1 (2026-10-12) | T20: shadcn/ui Tabs (cluster detail page) |
| @xterm/xterm | 6.0.0 (2025-12-22) | T22: web terminal (spec 09 §3, §11.2); latest stable, newer releases are betas; no dependencies; loaded lazily in its own chunk |
| @xterm/addon-fit | 0.11.0 (2025-12-22) | T22: fits the terminal to its container (spec 09 §11.2); the release paired with @xterm/xterm 6.0.0 |

Go tool for the portal: `github.com/gzuidhof/tygo` v0.2.21 (2026-02-03), pinned with a `tool` directive in
`gpucloud-portal/gen/go.mod` (T19, `make gen`). That module also pins the gpucloud-api version from `GPUCLOUD_API_VERSION`.

## Container images

Pinned by tag and digest (`repo:tag@sha256:...`, the multi-arch index digest).

| Image | Tag | Digest | Released | Used by |
|---|---|---|---|---|
| vllm/vllm-openai | v0.33.0 (v0.34.0, 2026-11-16, was under two weeks old) | `sha256:d825baf9ce4b1b6bfc5ecc7b79880c7e6748c65a72d697ce3d47607aafa84c6e` | 2026-11-02 (image pushed) | gpucloud-hub `internal/desired` (T11): `vllm` runtime. Flags verified in T12 (below) |
| ghcr.io/ggml-org/llama.cpp | server-v1.0.0-b12359-b1b770d (llama.cpp v1.0.0, CPU server image; b12375, 2026-11-14, was at the two-week line, so not used) | `sha256:e3032ea0712da96dec820c770626385de4322dd06619fb5829256a504bbc9375` | 2026-11-13 | gpucloud-hub `internal/desired` (T11): `llamacpp` runtime. Flags verified in T12 (below) |
| node | 26.13.1-alpine3.24 (Node 26.13.1 released 2026-11-10) | `sha256:6bd9ab43c0ec0190ca7b2d193906cb8b7edf6e7f4afa43ddeccd6452710bffb5` | 2026-11-11 (image pushed) | gpucloud-portal `Dockerfile` (T19): build stage only |
| caddy | 2.11.9-alpine (Caddy v2.11.9 tagged 2026-11-04) | `sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0` | 2026-11-13 (image pushed) | gpucloud-portal `Dockerfile` (T19): static file server with SPA fallback, run as uid 10001. The same pin is the **gateway** image (T24): `GATEWAY_IMAGE` in gpucloud-platform `versions.env` (used by `scripts/dev-up.sh`) and `deploy/compose/compose.yaml`; change all three together |
| golang | 1.27.4-bookworm (the go.mod toolchain; the tag was rebuilt on 2026-11-24, under two weeks old, so the earlier build is pinned) | `sha256:4fa7c968ba93f1635670522dbb01a2c78150443e1385746924566079f36570ea` | 2026-11-10 (image created; digest from docker-library/repo-info history) | gpucloud-hub `Dockerfile`, gpucloud-agent `Dockerfile.agent` and `Dockerfile.mockllm` (T23): build stages only, run on the build platform with `GOWORK=off GOTOOLCHAIN=local CGO_ENABLED=0`; the hub's kubectl download stage also uses it (for `curl` and `sha256sum`) |
| debian | bookworm-20261104-slim (spec 09 §3 base; `bookworm-20261123-slim` was under two weeks old) | `sha256:734a72b3d6142a71993b4bc580ca01d8ca687f77a2c422d96a961d3376b179bc` | 2026-11-05 (image pushed) | gpucloud-hub `Dockerfile` (T23): runtime. Adds apt package `ca-certificates=20250419~deb12u2` (bookworm-security, uploaded 2026-10-20); bash 5.2.15 comes with the base. If Debian replaces that package version the build fails: bump it here and in the Dockerfile |
| gcr.io/distroless/static-debian13 | nonroot (no versioned tag upstream; the digest is the pin). Spec 09 §3 names `static-debian12`, but upstream stopped updating it on 2026-08-21 and tags it `deprecated-public-image-*`, so debian13 is used. The 2026-11-22 build was under two weeks old | `sha256:aafe993665bf6200db38a02c11a9351e782a84b6a45e7f33b6695638c88e3931` | 2026-11-12 (uploaded to gcr.io) | gpucloud-agent `Dockerfile.agent` and `Dockerfile.mockllm` (T23): runtime, user 65532 |
| moby/buildkit | v0.35.0 (released 2026-11-11; v0.35.1, 2026-11-19, was under two weeks old) | `sha256:aa632b921ef07411d2cb77292cd34213d4f7b384001d6fceef1e1f25bf9752bb` | 2026-11-11 (image pushed) | `BUILDKIT_IMAGE` in the gpucloud-hub and gpucloud-agent Makefiles (T23) and the gpucloud-portal Makefile (T24): image of the `gpucloud-multiarch` docker-container builder that `make images` creates on first use |
| tonistiigi/binfmt | qemu-v10.2.3 (the latest tag) | `sha256:400a4873b838d1b89194d982c45e5fb3cda4593fbfd7e08a02e76b03b21166f0` | 2026-06-08 (image pushed) | gpucloud-hub and gpucloud-agent CI `images` job (T23), gpucloud-portal CI `images` job (T24): QEMU for the arm64 build on amd64 runners, via docker/setup-qemu-action |
| kindest/node | v1.37.0 (the default node image of kind v0.33.0, listed in its release notes; newer v1.37 patch images are not published by kind for v0.33.0) | `sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5` | 2026-08-26 (image pushed) | gpucloud-platform `versions.env` `KIND_NODE_IMAGE` (T24): node of the `dev-edge-1` kind cluster that `scripts/dev-up.sh` creates (`kind create cluster --image`) |
| ghcr.io/berriai/litellm-database | v1.108.9 (LiteLLM 1.108.9, LTS; the official variant with Prisma for `DATABASE_URL`; cosign-signed) | `sha256:9839e334bbeda191491b2709f4bb4a785ce668d545f8bd510884cec2711b0571` | 2026-11-14 | gpucloud-platform `versions.env` `LITELLM_IMAGE` and `deploy/compose/compose.yaml` service `litellm` (L6, spec 12): the token-metering add-on (ADR 0004). Change both together |
| postgres | 16.15-alpine (major 16, as in LiteLLM's own compose at that release) | `sha256:aa6cb33cf4c19c765cefcf48d96176258800870a9a1e930ad126200f9d825139` | 2026-11-06 (image pushed) | gpucloud-platform `versions.env` `POSTGRES_IMAGE` and `deploy/compose/compose.yaml` service `litellm-db` (L6): LiteLLM's database. Change both together; a new major needs a dump and restore |
| nvidia/cuda | 12.8.2-base-ubuntu24.04 (multi-arch) | `sha256:b382332b575435b081b805b15b3aa1779a350a4e513f4d0449b4d7ad098e94ff` | 2026-04-27 | gpucloud-hub `internal/desired` pod templates (P1-3, spec 13): the `cuda` base template |
| pytorch/pytorch | 2.11.0-cuda12.8-cudnn9-runtime (linux/amd64 only; the offered GPU hosts are x86) | `sha256:eee11b3b3872a8c838e35ef48f08b2d5def2080902c7f666831310ca1a0ef2be` | 2026-03-23 | gpucloud-hub `internal/desired` pod templates (P1-3): the `pytorch` template |
| quay.io/jupyter/pytorch-notebook | cuda12-2026-11-15 (MinCUDA 12.8 until P1-7 checks the bundled PyTorch CUDA build) | `sha256:a927b8d2f8e243ea88453f118712b2d825280f065a7ed23b444c6faae249f905` | 2026-11-15 | gpucloud-hub `internal/desired` pod templates (P1-3): the `jupyter` template. The `vllm` pod template reuses the vllm/vllm-openai pin above |
| busybox | 1.37.0 (multi-arch incl. linux/amd64 and linux/arm64) | `sha256:a7dbc319b1438115a207e11930dc4bb3e643dcb3ec0bdd694bb36cd8fad289ec` | 2026-10-28 (tag pushed) | gpucloud-hub `internal/desired` `PodMockImage`: the hidden `mock` pod template (tests and demos; has a shell for exec). The dev kind cluster side-loads it (P1-7) |
| alpine | 3.23.8 (multi-arch; digest re-checked with `docker buildx imagetools inspect` on 2026-12-01) | `sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2` | over two weeks old | gpucloud-hub `Dockerfile.podtools` (P2-3): build stage only, for static dropbear and `busybox-static` (that apk is unpinned inside the pinned base). Not shipped: the `gpucloud-podtools` image is `FROM scratch` |
| (source) dropbear | 2026.94 (released 2026-07-23; `-D` needs >= 2022.83) | tarball `sha256:e098034a843699200c8c977a991fff73159735bf795d5f72ef672c41a6b1ae81` (`ADD --checksum`) | 2026-07-23 | gpucloud-hub `Dockerfile.podtools`: static dropbear + dropbearkey for SSH in GPU pods (spec 13 §10.4), with one local patch (`podtools/dropbear-keysdir.patch`: the authorized_keys directory is the root of the permission walk, because an emptyDir is mode 0777). Bump the version, URL and checksum together, and check that the patch still applies |

### Runtime flags (T12, verified 2026-11-28)

Verified from primary sources at the exact pins instead of `docker run --help` (the images were not pulled):
the upstream repo at the tag the image was built from, plus the image config (entrypoint, env, user, labels)
read from the registry by digest. The hub sets only the container `args`, so the image's `ENTRYPOINT` runs them.

**vllm/vllm-openai:v0.33.0** (index `sha256:d825baf9...`; amd64 and arm64). The image labels
`org.opencontainers.image.revision` and `ai.vllm.build.commit` are `4ba787ec9959e566d3b587a796dff07673324da5`,
the commit tag `v0.33.0` points to. Built with `--target vllm-openai` (`.buildkite/release-pipeline.yaml`) and
re-tagged by `.buildkite/scripts/publish-release-images.sh`.

| Fact | Verified value | Source (vllm-project/vllm @ v0.33.0) |
|---|---|---|
| Entrypoint | `["vllm", "serve"]`; no `Cmd`; runs as root (`USER vllm` is commented out); workdir `/vllm-workspace` | `docker/Dockerfile` (stage `vllm-openai`); image config |
| Model | first positional argument, `vllm serve [model_tag] [options]`. `--model` still parses but logs a deprecation warning ("will be removed in a future version") and is hidden from `vllm serve --help` | `vllm/entrypoints/common/cli_args.py` (`make_arg_parser`), `vllm/entrypoints/cli/serve.py`, `vllm/utils/argparse_utils.py` (`parse_args`), `vllm/engine/arg_utils.py` |
| `--served-model-name` | exists (ModelConfig). Requires the model as the first positional argument, else `ValueError` | `vllm/engine/arg_utils.py`, `vllm/utils/argparse_utils.py` |
| `--host`, `--port` | exist (FrontendArgs: `host` default none, `port` default 8000) | `vllm/entrypoints/common/cli_args.py` |
| Health | `GET /health`: 200, or 503 when the engine is dead | `vllm/entrypoints/serve/instrumentator/health.py` |
| HF cache | no `HF_HOME`/`HF_HUB_CACHE` in the image env, so as root the cache is `/root/.cache/huggingface` (docs mount exactly that path) | image config; `docs/deployment/docker.md` |
| Optional flags for `extraArgs` (not passed by default) | `--tensor-parallel-size`/`-tp`, `--gpu-memory-utilization`, `--dtype`, `--max-model-len`, `--trust-remote-code` exist | `vllm/engine/arg_utils.py` |

Rendered args: `{model} --served-model-name {name} --host 0.0.0.0 --port 8000` (changed in T12 from
`--model {model} ...`). A model starting with `-` is rejected at render time, since vLLM would read it as an option
and serve its default model.

**ghcr.io/ggml-org/llama.cpp:server-v1.0.0-b12359-b1b770d** (index `sha256:e3032ea0...`; amd64, arm64, s390x).
The index annotation `org.opencontainers.image.revision` is `b1b770d90d94cad9e9ea5b993bdbc383a522fb28`, which both
tag `b12359` and annotated tag `v1.0.0` point to. The tag format is `server` + `-` + the source tag
(`v1.0.0-b12359-b1b770d`, from `.github/actions/get-tag-name`), see `.github/workflows/docker.yml`.

| Fact | Verified value | Source (ggml-org/llama.cpp @ b12359) |
|---|---|---|
| Entrypoint | `["/app/llama-server"]`; no `Cmd`; runs as root; workdir `/app`; image env `LLAMA_ARG_HOST=0.0.0.0`, `LLAMA_ARG_PORT=8080` (CLI flags override env) | `.devops/cpu.Dockerfile` (stage `server`); `common/arg.cpp` (`common_params_parse_ex`: config, then env, then argv); image config |
| `--hf-repo` | `-hf`, `-hfr`, `--hf-repo <user>/<model>[:quant]` | `common/arg.cpp` |
| `--hf-file` | `-hff`, `--hf-file FILE`, overrides the quant in `--hf-repo` | `common/arg.cpp` |
| `--alias` | `-a`, `--alias STRING` (comma-separated aliases, used by the API) | `common/arg.cpp` |
| `--host`, `--port` | exist (defaults 127.0.0.1 and 8080) | `common/arg.cpp` |
| `--ctx-size` | `-c`, `--ctx-size N` (default 0 = from the model) | `common/arg.cpp`, `common/common.h` |
| `LLAMA_CACHE` | first in the lookup order for the Hugging Face download cache (then `HF_HUB_CACHE`, `HF_HOME`, ...) and for the llama.cpp cache directory | `common/hf-cache.cpp`, `common/common.cpp` (`fs_get_cache_directory`) |
| Health | `GET /health` (and `/v1/health`), no API key; 503 "Loading model" until the model is loaded | `tools/server/server.cpp`, `tools/server/server-http.cpp` |
| HTTPS downloads | built with `LLAMA_OPENSSL=ON` (default) and `libssl-dev` in the build stage | `CMakeLists.txt`, `.devops/cpu.Dockerfile` |

Rendered args unchanged: `--hf-repo {repo} --hf-file {file} --alias {name} --host 0.0.0.0 --port 8080 --ctx-size 4096`,
env `LLAMA_CACHE=/models`. The default model hint's file `qwen2.5-0.5b-instruct-q4_k_m.gguf` exists in
`Qwen/Qwen2.5-0.5B-Instruct-GGUF` on Hugging Face.

Not verified (needs a cluster run, T24 e2e or a GPU node):
- The flags were not executed; no `--help` output was captured from the images.
- That the llama.cpp runtime image has a CA bundle for HTTPS downloads (it installs `curl`, which normally pulls in
  `ca-certificates`, but the image filesystem was not inspected).
- vLLM on a GPU: the image is CUDA 13.0.2 (`NVIDIA_REQUIRE_CUDA=cuda>=13.0`, `VLLM_ENABLE_CUDA_COMPATIBILITY=0`), so the
  node's NVIDIA driver must support CUDA 13.0. The minimum driver version was not checked.

## To pin later

Nothing open. (The gateway's Caddy image and the kind node image were pinned in T24.)
