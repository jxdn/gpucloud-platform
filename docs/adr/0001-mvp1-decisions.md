# ADR 0001: MVP-1 decisions

**Status:** accepted · **Date:** 2026-11-27

The decisions that shape MVP-1, collected in one place. The detailed reasoning lives in the specs.

## Architecture (spec 09 §2.3)

| ID | Decision |
|---|---|
| M1 | User auth per spec 10: provider framework, server-side sessions, API tokens, global roles (admin / operator / viewer) |
| M2 | Agent auth = per-cluster bearer token (random 32 bytes, stored as SHA-256) |
| M3 | HTTP + WebSocket + yamux tunnel instead of gRPC |
| M4 | SQLite (pure-Go driver) behind a `store` package; Postgres later |
| M5 | Hub renders plain Deployment + Service objects; agent applies them with server-side apply and label-based pruning |
| M6 | Inference exposed only through the hub proxy (`/ep/{id}/v1`, OpenAI-compatible) |
| M7 | Web terminal = PTY on the hub running restricted bash with only kubectl; admin-only because it is not a sandbox |
| M8 | kubectl through the hub uses Kubernetes impersonation; the agent has no cluster-admin |
| M9 | Go for all backend code; React + Vite + TypeScript for the portal |

## Product and project

| Decision | Detail |
|---|---|
| Name | Product display name **NUS-IT GPU Cloud**. Code names `hub`, `agent`, `hubctl`, `mockllm` stay until a technical name is chosen. Nothing is named `ngc` (NVIDIA's NGC CLI uses that name) |
| Auth for the start | **Static admin auth only**: local provider, admin password from `HUB_BOOTSTRAP_ADMIN_PASSWORD`. LDAP/AD (spec 10 AUTH-07..09) is deferred until MVP-1 is deployed; the provider interfaces stay so it slots in later |
| Repos | Six repos instead of a monorepo: gpucloud-api, -hub, -agent, -cli, -portal, -platform (spec 11) |
| Open source | Public repos on `github.com/jxdn`, Apache-2.0, public container images on GHCR |
| HTTPS | HTTPS in every environment, including local dev. A Caddy gateway terminates TLS (Let's Encrypt, an institutional certificate, or its own internal CA). Plain HTTP only inside Go tests (spec 11 §2.5) |
| Hardware | Build and test without GPUs first: mock runtime, then llama.cpp on CPU. GPUs only at staging |
