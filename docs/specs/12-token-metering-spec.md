# 12. Token metering with the LiteLLM add-on (MVP-2, phase 1): build spec

Status: **approved 2026-11-29.** The user chose LiteLLM over counting built into the hub ("build using litellm now") and asked for a modular platform: when we need a feature, install an open-source component rather than building it. This spec builds on spec 09 (MVP-1) and doc 10 (auth), and covers spec 09 §15 item 5.

## 1. Goal and principle

Count the input and output tokens of every inference call. Attribute them to the user, API token, endpoint and model. Show the usage in the portal, in `hubctl` and in the REST API.

**Principle: add-ons, not rebuilds** (ADR 0004).
- The hub stays the control plane: clusters, users, auth, tokens, endpoints.
- Features that open source already does well come as **add-ons**. An add-on is:
  1. pinned container images in `versions.env`;
  2. a compose profile, so the installer turns it on;
  3. a small hub integration package behind a config flag;
  4. a doc page.
- With an add-on turned off, the hub behaves as it does today.
- **LiteLLM** (MIT; the proxy plus Postgres) is the first add-on. It gives us counting now. Later phases get the following from the same component, with little new code:
  - phase 2: budgets and rate limits per user or key;
  - phase 3: per-model prices and spend;
  - the Token Router: OpenAI, Anthropic, Bedrock and other providers behind the same URL.

### 1.1 In scope (phase 1)

| # | Feature |
|---|---|
| L-a | LiteLLM + Postgres add-on in `deploy/compose` (profile `litellm`), on by default in `install.sh`; also in dev-up and CI e2e |
| L-b | Hub routes metered OpenAI calls on `/ep/{id}` through LiteLLM; URLs, hub tokens and the portal's Try it stay exactly as they are |
| L-c | Hub keeps LiteLLM in sync: one LiteLLM model per Ready endpoint, one LiteLLM user per hub user, one LiteLLM virtual key per hub API token (plus one per user for portal sessions) |
| L-d | Hub internal upstream listener that LiteLLM calls to reach the model servers through the cluster tunnels |
| L-e | Usage API `GET /api/v1/usage` (+ CSV), read from LiteLLM, daily granularity |
| L-f | Portal Usage page and endpoint Usage tab; `hubctl usage` |
| L-g | e2e: counts match the mock's word counts, survive a hub restart, viewer sees only own usage |

Done already: mockllm `stream_options.include_usage` (U4, agent 50b8fa0).

### 1.2 Out of scope (later phases)

- **Phase 2:** budgets, quotas and rate limits. These are set in the hub and pushed to LiteLLM users and keys (`max_budget`, `budget_duration`, `tpm_limit`, `rpm_limit`), and come back to clients as an OpenAI-format 429.
- **Phase 3:** per-model prices, set in the hub and pushed into the LiteLLM model's cost fields; cost reports.
- **Later:** external providers (Token Router), and exposing the LiteLLM admin UI to hub admins.
- **Never without the user's decision:** features that need a LiteLLM Enterprise license, such as tag budgets, global spend reports, per-model key budgets, key rotation, audit log, and SSO beyond 5 users.

## 2. Architecture

```
client ──https──> gateway ──> hub /ep/{id}/v1/...      (hub token or session; checks as today)
                                 │ metered path and LiteLLM on
                                 ▼
                         litellm:4000/v1/...            (Bearer = the token's derived LiteLLM key,
                                 │                        body "model" = the LiteLLM model name)
                                 ▼
                hub internal :8081 /upstream/{id}/v1/...   (Bearer = HUB_UPSTREAM_KEY)
                                 │ cluster tunnel (as /ep today)
                                 ▼
                    agent /svc/hub-workloads/inf-{name}/8000 ──> model server
```

- **LiteLLM is internal only.** It is on the compose network and never routed by the gateway. So the derived keys aren't credentials anyone outside can use; the hub's auth stays the only front door.
- **Metered paths:** `POST /v1/chat/completions`, `/v1/completions` and `/v1/embeddings`. Every other path (`/v1/models`, a server's own UI, …) goes straight through the tunnel, unmetered, as today.
- **With `HUB_LITELLM_URL` unset**, everything goes straight through, as in MVP-1.
- **If LiteLLM is down**, metered calls get an OpenAI-format 503 `metering_unavailable`. They never silently bypass metering. `/readyz` stays up; add a `litellm` field to the system status instead.

## 3. Hub integration (`internal/litellm`)

### 3.1 Config (doc 11 table; spec 09 §10)

| Var | Meaning |
|---|---|
| `HUB_LITELLM_URL` | e.g. `http://litellm:4000`. Empty = add-on off |
| `HUB_LITELLM_MASTER_KEY` | LiteLLM's `LITELLM_MASTER_KEY`, used for the admin API only |
| `HUB_LITELLM_KEY_SECRET` | 32+ random characters. Derives the virtual keys (§3.3). Changing it orphans the old keys; the hub creates new ones on LiteLLM's 401 |
| `HUB_UPSTREAM_ADDR` | default `:8081`. The internal listener, on only when the add-on is on |
| `HUB_UPSTREAM_KEY` | random, 32+ characters. LiteLLM sends it as the model's `api_key` |
| `HUB_UPSTREAM_URL` | default `http://hub:8081`. How LiteLLM reaches the internal listener: each model's `api_base` |

With `HUB_LITELLM_URL` empty the other five are ignored, even if invalid, so `.env.hub` may keep them while the add-on is off. `install.sh` and dev-up generate the secrets into `.env.hub` and `.env.litellm` (mode 0600). They are never logged.

### 3.2 Models

- **Name:** each Ready endpoint gets one LiteLLM model whose `model_name` is the endpoint ID:
  - `litellm_params.model = "openai/<served model name>"`;
  - `api_base = http://hub:8081/upstream/<id>/v1`;
  - `api_key = HUB_UPSTREAM_KEY`;
  - `model_info` holds `hub_endpoint_id`, `hub_cluster_id` and `hub_endpoint_name`.
- **Sync:** a reconciler runs on start, on endpoint changes (the store's change notifier) and every 60 s:
  - lists the LiteLLM models;
  - adds the missing ones (`POST /model/new`, which needs `STORE_MODEL_IN_DB=True`);
  - deletes models whose endpoint is gone or deleting (`POST /model/delete`);
  - fixes drift.
- **Usage history:** it stays in LiteLLM's tables after a model is deleted.

### 3.3 Users and keys

- **LiteLLM user:** `user_id` = the hub user ID, `user_alias` = `<provider>:<username>`. Created lazily (`/user/new`).
- **Virtual key value:** `sk-hub-` + base64url(HMAC-SHA256(`HUB_LITELLM_KEY_SECRET`, `"token:"+tokenId` or `"session:"+userId`)).
  - The hub can recompute it at any time, so nothing is stored.
  - It is created lazily on first use with `/key/generate {key, user_id, key_alias, metadata}`:
    - `key_alias` is the token ID, or `portal:<userId>` for session calls;
    - `metadata` holds `hub_token_id` and `hub_token_name`.
  - An in-memory set remembers which keys exist. "Already exists" counts as success.
- **Revoked or expired hub token:** delete the key (`/key/delete`), best-effort. Correctness doesn't depend on it, because the hub authenticates every call before forwarding.
- **Deleted user:** the LiteLLM user and keys stay, as usage history.
- **Verify on the pinned image:**
  - whether `/key/generate` accepts a caller-chosen `key`;
  - whether `/key/generate` creates the user implicitly.
  
  If a custom `key` isn't accepted, store the generated key encrypted with `HUB_LITELLM_KEY_SECRET` (AES-GCM) in a new `litellm_keys` table, and say so in the report.

### 3.4 The `/ep` request path

1. **Auth and checks:** auth, the endpoint lookup and the Ready check, as today.
2. **Metered path with the add-on on:**
   - read the body (8 MiB cap, otherwise an OpenAI-format 413);
   - set `"model"` to the endpoint ID and keep every other field;
   - forward to LiteLLM with the derived key;
   - drop `Accept-Encoding`.
3. **Response:** streamed back with `FlushInterval -1`, after `hardenResponse` as today.
   - Restore the response's `model` field to the endpoint's served model name, where it is cheap: on JSON bodies and on SSE chunk events, re-encoding only that field.
   - Verify what LiteLLM returns. If it already returns the upstream name, do nothing.
4. **Streaming usage:** verify that LiteLLM records usage for streamed calls to an `openai/` backend. It should, by asking upstream with `include_usage`, which mockllm now honours. Also verify that a client which didn't ask for usage gets no extra usage chunk. If either fails, fix it with LiteLLM settings first, hub code second, and report.

### 3.5 Internal upstream (`HUB_UPSTREAM_ADDR`)

- `/upstream/{endpointId}/*`: Bearer `HUB_UPSTREAM_KEY`, checked in constant time. Then the same endpoint lookup, Ready check and tunnel proxy as `/ep` (reuse `internal/proxy`), with no user auth.
- A separate `http.Server`, shut down with the main one.
- The gateway never routes to it. Compose doesn't publish it.

## 4. Usage API (gpucloud-api v0.7.0)

- **Types:** reuse U1's types, minus hourly. `groupBy` is `day` plus at most one of `endpoint`, `model`, `user` or `token`. Default: `day`.
- **Source:** LiteLLM's daily activity API (`/user/daily/activity`, with breakdowns by model and API key):
  - endpoint = the model breakdown (`model_name` = endpoint ID);
  - token = the API key breakdown (the hub maps the key hash, or `key_alias`, back to the token);
  - user = tokens grouped by user.
- **Direct database reads:** only if the API can't answer a query. Then read LiteLLM's `LiteLLM_DailyUserSpend` table through a read-only Postgres user. That needs an ADR 0002 pin for the driver; ask main first.
- **Avoid** `/global/spend/report`: it is Enterprise.
- **Access:** viewer and operator see their own usage only (`userId` is forced, and another user is 403); admin sees everyone. CSV export at `/api/v1/usage/export.csv`. Add both routes to the authz matrix.
- **Delay:** LiteLLM writes spend in batches. Document how long usage takes to appear (expected: seconds).

## 5. Portal and CLI

- **Usage page:**
  - range 7d (default), 30d or custom;
  - tiles for requests, input tokens and output tokens;
  - stacked daily bars for input and output;
  - a table by endpoint, model, user (admin) or token;
  - CSV download.
- **Endpoint detail:** a Usage tab.
- When the add-on is off, both show "Usage metering is not enabled", based on a system status field.
- **CLI:** `hubctl usage [--from --to] [--by day|endpoint|model|user|token] [--endpoint <id|cluster/name>] [--user <name>] [-o table|json|csv]`.

## 6. Deployment (gpucloud-platform)

- **Pins:** in `versions.env`, ADR 0002 rules (at least 2 weeks old, tag@digest):
  - `LITELLM_IMAGE`: the official proxy image at a stable `1.x.y` released before 2026-11-15;
  - `POSTGRES_IMAGE`.
- **Compose profile `litellm`:**
  - `litellm`: `DATABASE_URL`, `LITELLM_MASTER_KEY`, `LITELLM_SALT_KEY`, `STORE_MODEL_IN_DB=True`; no published ports;
  - `litellm-db`: Postgres with a volume `litellm-db-data` and no published ports;
  - health checks, `cap_drop: [ALL]` where the image allows.
- **Installer and dev:** `install.sh` turns the profile on by default (`--no-litellm` turns it off) and generates the secrets. dev-up and CI e2e run it too.
- **ADR 0004** "Add-ons: reuse open source": the pattern from §1, the LiteLLM licence boundary (§1.2), and how to add the next add-on.
- **Docs:** `docs/install.md` gains the add-on, backup of `litellm-db-data`, and how to reach LiteLLM's admin UI by port-forward (admins only).

## 7. Tasks

| Task | Role chat | Repos | Content |
|---|---|---|---|
| L1 | Backend | gpucloud-api | U1 types adjusted (no hour, one dimension + day); system status `litellm` field; tag v0.7.0 by main |
| L2 | Backend | gpucloud-hub | `internal/litellm` client, model reconciler, user and key sync, upstream listener, `/ep` routing through LiteLLM, config. Test against a real pinned LiteLLM + Postgres in Docker (in a scratch dir), plus unit tests with a fake LiteLLM |
| L3 | Backend | gpucloud-hub | Usage API + CSV from LiteLLM, authz matrix |
| L4 | Backend | gpucloud-cli | `hubctl usage` |
| L5 | Frontend | gpucloud-portal | Usage page, endpoint Usage tab, "not enabled" state |
| L6 | Tester | gpucloud-platform | Pins, compose profile, `install.sh` and dev-up wiring, ADR 0004, docs, e2e metering checks (also `e2e-llamacpp`) |

- **Order:**
  1. L1, with L6's pins and compose work in parallel;
  2. L2 (needs the pinned image from L6, or picks one by the same rule and tells main);
  3. L3;
  4. L4 and L5 in parallel;
  5. L6's e2e checks last.

### 7.1 Acceptance

- **Unit tests:**
  - key derivation is stable and different per token;
  - the reconciler adds, deletes and fixes drift against a fake LiteLLM;
  - the upstream listener refuses a missing or wrong key;
  - the 503 when LiteLLM is down;
  - the model rewrite keeps the other body fields;
  - the existing streaming test passes through LiteLLM's path, and in the fake.
- **e2e on kind with the add-on:**
  - 3 non-stream calls and 2 streamed calls (one with `include_usage`, one without) to a mock endpoint;
  - the usage API shows 5 requests and token sums equal to the mock's word counts;
  - a client that didn't ask gets no usage chunk;
  - after `docker restart` of the hub, the numbers are unchanged;
  - a viewer's token sees only the viewer's own calls;
  - deleting the endpoint removes the LiteLLM model, and usage history stays;
  - with the add-on off, the MVP-1 e2e still passes unchanged.

## 8. External endpoints (phase 1b)

An admin registers an OpenAI-compatible server outside the platform's clusters, such as a vLLM at `http://10.1.2.3:8000/v1`. Users call it through the hub, with their hub token, at the same URL shape as a hub-deployed endpoint. It is routed and metered through LiteLLM.

### 8.1 Record and API (gpucloud-api `ExternalEndpoint`, prefix `ext-`)

- **Fields:** `id` (`ext-` + 10 base32), `name` (the endpoint name rule; unique among external endpoints), `displayName` (optional, at most 128 characters), `upstreamURL` (the base URL up to and including `/v1`), `model` (the upstream model ID, sent upstream as is), `apiKey` (optional, write-only), `createdAt`.
- **Views:**
  - admin: everything except the key, plus `hasAPIKey`;
  - everyone else: id, name, displayName, model, url, health (no upstream URL).
  - `url` = `{public}/ep/{id}/v1`.
  - `health`: `unknown`, `reachable` or `unreachable`, with `healthMessage` and `checkedAt`.
- **Routes:**
  - `GET /api/v1/external-endpoints` and `GET /api/v1/external-endpoints/{id}`: any role that may call inference, with the view for that role;
  - `POST /api/v1/external-endpoints` (201) and `DELETE /api/v1/external-endpoints/{id}` (204): admin only.
  - No update in v1: to change the upstream or the key, delete and add again. The ID changes, and so does the client URL.
- **API key:** stored in the hub database and never returned or logged. LiteLLM gets it as the model's `api_key` and stores it encrypted with its salt key. Without a key, the hub sends `none`, because LiteLLM's OpenAI client needs a value.
- **Events:** `external_endpoint.created` and `external_endpoint.deleted`, with actor and IP.

### 8.2 Calls

- `/ep/{ext-id}/*` uses the same auth chain and role as other `/ep` calls.
- The metered POSTs (chat/completions, completions, embeddings) take the §3.4 path:
  - the model in the body becomes the ext ID;
  - the response's `model` is restored to the upstream model ID.
- `GET /v1/models` (and `/models`) is answered by the hub with the one model.
- Any other path is a 404 in OpenAI format. The hub never proxies to the upstream directly, so all traffic is metered.
- **Add-on off** (`HUB_LITELLM_URL` empty):
  - calls get 503 `metering_unavailable`, with a message saying that external endpoints need the LiteLLM add-on;
  - the admin API keeps working and the list still shows the endpoints, so they can be prepared before the add-on is on.
  - They are never served unmetered.

### 8.3 LiteLLM model

- The reconciler lists external endpoints next to hub endpoints. An external endpoint always counts as Ready.
- The model it gets:
  - `model_name` = ext ID;
  - `litellm_params.model` = `openai/<model>`;
  - `api_base` = `upstreamURL`;
  - `api_key` = the record's key;
  - `cooldown_time` 0;
  - `model_info.hub_endpoint_id` = ext ID, `hub_cluster_id` = "", `hub_endpoint_name` = name.
- The fingerprint covers all of these, so a changed key or URL shows as drift. Deleting the record deletes the LiteLLM model on the next run, which a Kick starts.
- **Usage:** usage by endpoint shows the ext ID with its name and cluster `external`. Usage by model shows the upstream model ID.

### 8.4 Health

- Every 60 s, and at once after a create, the hub sends `GET {upstreamURL}/models` with the key as Bearer.
- Limits: a 5 s timeout, no redirects, at most 1 MiB read.
- Any 2xx counts as reachable. Anything else is unreachable, with a short message (the HTTP status or the dial error, never the body).
- The state is kept in memory only, so it is `unknown` until the first check. The health check runs whether or not the add-on is on.

### 8.5 SSRF guard

- **At create** (api validation plus hub checks):
  - the scheme is `http` or `https`;
  - the URL has a host and no user info, query or fragment;
  - the host is not `localhost` or `*.localhost`;
  - the host is not a compose service (`hub`, `litellm`, `litellm-db`, `gateway`, `portal`), nor the host of `HUB_LITELLM_URL` or `HUB_UPSTREAM_URL`;
  - a literal IP, or each IP the name resolves to, is not loopback, unspecified, link-local (169.254.0.0/16 including metadata at 169.254.169.254, fe80::/10), multicast, `fd00:ec2::254`, or an IP the hub's blocked names resolve to.
  - Private ranges (10/8, 172.16/12, 192.168/16) are allowed: they are the use case.
- **At dial:** the health checker's dialer checks the connected IP again, against DNS rebinding.
- **Accepted risk:** LiteLLM makes the real calls and resolves the name itself, so a name that re-resolves to an internal address after create is guarded only at create and by the health dialer. Creating these is admin-only.

### 8.6 CLI

- `hubctl inference external add <name> --url <base> --model <id> [--display-name] [--api-key-stdin | --ask-api-key]`.
- `hubctl inference external list|get <id|name>|delete <id|name>`. The alias is `ext`.
- The key is read from stdin or a hidden prompt, never from a flag.

### 8.7 Decisions for the user (defaults chosen)

1. **Add-on off:** calls get 503 `metering_unavailable` (default). The alternative is to serve them unmetered.
2. **Key at rest:** stored in plain text in the hub's SQLite, never returned (default). The alternative is AES-GCM with a key from a new env var.
3. **No update in v1:** delete and re-add to change anything (default). The alternative is a PATCH for key, URL, model and display name that keeps the ID.
4. **Visibility:** every role that may call inference sees the list, without the upstream URL (default). The alternative is admins and operators only.
5. **Private ranges allowed, loopback and link-local refused** (default). The alternative is an allow-list of CIDRs in config.
