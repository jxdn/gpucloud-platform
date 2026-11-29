# 12. Token metering (MVP-2, phase 1): build spec

Status: **approved 2026-11-29 (phase 1, counting).** It builds on the MVP-1 spec (09) and the auth spec (10). It covers spec 09 §15 item 5.

## 1. Goal

Count the input and output tokens of every inference call that goes through the hub's `/ep/{endpointId}/*` proxy. Attribute them to the user, API token, endpoint, cluster and model. Show usage in the portal, in `hubctl` and in a REST API, live within about 10 seconds.

### 1.1 In scope (phase 1)

| # | Feature |
|---|---|
| M-a | **Meter in the hub proxy:** read the OpenAI `usage` object from responses on chat completions, completions and embeddings, for both normal and streamed responses. |
| M-b | **Streaming usage:** for `stream: true`, the hub asks the model server for usage (`stream_options.include_usage`). If the client didn't ask for usage, the hub drops the extra usage-only chunk, so clients see exactly what they asked for. |
| M-c | **Hourly usage store:** in-memory counters, written to SQLite every 10 s and at shutdown, as hourly buckets. Usage outlives deleted endpoints, users and tokens. |
| M-d | **Usage API:** `GET /api/v1/usage`, with filters and group-by; also CSV export. |
| M-e | **Portal:** a Usage page (totals, a tokens-per-day chart, a breakdown table) and a Usage tab on each endpoint. |
| M-f | **CLI:** `hubctl usage`. |
| M-g | **mockllm:** support `stream_options.include_usage`, so e2e can check streaming metering without a GPU. |
| M-h | **e2e:** the counted tokens match what the model server reported, for normal and streamed calls, and survive a hub restart. |

### 1.2 Out of scope (later phases)

- **Phase 2:** token quotas and budgets (per user, per endpoint, daily or monthly), answered with an OpenAI-format 429; rate limits.
- **Phase 3:** per-model prices and cost reports; plans (on-demand, reserved).
- Also later: per-endpoint API keys (with auth), Prometheus `/metrics`, the Responses API (`/v1/responses`), and estimating tokens when a server reports none.

## 2. Which runtimes report usage

| Runtime | Normal response | Stream with `include_usage` | Notes |
|---|---|---|---|
| vLLM v0.33.0 | yes | yes (final chunk, `choices: []`) | Verify on the GPU cluster during staging |
| llama.cpp b12359 | yes | yes | Verify in `e2e-llamacpp.sh` (M-h) |
| mock | yes | **no: add it (M-g)** | Word counts, so e2e can predict exact numbers |

If a 2xx response has no usage (a client disconnect mid-stream, a server that doesn't report it, or a body over the size cap), the call is still counted as a request, marked **unmetered**, with zero tokens. Nothing is estimated.

## 3. How the proxy meters (hub, `internal/meter` + `internal/proxy`)

1. **Which calls:** `POST` to `/v1/chat/completions`, `/v1/completions` or `/v1/embeddings` (after `/ep/{id}`) with a JSON body. Every other path passes through unchanged and isn't counted.
2. **Request:**
   - Read the body, up to 8 MiB; anything larger gets an OpenAI-format 413.
   - If `stream` is true, set `stream_options.include_usage = true` and remember whether the client had already set it.
   - Remove `Accept-Encoding`, so the response is never compressed and can be parsed.
   - Keep every other field byte-for-byte: change only the `stream_options` key, and re-encode only when it changes.
3. **Normal response (`application/json`):**
   - Tee the body to the client while keeping up to 4 MiB.
   - At EOF, parse `usage.prompt_tokens` and `usage.completion_tokens`, plus `model`.
   - No usage, or over 4 MiB: unmetered.
4. **Streamed response (`text/event-stream`):**
   - Scan SSE events as they pass. Remember the last `usage` that isn't null.
   - Drop an event only when all of these hold: the client didn't ask for usage, the event has `choices: []`, and it has a `usage` object.
   - Every other event goes out unchanged and is flushed immediately, as today (spec 09 §14).
5. **Record:** one record per call, `{time, endpointId, endpointName, clusterId, model, userId, username, tokenId|"", method: token|session, status, promptTokens, completionTokens, metered bool}`. Then hand it to the aggregator.
   - The handoff never blocks: the channel is buffered. If the channel is full, increment a `dropped` counter and log a warning once a minute.
6. **Model name:** the response's `model` field, or else the endpoint's model.
7. **Status counting:**
   - a non-2xx upstream answer counts as a request and an error, with no tokens;
   - hub-side refusals (401, 404, 503 `endpoint_not_ready`) are not counted.

## 4. Storage (migration `0004_usage.sql`)

```sql
CREATE TABLE usage_hourly (
  hour              TEXT NOT NULL,   -- UTC, "2026-11-29T10:00:00Z"
  endpoint_id       TEXT NOT NULL,   -- no FK: usage outlives the endpoint
  endpoint_name     TEXT NOT NULL,
  cluster_id        TEXT NOT NULL,
  model             TEXT NOT NULL,
  user_id           TEXT NOT NULL,   -- no FK
  username          TEXT NOT NULL,   -- "<provider>:<username>" at the time
  token_id          TEXT NOT NULL,   -- "" for portal (session) calls
  requests          INTEGER NOT NULL,
  errors            INTEGER NOT NULL,
  unmetered         INTEGER NOT NULL,
  prompt_tokens     INTEGER NOT NULL,
  completion_tokens INTEGER NOT NULL,
  PRIMARY KEY (hour, endpoint_id, user_id, token_id, model)
);
CREATE INDEX usage_hourly_user ON usage_hourly(user_id, hour);
```

- The aggregator sums records in memory by that key. Every 10 s (`HUB_USAGE_FLUSH_INTERVAL`) it upserts the sums in one transaction (`ON CONFLICT DO UPDATE SET requests = requests + excluded.requests, ...`).
- It flushes once more on shutdown, before the store closes.
- A crash loses at most one interval. Document this.
- Keep everything for now: the size grows with endpoints × users × hours, which is tiny. Retention comes with phase 3.

## 5. Usage API (gpucloud-api types, release v0.7.0)

`GET /api/v1/usage`. Query parameters:

| Parameter | Meaning |
|---|---|
| `from`, `to` | RFC 3339 times, rounded to the hour. Default: the last 7 days. The range can't exceed 400 days. |
| `groupBy` | Comma list of `hour`, `day`, `endpoint`, `cluster`, `model`, `user`, `token`. Default: `day`. |
| `endpointId`, `clusterId`, `userId`, `model` | Filters. |

Response:

```json
{
  "from": "...",
  "to": "...",
  "rows": [
    { "day": "2026-11-29", "endpointId": "...", "endpointName": "...",
      "requests": 10, "errors": 0, "unmetered": 1,
      "promptTokens": 120, "completionTokens": 900, "totalTokens": 1020 }
  ],
  "totals": { "...": "same counters" }
}
```

- **Access** (added to the authz matrix test):
  - **viewer and operator:** their own usage only. `userId` is forced to themselves, and asking for another user is 403.
  - **admin:** everyone.
- `GET /api/v1/usage/export.csv` takes the same parameters and access rules. It returns one row per group.

## 6. Portal

- **Usage page:** a nav item for everyone.
  - Range picker: 24h, 7d, 30d or custom.
  - Three tiles: requests, input tokens and output tokens.
  - A stacked bar chart of input and output tokens per day, or per hour for 24h.
  - A table grouped by endpoint, model or user (admin only). Each row shows requests, errors, unmetered, input, output and total.
  - Admins can filter by user. A CSV download button.
- **Endpoint detail:** a Usage tab with the same tiles and chart, filtered to that endpoint.
- Refresh every 15 s while visible.

## 7. CLI

```
hubctl usage [--from 2026-11-01] [--to ...] [--by day|hour|endpoint|model|user|token|cluster] [--endpoint <id|cluster/name>] [--user <name>] [-o table|json|csv]
```

## 8. Tasks

| Task | Role chat | Repos | Content |
|---|---|---|---|
| U1 | Backend | gpucloud-api | Usage types and query validation; tag v0.7.0 |
| U2 | Backend | gpucloud-hub | `internal/meter` (request rewrite, JSON and SSE parsers, chunk dropping), proxy wiring, aggregator, migration 0004, flush on shutdown |
| U3 | Backend | gpucloud-hub | Usage API, CSV export, authz matrix |
| U4 | Agent engineer | gpucloud-agent | mockllm `stream_options.include_usage` |
| U5 | Backend | gpucloud-cli | `hubctl usage` |
| U6 | Frontend | gpucloud-portal | Usage page and endpoint Usage tab |
| U7 | Tester | gpucloud-platform | e2e metering checks (mock); llama.cpp check in e2e-llamacpp; docs and ADR pins (chart library) |

- **Order:** U1 → (U2, U4 in parallel) → U3 → (U5, U6 in parallel) → U7.

### 8.1 Acceptance

- Unit tests:
  - parsers for normal, SSE and split-across-reads events;
  - chunk dropping only when the client didn't ask;
  - body caps, unmetered cases, and the aggregator under `-race`.
- A streamed call still flushes token by token: an existing test keeps passing.
- e2e on kind:
  - three non-stream calls and two streamed calls to a mock endpoint;
  - `GET /api/v1/usage?groupBy=endpoint` matches the summed word counts exactly;
  - after a hub restart the numbers are unchanged;
  - a viewer sees only their own usage.
