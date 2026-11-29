# 10: MVP-1 Auth Spec (local users + AD/LDAP framework)

**Audience:** the same implementing AI as doc 09.
**Status:** ready to implement. Nothing built yet.
**Relationship:** this document **amends** `09-mvp1-build-spec.md`. MVP-1 is no longer "no auth": it ships with standard authentication, a pluggable identity-provider framework, an AD/LDAP provider, roles, API tokens, and kubectl access governed by Kubernetes impersonation. Where 09 and 10 conflict, **10 wins**. Doc 09 has been updated to point here at every affected section.

---

## 0. Decisions

| ID | Decision | Why |
|---|---|---|
| A1 | **Auth lives inside the hub**, behind a small provider interface. No Keycloak/Dex dependency | One binary, nothing extra to run. The interface lets us add OIDC/SAML later, or put Dex/Keycloak behind the OIDC provider if a customer wants it |
| A2 | **Providers in MVP-1: `local` and `ldap`** (one `ldap` type covers Active Directory and OpenLDAP via config presets) | The two the human asked for. OIDC (Entra ID, Okta, Keycloak, Google) is designed for (§3.3) but not built |
| A3 | **Browser = server-side sessions** in an HttpOnly cookie. **Machines (CLI, kubectl, OpenAI clients) = personal API tokens** sent as `Authorization: Bearer` | Sessions are revocable instantly. Tokens work with every standard client, including `OPENAI_API_KEY` |
| A4 | **Three global roles: `admin`, `operator`, `viewer`** | Enough for a first product. Per-cluster or per-project permissions come with multi-tenancy |
| A5 | **LDAP users get their role from group membership** on every login, plus a periodic background sync | The directory stays the source of truth. Removing someone from the AD group removes their access |
| A6 | **kubectl through the hub uses Kubernetes impersonation.** The agent impersonates `hub:<provider>:<username>` in a role group (`hub:admins` / `hub:operators` / `hub:viewers`), and the cluster's own RBAC enforces it | The agent is no longer a cluster-admin proxy. Cluster audit logs show the real user |
| A7 | **Web terminal is admin-only in MVP-1** | The terminal runs restricted bash on the hub, which isn't a sandbox. Only admins, who already have full access, may use it. Per-user sandbox pods come later (§17) |
| A8 | **A local admin always exists** (break-glass) and can't be removed while it's the last enabled admin | If AD is down or misconfigured you can still get in |

### 0.1 New allowed dependencies (add to doc 09 §3 and ADR 0002)

| Purpose | Library |
|---|---|
| Password hashing | `golang.org/x/crypto/argon2` |
| LDAP client | `github.com/go-ldap/ldap/v3` |
| Login rate limiting | `golang.org/x/time/rate` |
| Hidden password prompt in CLI | `golang.org/x/term` |

---

## 1. Concepts

| Term | Meaning |
|---|---|
| **Provider** | A configured way to verify who someone is. Has an `id` (e.g. `local`, `corp-ad`), a `type` (`local`, `ldap`), and a display name shown on the login page |
| **Identity** | What a provider returns after a successful login: provider id, external id, username, email, display name, groups |
| **User** | Row in `users`, created on first login (LDAP) or by an admin (local). Holds the role and the disabled flag |
| **Session** | Browser login. Random ID in a cookie, stored hashed server-side, with idle and absolute expiry |
| **API token** | Long random secret for non-browser clients. Belongs to a user and acts with that user's current role. Stored hashed |
| **Role** | `admin`, `operator`, `user` or `viewer`. Global |

---

## 2. Roles and permissions

Enforce in **one place**: `authz.Can(user, action) bool`, called by a chi middleware per route (`requireRole(...)` or `requireAction(...)`). Handlers never check roles themselves.

| Action | viewer | user | operator | admin |
|---|:-:|:-:|:-:|:-:|
| View clusters, inference endpoints, events, runtimes | ✔ | | ✔ | ✔ |
| Call inference endpoints (`/ep/*`) | ✔ | ✔ | ✔ | ✔ |
| kubectl via `hubctl` / kubeconfig | ✔ (K8s `view`) | | ✔ (K8s `edit`) | ✔ (K8s `cluster-admin`) |
| GPU pods: see offers | ✔ | ✔ | ✔ | ✔ |
| GPU pods: create and manage own pods (spec 13) | | ✔ | ✔ | ✔ |
| Deploy / delete inference endpoints | | | ✔ | ✔ |
| Add / delete clusters, get install manifest | | | | ✔ |
| Web terminal | | | | ✔ |
| Manage users, reset passwords, view auth settings and provider status | | | | ✔ |
| Manage own API tokens, change own password (local users), own usage | ✔ | ✔ | ✔ | ✔ |

**`user`** (added 2026-11-29, spec 13 §1.1) is the end user: they run the apps the platform provides (GPU pod templates) and call models, but see no infrastructure. They get no kubectl (the hub answers 403 on `/k8s/*`) and see only their own pods' events. Roles are not a strict ladder: `user` can create pods, but sees less than `viewer`.

Kubernetes role mapping (bindings created by the agent install manifest, §9.3):

| Hub role | Impersonated group | Bound to ClusterRole | Scope |
|---|---|---|---|
| admin | `hub:admins` | `cluster-admin` | whole cluster (ClusterRoleBinding) |
| operator | `hub:operators` | `edit` | `hub-workloads` only (RoleBinding) |
| viewer | `hub:viewers` | `view` | `hub-workloads` only (RoleBinding) |

Clusters are shared by many users, so operators and viewers are limited to the `hub-workloads` namespace (human decision 2026-11-28). A cluster-wide `edit` would let an operator read the agent's token in `hub-system` and take over the cluster's tunnel. Per-user or per-team namespaces come later.

---

## 3. Provider framework

### 3.1 Interfaces (`internal/hub/auth/provider.go`)

```go
package auth

import (
	"context"
	"errors"
)

var (
	ErrInvalidCredentials = errors.New("invalid username or password") // never reveal which part was wrong
	ErrNoAccess           = errors.New("user has no hub role")         // authenticated but not mapped to a role
	ErrProviderDown       = errors.New("identity provider unavailable")
	ErrUserNotFound       = errors.New("user not found in provider")
)

type Identity struct {
	ProviderID  string
	ExternalID  string   // stable ID: objectGUID (AD), entryUUID (OpenLDAP), user ID (local)
	Username    string   // normalised lowercase
	Email       string
	DisplayName string
	Groups      []string // group DNs as returned by the directory (empty for local)
}

// Every provider.
type Provider interface {
	ID() string          // "local", "corp-ad"
	Type() string        // "local", "ldap" (later "oidc", "saml")
	DisplayName() string // shown on the login page
}

// Providers that check a username + password (local, ldap).
type PasswordProvider interface {
	Provider
	Authenticate(ctx context.Context, username, password string) (*Identity, error)
}

// Providers that can re-check a user without their password (ldap, via service account).
// Used by the background sync.
type SyncProvider interface {
	Provider
	Lookup(ctx context.Context, externalID string) (*Identity, error) // ErrUserNotFound if gone or disabled
}

// Future: browser-redirect providers (OIDC, SAML). Designed now, not implemented in MVP-1.
type RedirectProvider interface {
	Provider
	BeginLogin(ctx context.Context, state string) (redirectURL string, err error)
	CompleteLogin(ctx context.Context, callbackQuery map[string][]string) (*Identity, error)
}

// Turns an Identity into a role. Local users keep the role stored on the user row;
// LDAP users get it from group mappings.
type RoleMapper interface {
	RoleFor(id *Identity) (Role, error) // ErrNoAccess if no mapping matches and no default role
}
```

### 3.2 Registry and login flow (`internal/hub/auth/service.go`)

`auth.Service` holds the configured providers (built from `auth.yaml` at startup, §15) and implements:

```go
func (s *Service) Providers() []ProviderInfo                                   // for GET /api/v1/auth/providers
func (s *Service) LoginPassword(ctx, providerID, username, password, meta) (*User, error)
func (s *Service) Logout(ctx, sessionID) error
func (s *Service) AuthenticateRequest(r *http.Request) (*Principal, error)      // cookie or bearer token
```

```mermaid
sequenceDiagram
  participant B as Browser / hubctl
  participant H as Hub auth.Service
  participant P as Provider (local or ldap)
  participant DB as SQLite
  B->>H: POST /api/v1/auth/login {provider, username, password}
  H->>H: rate limit (username+IP, IP)
  H->>P: Authenticate(username, password)
  P-->>H: Identity (or ErrInvalidCredentials / ErrProviderDown)
  H->>H: RoleMapper.RoleFor(identity)
  H->>DB: upsert user (provider, external_id) → role, email, last_login
  alt user disabled or ErrNoAccess
    H-->>B: 403 (audit auth.login_denied)
  else ok
    H->>DB: create session (hash of random id)
    H-->>B: 200 {user} + Set-Cookie hub_session (or token for CLI flow)
  end
```

Rules:
- All credential failures return `401 {"error":"invalid username or password","code":"invalid_credentials"}`, whatever the cause (unknown user, wrong password, empty password).
- `ErrProviderDown` → `503 {"code":"provider_unavailable"}`. Log details server-side only.
- `ErrNoAccess` → `403 {"code":"no_access","error":"your account has no access to this hub; ask an administrator"}`.
- Disabled users → `403 {"code":"account_disabled"}`.
- Every outcome writes an event (§14). Failed attempts record the attempted username and IP, never the password.

### 3.3 Adding a provider later (OIDC example, not in MVP-1)
1. Implement `RedirectProvider` (authorization-code flow + PKCE, validate the ID token, read the groups claim).
2. Add `type: oidc` parsing in the config loader.
3. Add `GET /api/v1/auth/oidc/{providerId}/start` and `/callback` routes calling `BeginLogin` / `CompleteLogin`, then the same upsert + session code.
4. The login page shows a "Sign in with <DisplayName>" button for each redirect provider.

No other part of the hub changes. That's the point of the framework.

---

## 4. Local provider

### 4.1 Passwords
- Hash: **argon2id**, PHC string format `$argon2id$v=19$m=19456,t=2,p=1$<salt>$<hash>` (OWASP baseline). 16-byte salt from `crypto/rand`, 32-byte key. Verify with `subtle.ConstantTimeCompare`. Make the parameters constants so they can be raised later. Re-hash on login when stored parameters are weaker than current.
- Policy (NIST SP 800-63B style): **minimum 12 characters**, maximum 128, must not equal the username, no composition rules. Reject the 1,000 most common passwords (embed a list in `internal/hub/auth/commonpasswords.txt`).
- Unknown username: still run one argon2 verification against a fixed dummy hash, so timing doesn't reveal which usernames exist.

### 4.2 Bootstrap admin
On startup, if `users` has **no enabled local admin**:
- Create user `admin` (provider `local`, role `admin`).
- Password = `HUB_BOOTSTRAP_ADMIN_PASSWORD` if set (must meet the policy, else refuse to start; `must_change_password = 0` because the operator chose it), otherwise a generated 20-character password printed **once** to the log at WARN level: `bootstrap admin created: username=admin password=<...> (change it on first login)`, with `must_change_password = 1`.
- Emit event `auth.bootstrap_admin_created`.

### 4.3 Forced password change
While `must_change_password = 1`, `POST /api/v1/auth/token` refuses with `403 {"code":"password_change_required"}` (change it in the portal first), and the user's session can only call `GET /api/v1/auth/me`, `POST /api/v1/auth/password` and `POST /api/v1/auth/logout`. Everything else returns `403 {"code":"password_change_required"}`. The portal redirects to the change-password page.

### 4.4 Admin operations on local users
Create (username, display name, email, role, temporary password → `must_change_password = 1`), change role, disable/enable, reset password (returns a new temporary password once), delete.
**Last-admin guard:** refuse (409 `last_admin`) any change that would leave zero enabled **local** admins.

---

## 5. LDAP / Active Directory provider

### 5.1 Configuration (in `auth.yaml`, §15)

```yaml
providers:
  - id: corp-ad
    type: ldap
    displayName: "Corporate account (AD)"
    preset: active-directory          # active-directory | openldap | custom: fills defaults below
    url: ldaps://dc01.corp.example.com:636   # ldaps:// recommended; ldap:// requires startTLS: true
    startTLS: false
    insecureSkipVerify: false         # must stay false outside tests; startup warns loudly if true
    rootCAFile: /etc/hub/ad-ca.pem    # optional extra CA bundle
    timeout: 10s
    bindDN: "CN=svc-hub,OU=Service Accounts,DC=corp,DC=example,DC=com"
    bindPasswordEnv: HUB_LDAP_CORP_AD_BIND_PASSWORD   # secret comes from env, never the file
    userSearch:
      baseDN: "OU=Users,DC=corp,DC=example,DC=com"
      scope: sub                      # sub | one
      # {username} is replaced with the LDAP-escaped login name
      filter: "(&(objectClass=user)(|(sAMAccountName={username})(userPrincipalName={username}))(!(userAccountControl:1.2.840.113556.1.4.803:=2)))"
      usernameAttr: sAMAccountName
      emailAttr: mail
      displayNameAttr: displayName
      idAttr: objectGUID              # binary for AD: store as canonical GUID string
    groupSearch:
      mode: memberOf-nested           # memberOf | memberOf-nested | search
      # used only when mode: search
      baseDN: ""
      filter: ""                      # e.g. "(&(objectClass=groupOfNames)(member={userDN}))"
      nameAttr: cn
    roleMappings:                     # first match by highest role wins: admin > operator > viewer
      - group: "CN=Hub-Admins,OU=Groups,DC=corp,DC=example,DC=com"
        role: admin
      - group: "CN=Hub-Operators,OU=Groups,DC=corp,DC=example,DC=com"
        role: operator
      - group: "CN=Hub-Viewers,OU=Groups,DC=corp,DC=example,DC=com"
        role: viewer
    defaultRole: ""                   # "" = deny users matching no group; or "viewer"
    sync:
      interval: 15m                   # 0 disables background sync
```

**Presets** fill any field not set explicitly:

| Field | `active-directory` | `openldap` |
|---|---|---|
| `userSearch.filter` | the AD filter above (sAMAccountName or UPN, excludes disabled accounts) | `(&(objectClass=inetOrgPerson)(uid={username}))` |
| `usernameAttr` | `sAMAccountName` | `uid` |
| `emailAttr` / `displayNameAttr` | `mail` / `displayName` | `mail` / `cn` |
| `idAttr` | `objectGUID` | `entryUUID` |
| `groupSearch.mode` | `memberOf-nested` | `search` with filter `(&(objectClass=groupOfNames)(member={userDN}))` and `nameAttr: cn` |

### 5.2 Authenticate flow
1. **Reject empty passwords immediately** with `ErrInvalidCredentials`. Many directories treat a bind with a DN and empty password as an anonymous bind that "succeeds". This is the classic LDAP auth bypass.
2. Normalise the username: trim, lowercase. Reject over 256 characters or containing NUL.
3. Dial (`ldap.DialURL` with TLS config: min TLS 1.2, system roots + `rootCAFile`, `ServerName` from the URL host). If `startTLS`, call `StartTLS` before anything else. Set the connection timeout.
4. **Bind as the service account** (`bindDN`, password from env). Failure → `ErrProviderDown` (log the real error).
5. **Search the user**: the filter with `{username}` replaced by `ldap.EscapeFilter(username)`, size limit 2, requesting the attributes needed. **Exactly one** entry, otherwise `ErrInvalidCredentials`.
6. **Bind as the user** (entry DN + password) on the same connection. Bind error code `49` (invalid credentials) → `ErrInvalidCredentials`. Other errors → `ErrProviderDown`.
7. **Re-bind as the service account** and resolve groups (§5.3).
8. Build the `Identity`. `ExternalID`: for AD, convert the binary `objectGUID` to its canonical string form (mind the mixed-endian byte order of the first three groups). For OpenLDAP, use `entryUUID`. If `idAttr` is missing, fall back to the DN and log a warning.
9. Close the connection. MVP-1 opens one connection per login; no pool needed.

### 5.3 Group resolution modes

| Mode | How | Use for |
|---|---|---|
| `memberOf` | Read the `memberOf` attribute of the user entry | AD or OpenLDAP with the memberof overlay, direct groups only |
| `memberOf-nested` | Search `baseDN` = domain root for `(member:1.2.840.113556.1.4.1941:=<userDN>)` (AD's `LDAP_MATCHING_RULE_IN_CHAIN`), returning group DNs | **Active Directory** with nested groups (default) |
| `search` | Search `groupSearch.baseDN` with `groupSearch.filter` (`{userDN}` and `{username}` substituted, escaped) | OpenLDAP `groupOfNames` / `posixGroup` |

Group DN comparison with `roleMappings` is **case-insensitive and whitespace-normalised** (parse both with `ldap.ParseDN` and compare with `DN.EqualFold`). A mapping `group` may also be a plain CN (no `=`), which matches the group's `nameAttr` value case-insensitively.

### 5.4 Role mapping
`RoleFor`: collect the roles of all matching mappings, pick the highest (`admin > operator > viewer`). If none match: `defaultRole` if set, otherwise `ErrNoAccess`. The role is written to the user row on every login and sync. Admins **cannot** manually change an LDAP user's role in the UI (the directory is authoritative), but they **can** disable an LDAP user locally.

### 5.5 Background sync (`internal/hub/auth/sync.go`)
Every `sync.interval`, for each enabled user of this provider who has a live session or an unexpired API token:
- `Lookup(externalID)`: bind as the service account, search by `idAttr` (AD `objectGUID` needs the escaped binary form in the filter), apply the same disabled-account filter, resolve groups, map the role.
- Not found or disabled → set `disabled = 1`, revoke their sessions, keep tokens but they stop working (the middleware checks `disabled`). Emit `auth.user_deprovisioned`.
- Role changed → update it, emit `auth.role_changed`. If now `ErrNoAccess` → treat as deprovisioned.
- Provider unreachable → log and skip this cycle. **Never** disable users because the directory is down.

### 5.6 Diagnostics
- `hub auth test-ldap --provider corp-ad --username alice` (hub binary subcommand): prompts for the password, runs the full flow with verbose step-by-step output (connect, TLS, service bind, user search result DN, user bind, groups found, mapped role). Never prints passwords. This is the main tool for an admin setting up AD.
- `GET /api/v1/auth/providers/status` (admin): for each provider, the result of a service-account bind performed at most once per minute (`ok` / error message), plus the last sync time and outcome.

---

## 6. Sessions, cookies, CSRF

| Setting | Value |
|---|---|
| Session ID | 32 random bytes, base64url. Store **SHA-256** in `sessions.id_hash` |
| Cookie | `hub_session`, `HttpOnly`, `Path=/`, `SameSite=Lax`, `Secure` when `HUB_PUBLIC_URL` is `https` |
| Idle timeout | `HUB_SESSION_IDLE_TIMEOUT`, default `8h`, sliding (update `last_seen_at` at most once per minute) |
| Absolute timeout | `HUB_SESSION_MAX_AGE`, default `24h` |
| On login | Always create a new session ID (prevents session fixation) |
| On logout | Delete the session row, clear the cookie |
| On password change / disable / role change | Delete all of that user's sessions except the current one (password change) or all (disable) |
| Cleanup | Background job every 10 min deletes expired sessions |

**CSRF protection** (cookie-authenticated requests only; bearer-token requests are exempt because browsers don't attach them automatically):
- For `POST`, `PUT`, `PATCH`, `DELETE`: require the `Origin` header to equal the origin of `HUB_PUBLIC_URL`. If `Origin` is absent, require `Sec-Fetch-Site: same-origin`. Otherwise `403 {"code":"csrf"}`.
- **WebSocket upgrades** (`/api/v1/clusters/{id}/shell`): same `Origin` check, which prevents cross-site WebSocket hijacking.

---

## 7. API tokens

- Format: `hub_pat_` + 40 random base62 characters. Store `prefix` (first 12 chars after `hub_pat_`, for display) and SHA-256 hash.
- Fields: name (required, unique per user), optional `expiresAt` (default **90 days**, max 1 year, or no expiry only if the admin setting `HUB_TOKEN_ALLOW_NO_EXPIRY=true`), `lastUsedAt` (updated at most once per minute).
- A token acts with the owner's **current** role. Disabled owner → token rejected (`401`).
- Shown **once** at creation. Users list/revoke their own tokens. Admins can list and revoke anyone's.
- **Per-user cap:** at most **50** active tokens per user (non-ephemeral and unexpired; a hub constant). Creating one more, through `POST /api/v1/tokens` or `POST /api/v1/auth/token` (`hubctl login`), answers `409 {"code":"conflict"}` telling the user to revoke an old token first. Ephemeral web-shell tokens (§9.4) and expired tokens don't count.
- Accepted on: `/api/v1/*`, `/k8s/*`, `/ep/*`, as `Authorization: Bearer hub_pat_...`. OpenAI SDK clients work by setting `api_key="hub_pat_..."`.

---

## 8. Request authentication middleware

Order in the router: request ID → access log → recover → **authenticate** → **CSRF** → **authorize (per route)**.

| Path | Accepted credentials | Unauthenticated result |
|---|---|---|
| `/healthz`, `/readyz` | none (public) | n/a |
| `GET /api/v1/auth/providers`, `POST /api/v1/auth/login`, `POST /api/v1/auth/token` | none (public, rate-limited) | n/a |
| `GET /api/v1/clusters/{id}/install.yaml?token=` | the cluster's **agent token** in the query (unchanged from 09) | `403` |
| `/agent/v1/*` | agent bearer token + `X-Hub-Cluster-ID` (unchanged from 09) | `401` |
| other `/api/v1/*` | session cookie **or** bearer API token | `401 {"code":"unauthenticated"}` |
| `/k8s/{clusterId}/*` | bearer API token (kubectl). Session cookie is **not** accepted | `401` in Kubernetes `Status` JSON format so kubectl prints it nicely |
| `/ep/{endpointId}/*` | bearer API token or session cookie (for the portal "Try it") | `401` in OpenAI error format `{"error":{"message":"...","type":"invalid_request_error","code":"invalid_api_key"}}` |
| portal static files (`/*`) | none. The SPA calls `/api/v1/auth/me` and shows the login page on 401 | n/a |

`Principal` placed in the request context: `{UserID, Username, ProviderID, Role, AuthMethod: "session"|"token", TokenID?}`.

**Rate limiting** (`golang.org/x/time/rate`, in memory): login and token creation are limited to 5/min per (username, IP) and 30/min per IP. Exceeding returns `429` with `Retry-After`. Add a 200–400 ms random delay on failed logins.

---

## 9. kubectl authorization via impersonation

### 9.1 Hub side (`/k8s/{clusterId}/*`, replaces doc 09 §7.3 step 2)
1. Authenticate the bearer token → principal.
2. **Remove** from the incoming request: `Authorization`, every `Impersonate-*` header, and every `X-Hub-Identity-*` header.
3. Add:
   - `X-Hub-Identity-User: hub:<providerId>:<username>`
   - `X-Hub-Identity-Group: hub:admins` | `hub:operators` | `hub:viewers` (from the role)
4. Forward through the tunnel as before. Write a `k8s.request` event for mutating verbs (`POST`, `PUT`, `PATCH`, `DELETE`) and for `exec` / `attach` / `port-forward` upgrades: user, cluster, method, path. Don't log GETs (too noisy; the cluster audit log has them).

### 9.2 Agent side (`/k8s/*` handler, replaces doc 09 §9.7 first bullet)
1. Read `X-Hub-Identity-User` and `X-Hub-Identity-Group`. **If either is missing → `403`.** Never proxy a request with the agent's own ServiceAccount privileges.
2. Validate: user matches `^hub:[a-z0-9-]+:[^,\s]{1,256}$`, and group is **exactly one of** `hub:admins`, `hub:operators`, `hub:viewers`. Anything else → `403`. This guards against escalation even if the hub were buggy, e.g. it can never impersonate `system:masters`.
3. Delete any `Impersonate-*` headers, then set `Impersonate-User` and `Impersonate-Group` from the validated values. Delete the `X-Hub-Identity-*` headers.
4. Proxy as before (upgrade-aware). Impersonation applies to upgraded requests too (exec, attach, port-forward).

### 9.3 Install manifest changes (replaces doc 09 §9.9 item 3)
Remove the agent's `cluster-admin` binding. Instead render:

- `ClusterRole hub-agent`:
  - `impersonate` on `users` and `groups` (core API group). Optionally restrict groups with `resourceNames: ["hub:admins","hub:operators","hub:viewers"]`. Users can't be restricted by name because usernames are dynamic; the agent-side validation (§9.2) is the guard.
  - `get`, `list`, `watch` on `nodes` (status: node count, GPUs).
  - `get` on `/version` via `nonResourceURLs: ["/version", "/api", "/apis", "/apis/*"]` (discovery).
- `ClusterRoleBinding hub-agent` → SA `hub-system/hub-agent`.
- `Role hub-agent-workloads` in `hub-workloads`: all verbs on `deployments` (apps) and `services`; `get`/`list`/`watch` on `pods` and `pods/log`; `get`/`list`/`watch` on `events`.
- `RoleBinding hub-agent-workloads` → SA.
- Role group bindings: `ClusterRoleBinding hub-admins` (Group `hub:admins` → `cluster-admin`); `RoleBinding hub-operators` in `hub-workloads` (Group `hub:operators` → ClusterRole `edit`); `RoleBinding hub-viewers` in `hub-workloads` (Group `hub:viewers` → ClusterRole `view`). No hub group other than `hub:admins` is bound cluster-wide.

Update the install golden file accordingly.

> Note: operators and viewers see only `hub-workloads` (no nodes, no cluster-scoped resources, no other namespaces), so `kubectl get pods -A` is Forbidden for them; `hubctl kubeconfig` sets `hub-workloads` as the context's default namespace. The e2e suite checks that an operator gets Forbidden on `kubectl -n hub-system get secret hub-agent`.

### 9.4 Web terminal (replaces doc 09 §10 steps 1–2)
- Route requires role **admin** (plus the CSRF Origin check).
- On session start, create an API token for the admin named `web-shell-<shortid>`, expiring in 1 hour, flagged `ephemeral = 1`. Write it into the shell kubeconfig as `users: [{name: hub, user: {token: <token>}}]` and reference it from the context. Delete the token when the shell ends. Ephemeral tokens are hidden from the user's token list.

---

## 10. Data model additions (`migrations/0002_auth.sql`)

```sql
CREATE TABLE users (
  id                    TEXT PRIMARY KEY,           -- "u-" + 10 base32
  provider_id           TEXT NOT NULL,              -- "local", "corp-ad"
  external_id           TEXT NOT NULL,              -- local: same as id; ldap: GUID/entryUUID
  username              TEXT NOT NULL,              -- normalised lowercase
  email                 TEXT NOT NULL DEFAULT '',
  display_name          TEXT NOT NULL DEFAULT '',
  role                  TEXT NOT NULL,              -- admin | operator | viewer
  password_hash         TEXT,                       -- local only
  must_change_password  INTEGER NOT NULL DEFAULT 0,
  disabled              INTEGER NOT NULL DEFAULT 0,
  last_login_at         TEXT,
  last_synced_at        TEXT,
  created_at            TEXT NOT NULL,
  updated_at            TEXT NOT NULL,
  UNIQUE (provider_id, external_id),
  UNIQUE (provider_id, username)
);

CREATE TABLE sessions (
  id_hash       TEXT PRIMARY KEY,
  user_id       TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  created_at    TEXT NOT NULL,
  last_seen_at  TEXT NOT NULL,
  expires_at    TEXT NOT NULL,                      -- absolute expiry
  ip            TEXT NOT NULL DEFAULT '',
  user_agent    TEXT NOT NULL DEFAULT ''
);
CREATE INDEX sessions_user ON sessions(user_id);

CREATE TABLE api_tokens (
  id            TEXT PRIMARY KEY,                   -- "t-" + 10 base32
  user_id       TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name          TEXT NOT NULL,
  prefix        TEXT NOT NULL,
  token_hash    TEXT NOT NULL UNIQUE,
  ephemeral     INTEGER NOT NULL DEFAULT 0,
  expires_at    TEXT,
  last_used_at  TEXT,
  created_at    TEXT NOT NULL,
  UNIQUE (user_id, name)
);

ALTER TABLE events ADD COLUMN actor TEXT NOT NULL DEFAULT '';   -- "local:admin", "corp-ad:alice", "agent:c-...", "system"
ALTER TABLE events ADD COLUMN ip TEXT NOT NULL DEFAULT '';
```

---

## 11. API additions

New shared types in `pkg/api/types.go`:

```go
type Role string
const (
	RoleAdmin    Role = "admin"
	RoleOperator Role = "operator"
	RoleViewer   Role = "viewer"
)

type User struct {
	ID                 string     `json:"id"`
	ProviderID         string     `json:"providerId"`
	Username           string     `json:"username"`
	Email              string     `json:"email,omitempty"`
	DisplayName        string     `json:"displayName,omitempty"`
	Role               Role       `json:"role"`
	MustChangePassword bool       `json:"mustChangePassword"`
	Disabled           bool       `json:"disabled"`
	LastLoginAt        *time.Time `json:"lastLoginAt,omitempty"`
	CreatedAt          time.Time  `json:"createdAt"`
}

type ProviderInfo struct {
	ID          string `json:"id"`
	Type        string `json:"type"` // "local" | "ldap"
	DisplayName string `json:"displayName"`
}

type LoginRequest struct {
	Provider string `json:"provider"`
	Username string `json:"username"`
	Password string `json:"password"`
}

type CreateTokenWithPasswordRequest struct { // for hubctl login
	LoginRequest
	TokenName string `json:"tokenName"`
	ExpiresIn string `json:"expiresIn,omitempty"` // Go duration, default "720h"
}

type ChangePasswordRequest struct {
	CurrentPassword string `json:"currentPassword"`
	NewPassword     string `json:"newPassword"`
}

type APIToken struct {
	ID         string     `json:"id"`
	Name       string     `json:"name"`
	Prefix     string     `json:"prefix"`
	ExpiresAt  *time.Time `json:"expiresAt,omitempty"`
	LastUsedAt *time.Time `json:"lastUsedAt,omitempty"`
	CreatedAt  time.Time  `json:"createdAt"`
	UserID     string     `json:"userId,omitempty"` // admin listing only
}

type CreateTokenRequest struct {
	Name      string `json:"name"`
	ExpiresIn string `json:"expiresIn,omitempty"`
}

type CreateTokenResponse struct {
	Token  APIToken `json:"token"`
	Secret string   `json:"secret"` // shown once
}

type CreateUserRequest struct { // local users only
	Username          string `json:"username"`
	DisplayName       string `json:"displayName,omitempty"`
	Email             string `json:"email,omitempty"`
	Role              Role   `json:"role"`
	TemporaryPassword string `json:"temporaryPassword,omitempty"` // empty = generate
}

type UpdateUserRequest struct {
	Role     *Role `json:"role,omitempty"` // rejected for non-local users
	Disabled *bool `json:"disabled,omitempty"`
}
```

Routes:

| Method | Path | Auth | Purpose |
|---|---|---|---|
| GET | `/api/v1/auth/providers` | public | `[]ProviderInfo` for the login page |
| POST | `/api/v1/auth/login` | public | `LoginRequest` → `200 {user}` + cookie |
| POST | `/api/v1/auth/token` | public | `CreateTokenWithPasswordRequest` → `201 CreateTokenResponse` (no cookie). Used by `hubctl login` |
| POST | `/api/v1/auth/logout` | session | `204`, clears cookie |
| GET | `/api/v1/auth/me` | any | `User` |
| POST | `/api/v1/auth/password` | session, local users | `ChangePasswordRequest` → `204`. Clears `must_change_password` |
| GET | `/api/v1/auth/providers/status` | admin | provider health + last sync |
| GET / POST | `/api/v1/tokens` | any | list own / create (`CreateTokenRequest` → `CreateTokenResponse`) |
| DELETE | `/api/v1/tokens/{id}` | owner or admin | revoke |
| GET | `/api/v1/admin/tokens` | admin | all non-ephemeral tokens |
| GET / POST | `/api/v1/users` | admin | list all users / create a local user (returns the user + temporary password once) |
| PATCH | `/api/v1/users/{id}` | admin | `UpdateUserRequest`. Last-admin guard |
| POST | `/api/v1/users/{id}/reset-password` | admin, local users | `{temporaryPassword}` once |
| DELETE | `/api/v1/users/{id}` | admin | last-admin guard. Deletes their sessions and tokens |

Existing doc 09 routes get role requirements per §2 (e.g. `POST /api/v1/clusters` → admin, `POST /api/v1/inference` → operator).

---

## 12. CLI changes (`hubctl`)

| Command | Behaviour |
|---|---|
| `hubctl login [--provider id] [--username u] [--password-stdin]` | Lists providers if `--provider` is omitted and more than one exists. Prompts for the password with `x/term` (hidden). Calls `POST /api/v1/auth/token` with name `hubctl@<hostname>`, 30-day expiry. Saves `{hub, token}` to `~/.config/hubctl/config.json` with mode `0600` |
| `hubctl logout` | Revokes the saved token (`DELETE /api/v1/tokens/{id}`) and deletes the config file |
| `hubctl whoami` | `GET /api/v1/auth/me` |
| `hubctl token create <name> [--expires 720h]` / `list` / `revoke <id>` | Manage personal tokens |
| `hubctl user list` / `add <username> --role r` / `set-role` / `disable` / `enable` / `reset-password` / `delete` | Admin user management |
| `hubctl kubeconfig <cluster>` | Now includes `users: [{name: hub, user: {token: <saved token>}}]`. Add `--token <value>` to embed a different token |
| `hubctl kubectl <cluster> -- ...` | Uses the saved token |

Precedence for credentials: `--token` flag > `HUB_TOKEN` env > config file. Every command except `login` fails with `not logged in: run hubctl login` when no token is found.

---

## 13. Portal changes

| Route / element | Behaviour |
|---|---|
| `/login` | Provider select (hidden if only one), username, password, Sign in. Errors shown inline using the API `code` (invalid credentials, no access, disabled, provider unavailable, rate limited). Redirect to the original page after login |
| `/change-password` | Shown automatically when `mustChangePassword`. Current + new + confirm, with the policy hint |
| Global 401 handling | The API client redirects to `/login?next=<path>` on any 401 |
| Top bar | User menu: display name, role badge, provider, "API tokens", "Change password" (local users only), "Sign out". Remove the "No authentication" badge from doc 09 |
| `/settings/tokens` | List own tokens (name, prefix, created, expires, last used), create (show secret once with copy button and a "you won't see this again" warning), revoke |
| `/admin/users` (admin) | Table: username, provider, role, status, last login. Create local user dialog (shows the temporary password once), change role (disabled for LDAP users with tooltip "role comes from directory groups"), disable/enable, reset password (local), delete. Last-admin errors shown clearly |
| `/admin/auth` (admin) | Read-only: configured providers, type, health status, last sync result, and the role mappings (group DN → role). Text explaining that config lives in `auth.yaml`, plus the `hub auth test-ldap` command |
| Role-aware UI | Hide or disable actions the user can't perform (Add cluster: admin; Deploy/Delete inference: operator+; Terminal tab: admin; Admin menu: admin). The backend still enforces everything |
| Try it (inference) | Uses the session cookie (`credentials: "same-origin"`). The curl example uses `Authorization: Bearer $HUB_TOKEN` with a link to create a token |

---

## 14. Events / audit additions

All events now carry `actor` and `ip`. New types:
`auth.login_succeeded`, `auth.login_failed` (message includes the attempted username + provider; never the password), `auth.login_denied` (no access / disabled), `auth.logout`, `auth.password_changed`, `auth.bootstrap_admin_created`, `auth.user_created`, `auth.user_updated`, `auth.user_deleted`, `auth.password_reset`, `auth.role_changed`, `auth.user_deprovisioned`, `auth.token_created`, `auth.token_revoked`, `auth.provider_unavailable` (at most once per 10 min per provider), `k8s.request` (§9.1).

The Events page gets an Actor column and a filter by actor and type. Viewers and operators see cluster and endpoint events; `auth.*` events are admin-only.

---

## 15. Configuration

New hub env vars:

| Var | Default | Meaning |
|---|---|---|
| `HUB_AUTH_CONFIG` | empty | Path to `auth.yaml`. Empty = only the local provider |
| `HUB_BOOTSTRAP_ADMIN_PASSWORD` | empty | See §4.2 |
| `HUB_SESSION_IDLE_TIMEOUT` | `8h` | |
| `HUB_SESSION_MAX_AGE` | `24h` | |
| `HUB_TOKEN_DEFAULT_TTL` | `2160h` (90 d) | |
| `HUB_TOKEN_MAX_TTL` | `8760h` (1 y) | |
| `HUB_TOKEN_ALLOW_NO_EXPIRY` | `false` | |
| `HUB_LOCAL_LOGIN_ENABLED` | `true` | Set `false` to hide local login from the page once LDAP works. The break-glass admin can still log in via `/login?provider=local` |
| `HUB_TRUSTED_PROXIES` | empty | Comma-separated IPs or CIDRs of proxies (the gateway) whose `X-Forwarded-For` is trusted. The client IP for events and login rate limits is the TCP peer, or, when the peer is trusted, the right-most `X-Forwarded-For` entry that is not a trusted proxy. Compose and `dev-up.sh` set it to the gateway's network (T24) |
| `HUB_LDAP_<ID>_BIND_PASSWORD` | n/a | Referenced by `bindPasswordEnv` |

`auth.yaml` full shape:
```yaml
providers:
  - id: local
    type: local
    displayName: "Local account"
  - id: corp-ad
    type: ldap
    ...            # §5.1
```
If `auth.yaml` omits `local`, the hub adds it anyway (break-glass, A8). Validate the whole file at startup and **refuse to start** on errors, printing every problem: unknown keys, duplicate ids, missing bind password env, invalid DN syntax, unknown role, `ldap://` without `startTLS`, `insecureSkipVerify: true` without `HUB_ALLOW_INSECURE_LDAP=true`.

---

## 16. Security checklist (must all pass before MVP-1 is called done)

- [ ] Empty-password LDAP bind rejected (test exists)
- [ ] LDAP filter injection impossible: usernames like `*`, `admin)(|(uid=*`, `\00` are escaped; tests prove they match nothing
- [ ] TLS verified for LDAP by default; ldap:// without StartTLS refused
- [ ] Same error for unknown user and wrong password; dummy hash timing for unknown local users
- [ ] Rate limits on login and token creation
- [ ] Session cookie HttpOnly, SameSite=Lax, Secure on https; new session ID on login
- [ ] CSRF Origin check on cookie-authenticated mutations and the shell WebSocket
- [ ] Passwords, session IDs, API tokens and the bind password are never logged (add a test that greps captured logs during the auth test suite)
- [ ] Tokens and sessions stored hashed only
- [ ] Disabled users rejected on every request (sessions and tokens)
- [ ] Agent refuses `/k8s` requests without hub identity headers, and refuses any group outside the three hub groups
- [ ] Agent SA no longer has cluster-admin
- [ ] Web terminal admin-only
- [ ] Last-admin guard
- [ ] Every authz rule in §2 covered by a table-driven test that calls each route as anonymous, viewer, operator and admin (generate the cases from the route table)

---

## 17. Tasks (insert into doc 09 §12)

> **Human decision 2026-11-27: start with static admin auth.** Build AUTH-01..06, AUTH-10 and AUTH-11 (without the LDAP parts) for MVP-1, using only the local provider with the admin password from `HUB_BOOTSTRAP_ADMIN_PASSWORD`. **AUTH-07..09 (LDAP/AD) are deferred** until MVP-1 is deployed. Keep the provider interfaces from §3 so LDAP slots in later without rework.

Order (mirrored in doc 09 §12): **AUTH-01..AUTH-05 go right after T05** (before connectivity), because every later handler needs the middleware. **AUTH-06 goes after T08**, once the tunnel and kube proxy exist. The `hubctl` auth commands (§12) are built as part of **T09**. **AUTH-07..AUTH-09 (LDAP) go after T17.** **AUTH-10 (portal) goes after T22.** **AUTH-11 goes after T24.** Commit messages: `AUTH-03: sessions and middleware`.

**AUTH-01: Auth types, store, migration**
- `pkg/api` auth types (§11), migration `0002_auth.sql`, store functions for users, sessions, tokens, events actor/ip.
- Accept: store tests for the unique constraints, cascades, token lookup by hash, and session expiry queries.

**AUTH-02: Provider framework + local provider**
- `internal/hub/auth/{provider,service,local,password,roles}.go`, common-password list, bootstrap admin.
- Accept: argon2id round trip and parameter upgrade, policy tests, dummy-hash path, bootstrap creates the admin once (idempotent across restarts), `HUB_BOOTSTRAP_ADMIN_PASSWORD` honoured and validated.

**AUTH-03: Sessions, tokens, middleware, CSRF, rate limiting**
- Cookie handling, `AuthenticateRequest`, `requireRole`, CSRF middleware, rate limiter, forced password change gate.
- Accept: tests for expiry (idle and absolute), revoke on disable, bearer vs cookie, CSRF (missing/foreign Origin rejected, same origin accepted, bearer exempt), rate limit returns 429, `must_change_password` gate.

**AUTH-04: Auth + user + token APIs**
- Routes in §11.
- Accept: API tests for login success/failure codes, the token-with-password flow, logout, me, change password (wrong current → 401, policy errors → 400), user CRUD with the last-admin guard, token create/list/revoke, admin token listing.

**AUTH-05: Protect existing routes + authz matrix test**
- Apply §2 to all doc 09 routes. Events get actor/ip.
- Accept: the generated anonymous/viewer/operator/admin matrix test passes for every route.

**AUTH-06: Impersonation (hub + agent + install manifest)**
- §9.1–9.3. Update the install golden file. Update the tunnel integration test: requests without identity headers are rejected by the agent, valid identity sets the correct `Impersonate-*` headers (assert on a fake apiserver backend), forbidden groups are rejected, client-supplied `Impersonate-*` is stripped by the hub.
- Accept: those tests pass. (The real RBAC check happens in e2e, AUTH-11.)

**AUTH-07: LDAP provider**
- `internal/hub/auth/ldap/{config,presets,provider,groups,guid}.go`. Wrap `*ldap.Conn` in a small interface so unit tests can use a fake.
- Accept (unit, fake directory): presets fill defaults; empty password rejected without contacting the server; escaping tests; exactly-one-entry rule; bind code 49 → invalid credentials; service bind failure → provider down; each group mode; DN case-insensitive matching; CN-only mapping; highest role wins; defaultRole vs `ErrNoAccess`; AD `objectGUID` conversion against a known vector.

**AUTH-08: LDAP integration test + test-ldap command**
- Docker-based test behind build tag `ldapintegration`, using a pinned, maintained OpenLDAP image (choose one and record it in ADR 0002) seeded from `test/ldap/seed.ldif` with users `alice` (Hub-Admins), `bob` (Hub-Operators via a nested group, if the server supports it; otherwise direct), `carol` (no hub group), `dave` (disabled or removed for the sync test). Run in CI as a separate job.
- `hub auth test-ldap` subcommand.
- Accept: alice → admin, bob → operator, carol → `no_access` (or viewer with `defaultRole`), wrong password → invalid credentials, TLS-required behaviour verified (`ldaps://` with the test CA).
- Optional, manual: validate against a real AD or a Samba AD DC container with the `active-directory` preset. Document the result in `docs/adr/0003-ad-validation.md`.

**AUTH-09: Background sync**
- `sync.go` + provider status endpoint.
- Accept: with the fake directory, removing a user's group demotes or deprovisions them on the next cycle, deletes sessions and blocks tokens, and a provider outage changes nothing.

**AUTH-10: Portal auth**
- Login, change password, user menu, tokens page, admin users page, admin auth page, role-aware UI, 401 redirect, Try it with cookie.
- Accept: manual checklist in the PR (bootstrap admin login → forced password change → create operator and viewer → each sees only the allowed actions → token create/revoke → LDAP user login when configured).

**AUTH-11: e2e updates** (extends doc 09 §11.4 and T24)
- `dev-up.sh` sets `HUB_BOOTSTRAP_ADMIN_PASSWORD` to a generated value saved in `.dev/admin-password`.
- `e2e.sh` additions: anonymous `GET /api/v1/clusters` → 401; `hubctl login --password-stdin` as admin (no forced change because the password came from the env var, §4.2); admin creates `viewer1` and `operator1` (logging in and changing their temporary passwords via the API); viewer cannot deploy (403); viewer `hubctl kubectl get pods -n hub-workloads` works but `kubectl create deployment` is **Forbidden (from Kubernetes)**; operator can deploy; `/ep` without a token → 401 in OpenAI format, with a token → 200; the web shell as viewer → rejected, as admin → works.
- New `scripts/e2e-ldap.sh` (also in CI): starts the OpenLDAP container on the `kind` network, starts the hub with an `auth.yaml` pointing at it, then logs in as alice/bob/carol and checks roles and kubectl permissions.
- Accept: `make demo` and `make demo-ldap` green.

---

## 18. Future (not MVP-1)

1. **OIDC provider** (Entra ID, Okta, Google, Keycloak) via `RedirectProvider`. Groups claim → role mappings, same as LDAP.
2. **SAML** for enterprises without OIDC.
3. **MFA (TOTP)** for local users, enforced for local admins.
4. **SCIM** provisioning from Entra/Okta.
5. **Per-cluster and per-project permissions** (needs an org/project model), likely backed by OpenFGA.
6. **Per-user sandbox pods for the web terminal**, so non-admins can use it safely.
7. **Kubernetes OIDC-native kubeconfig** (exec credential plugin with short-lived tokens instead of long-lived API tokens).
