# ADR 0004: Add-ons: reuse open source

**Status:** accepted · **Date:** 2026-11-29 (spec 12, L6)

## Context

The user asked for a modular platform: when we need a feature, install an open-source component rather than build it.
The first such feature is token metering (spec 12). LiteLLM already counts tokens per user, key and model, and later
does budgets, rate limits, prices and routing to external providers. Building that into the hub would mean writing and
maintaining all of it ourselves.

## Decision

**The hub stays the control plane** (clusters, users, auth, tokens, endpoints). Features that open source already does
well come as **add-ons**. An add-on is four things:

| Part | Where | Rule |
|---|---|---|
| Pinned images | `versions.env`, ADR 0002, repeated in `deploy/compose/compose.yaml` | tag@digest, at least two weeks old (ADR 0002) |
| A compose profile | `deploy/compose/compose.yaml`, named after the add-on | Internal only: no published ports and no gateway route unless a spec says otherwise. Health checks, `cap_drop: [ALL]` (add back only what the image needs), named volumes for its data |
| A hub integration package | `internal/<add-on>` in gpucloud-hub | Behind one config variable: empty means off, and **with the add-on off the hub behaves exactly as before**. The hub's auth stays the only front door; the add-on's own credentials never leave the hub |
| A doc page | a section in `docs/install.md` | What it does, how to turn it off, how to back up its data, how admins reach its own UI if it has one |

Turning one on or off:
- `deploy/install.sh` sets `COMPOSE_PROFILES` in `.env` (on by default or not, per the add-on's spec; a `--no-<add-on>` or
  `--<add-on>` flag changes it) and the hub's config variable. Turning it off stops its containers and keeps its data.
- `deploy/compose/up.sh` generates the add-on's secrets **once** into `.env.<add-on>` (and the hub's into `.env.hub`),
  mode 0600, and never replaces them.
- `scripts/dev-up.sh` and the CI e2e job run with it on; the e2e checks run with it on and off.

### LiteLLM, the first add-on

Profile `litellm`: the LiteLLM proxy (`ghcr.io/berriai/litellm-database`) and Postgres (`litellm-db`, volume
`litellm-db-data`); secrets in `.env.litellm`; the hub's `HUB_LITELLM_URL`. It is on by default.

**Licence boundary.** LiteLLM is MIT licensed, except its `enterprise/` code, which needs a commercial LiteLLM
Enterprise licence key (`LITELLM_LICENSE`). The image contains that code, but it stays inactive without a key, and we
never set one. We use only MIT features. Features that need the licence are **never used without the user's
decision**, for example:
- tag-based budgets and global spend reports;
- per-model budgets on a key;
- key rotation;
- the audit log;
- SSO for its admin UI beyond 5 users.

When a spec proposes one of them, it says so, and the user decides (buy a licence, build it in the hub, or go without).

## How to add the next add-on

1. **Check the licence.** It must be OSI-approved (MIT, Apache-2.0, BSD, MPL; AGPL only after the user decides). Write
   down which features sit behind a commercial licence, as above.
2. **Spec it** (like spec 12): what the hub does with it, what stays the same when it's off, the config variable, the
   secrets, and the e2e checks.
3. **Pin** its images (ADR 0002 rows plus `versions.env`).
4. **Add the compose profile**, with no published ports, health checks, reduced capabilities and named volumes. Check
   `docker compose config` with the profile on and off: with it off, the stack must resolve exactly as before.
5. **Generate its secrets in `up.sh`**, once, only when its profile is on.
6. **Wire `install.sh`**: profile in `COMPOSE_PROFILES`, the flag, the hub variable, the summary line, and waiting for
   its health check.
7. **Write the hub package** behind its config variable, with unit tests against a fake and an integration test against
   the pinned image.
8. **Document it** in `docs/install.md` (what, turn off, backup, admin access) and run e2e with it on and off.

## Consequences

- Features arrive faster and with less code to maintain. The cost is more containers on the hub machine (LiteLLM and
  Postgres use about 700 MB of memory and 1.5 GB of images) and upstream releases to follow.
- The add-on's database is a second thing to back up (`docs/install.md` §9).
- Each add-on stays replaceable: the hub talks to it through one package, so swapping it later touches that package
  and the compose profile, not the rest of the hub.
