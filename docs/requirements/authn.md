# Design — bearer-token authn as defence-in-depth for the MCP endpoint

**Renamed** from `oab-instance-mcp` to `oab-computer` in 0.12.0 (the product name is OpenAB Computer). This is a dated record: paths, unit, label and artifact names below are the 0.8–0.11 names (`oab-instance-mcp`, `dev.openab.instance-mcp`, `oab-pw-mcp.service`).

> Recorded 2026-09-23. Implements the "two callers, two trust levels, one daemon"
> constraint from [`connect-closed-loop.md`](connect-closed-loop.md), first slice: add a
> shared bearer token so a leaked tailnet credential alone cannot reach the agent.

## Problem

`oab-instance-mcp` runs on the Mac bound to loopback; `tailscale serve --https=8444` terminates
TLS and injects `Tailscale-User-Login`, and `AuthPolicy` checks it against
`--allow-login <owner-login>`. Today that is the *only* control (no `--token` in the
deployed LaunchAgent). OpenAB Connect's `MacAgentClient` connects straight to
`https://<host>.<tailnet>.ts.net:8444/mcp` and sends **no** `Authorization` header — its own
comment states "nothing here is a secret — auth is the caller's Tailscale identity".

### Threat: a leaked tailnet credential is sufficient

`Tailscale-User-Login` reflects the **login identity of the connecting node**, authenticated by the
Tailscale control plane and un-spoofable by the HTTP client (`tailscale serve` overwrites any
client-supplied header — verified). But that identity is only as strong as tailnet
enrolment:

- An **ephemeral auth key** (`tskey-auth-…`) that leaks lets anyone `tailscale up --authkey`
  a node into the tailnet.
- If that key is **user-owned** (issued under the owner's login), the enrolled node presents
  `Tailscale-User-Login: <owner-login>`, passes `--allow-login`, and reaches the full
  `exec` shell. (A **tagged** key — `tag:…` — has no user login and would be denied, but we
  cannot assume every enrolment path is tagged.)

So the entire trust of the MCP endpoint currently rests on "the tailnet key never leaks and
node identity is always what we expect". That is a single point of failure for a full shell.

## Decision

Add a **shared bearer token** as a second, independent factor, `AND`-combined with the
existing Tailscale login check. `AuthPolicy.decide` already implements AND semantics (both a
configured token and a configured login must pass); we simply start configuring both.

- Normal operation: request must (a) arrive with an allow-listed `Tailscale-User-Login`
  **and** (b) carry `Authorization: Bearer <token>`.
- Leaked tailnet key: the attacker's node may pass (a) but not (b) → `401`.
- Leaked token but no tailnet access: cannot even reach `:8444` (not on the tailnet) → also safe.

Two doors, failure-independent. The token is our own secret (rotatable at will, per-caller,
attributable in logs), unlike a tailnet key whose revocation needs the admin console.

### Non-goals for this slice

- **Per-caller capability sets** (Connect's screen-attach must not grant `exec`) — required by
  `connect-closed-loop.md` but deferred until the screen-attach endpoint exists (phase 2b/3).
  This slice ships a *single* shared token; the structure is noted below so the next slice is
  additive, not a rewrite.
- **mTLS / short-lived certs** — heavier than warranted for a single-operator mesh.
- **SSH-tunnel-based auth** — rejected: the sandbox agent's connectivity model is tsnet on the
  tailnet (per `connect-closed-loop.md`), not SSH, and giving a sandbox an SSH key to the Mac
  would grant *more* than the MCP endpoint, not less.

## Token lifecycle

**Generation & storage (host side).** Fresh installs on both macOS (`FirstRunSetup.swift`, `scripts/install-prebuilt.sh`) and Linux (`scripts/install-linux.sh`), as well as every `oab-computer rotate-token` invocation (`FirstRunSetup.swift`, `auth.rs`), write a **per-node** random 256-bit token encoded as **64 lowercase hex characters** at mode `600` (see default path resolution below), generated on first run and never shared fleet-wide. Existing pre-`0.15` Linux installs holding a legacy 40-character base64 token remain valid until rotated; running `oab-computer rotate-token` upgrades them cleanly in place to 64 lowercase hex characters without daemon restart.

**Default path resolution & precedence:**

- macOS `rotate-token`: `--token-file <path>` when passed, otherwise `~/.config/oab-computer/token`.
- Linux `rotate-token`: `--token-file <path>` when passed, otherwise `MCP_TOKEN_FILE` → `$XDG_CONFIG_HOME/oab-computer/token` → `$HOME/.config/oab-computer/token`.
- Both `--token` + `--token-file` (macOS) and `MCP_TOKEN` + `MCP_TOKEN_FILE` (Linux) are mutually exclusive and refused at startup, so inline token overrides never silently disable live token-file reload.

1. **Routine rotation (`rotate-token`):** Run `oab-computer rotate-token --token-file <path>` to generate a fresh 256-bit secret (`64` lowercase hex chars) under the shared kernel-released `flock(2)` lock on `<token>.flock` (opened once with `O_CREAT | O_RDWR | O_NOFOLLOW` mode `600`, with fd-derived `fchmod` + `flock(2)` — shared across `rotate-token`, macOS `FirstRunSetup.loadOrCreateToken`, `scripts/install-prebuilt.sh`, and `scripts/install-linux.sh`, with zero stale `<token>.lock` wedging across `SIGKILL` or power loss), stage it in a unique `O_EXCL` mode-`600` temporary file (`.token.tmp.<pid>.*`), flush the staged file (`fcntl(F_FULLFSYNC)` on macOS, retrying `EINTR`; `sync_all()` / `fsync(2)` on Linux), atomically `rename(2)` it onto `<path>`, enforce mode `600`, and flush the parent directory (`F_FULLFSYNC` on macOS, `sync_all()` on Linux) before returning exit code `0` without printing the secret.
   - **Crash durability contract:** If power loss or a signal occurs *before* `rename(2)`, `<path>` remains untouched (previous token stays valid; leftover staging file does not affect readers). Once `rotate-token` exits `0`, the new token and directory entry are durable across process crashes on both platforms, and survive sudden power loss on volumes supporting `fcntl(F_FULLFSYNC)` (macOS APFS/HFS+) or strict `fsync(2)` drive-cache flush semantics (Linux). On macOS volumes where `F_FULLFSYNC` returns `ENOTSUP`, `EOPNOTSUPP`, `EINVAL`, or `ENOTTY`, `oab-computer` logs an explicit degraded-durability warning naming the path/errno to `stderr` before falling back to `fsync(2)` (process-crash durable, without hardware volatile-cache power-loss guarantees on that volume). If any other sync step fails, both platforms fail closed and exit non-zero.
   - **Unified exit codes:** Both macOS and Linux return `0` on success or `--help`, `2` on invalid/missing CLI flags (`rotate-token: ...` on stderr), and `1` on I/O or lock errors (`rotate-token: ...` on stderr).
2. **Live reload & UI parity without restart:** On `--token-file` / `MCP_TOKEN_FILE`, `TokenFileMonitor` (`AuthPolicy.swift`) and `TokenFileWatcher` (`auth.rs`) check file metadata (`st_ino`, `mtime`, `size`) per request and swap the active bearer token on the next request without restarting LaunchAgent/systemd or altering `SIGHUP` shutdown semantics. Missing/empty/unreadable files keep the last known good token and both platforms log a warning once per stat failure. On macOS, `StatusItemController` reads through `LiveTokenProvider` backed by the shared `TokenFileMonitor`, so menu masking and **Copy Token** immediately serve the rotated token without restart.

```sh
oab-computer rotate-token --token-file ~/.config/oab-computer/token
# Daemon args: … --allow-login <email> --token-file ~/.config/oab-computer/token
```

See also the Phases 2–3 design note: [`short-lived-credentials.md`](../designs/short-lived-credentials.md).

1. **Short-lived session tokens (`POST /auth/token`, Phase 2):** When a static bearer is configured (`--token` / `--token-file` or `MCP_TOKEN` / `MCP_TOKEN_FILE`), it acts strictly as a **bootstrap credential** for `POST /auth/token`. Both checks (bootstrap bearer + first-hand `tailscale whois` / `--allow-login`) must pass before `SessionTokenStore` (`SessionTokenStore.swift`, `auth.rs`) mints a 256-bit opaque session token (64 lowercase hex chars, default `900` s TTL, max `3600` s or `MCP_SESSION_MAX_TTL_SECS`, clamping the default to `min(900, max)` and ignoring invalid/`< 1` values). Only the SHA-256 digest, owning principal, scope, expiry, and daemon generation are kept in memory; plaintext is returned once and never stored.
2. **Data-plane separation & revocation:** Data-plane endpoints (`/mcp`, `/attach`, `/connect-room`) accept only active minted tokens matched by principal and constant-time digest, and reject the raw bootstrap credential with `401 Unauthorized`. `DELETE /auth/token` revokes the caller's current session token. Rotating the bootstrap file via `oab-computer rotate-token` bumps the daemon's token generation on the next live-reload check (and rejects any in-flight mint authenticated under the prior generation), immediately revoking all prior-generation minted tokens. Restarting the daemon clears the in-memory store, and legitimate clients transparently re-mint at `POST /auth/token`.
3. **Scoped `/attach` capability tokens (Phase 3, #427):** Both macOS (Swift) and Linux (Rust) mint an opaque 256-bit capability token bound to `AttachCapabilityScope` (`session`, `grant_id`, `profile`, `runtime`) **atomically before** replacing any incumbent grant, committing the new grant, or spawning the dial loop (closing PR #418 Round 2 F9). Minting rejects already-expired deadlines (`expires_at <= now`, closing F5) and generation mismatches after bootstrap rotation. The plaintext token is returned **once** on the `202 Accepted` creation response (alongside `capability_scope`, `capability_expires_in_secs`, `capability_expires_at`), is never stored on disk, and is never emitted on `GET /attach` or `GET /attach/{id}`. Presenting a capability token restricts HTTP routes strictly to `GET /attach/{grant_id}`, `DELETE /attach/{grant_id}`, `DELETE /auth/token` (self-revoke), and `/mcp` scoped to `profile` (`observe` sees only `sys_info`/`screenshot`; `owner` keeps full tools). Calling `DELETE /attach/{grant_id}`, replacing the grant for `(runtime, session)` (including via the Linux owner Unix socket `POST /owner/grant`), ending the grant when the runtime closes the session (Linux `set_ended` on `4002`/`4004`/`4010`/deadline/terminal stop; macOS `AttachManager.update` on `.ended`), grant expiry sweep (macOS), or rotating the bootstrap file invalidates the capability token immediately via `revoke_grant` / `revokeGrant`. **Enforcement key note:** `grant_id` is the runtime enforcement key; `session` and `runtime` inside `AttachCapabilityScope` are descriptive fields (HTTP routes such as `/mcp` do not carry `session`/`runtime` headers). Shared conformance vectors live in `conformance/attach_capability_vectors.json`; its `bindingCases` verify the `matches_binding` / `matchesBinding` helper's value semantics only.

### Minting flow (bootstrap → WhoIs → short-lived token)

```mermaid
sequenceDiagram
    autonumber
    participant C as Client (Connect / Caller)
    participant D as oab-computer (Swift / Rust)
    participant W as tailscaled WhoIs
    participant S as SessionTokenStore (In-Memory SHA-256)

    C->>D: POST /auth/token (Authorization: Bearer <bootstrap>)
    D->>D: Verify bootstrap credential & snapshot generation
    D->>W: First-hand WhoIs lookup by peer IP
    W-->>D: Verified login / node identity
    D->>S: Store sha256(token), principal, TTL (reject if generation bumped)
    D-->>C: 200 OK { token, expires_in_secs, expires_at, principal, generation }

    C->>D: POST /mcp or POST /attach (Authorization: Bearer <short-lived>)
    D->>S: Constant-time sha256 match && !expired && gen == current
    S-->>D: Verified principal
    D->>D: Verify caller WhoIs / login matches token principal
    D-->>C: 200 OK / 202 Accepted (served)

    C->>D: POST /mcp or POST /attach (Authorization: Bearer <bootstrap>)
    D-->>C: 401 Unauthorized (bootstrap rejected on data plane)
```

### Minted token lifecycle

```mermaid
stateDiagram-v2
    [*] --> minted: POST /auth/token succeeds
    minted --> active: SHA-256 digest stored with TTL, principal & generation
    active --> expired: TTL elapses (900s default, 3600s max)
    active --> revoked: Generation bump (rotate-token live reload)
    active --> revoked: Explicit revoke (DELETE /auth/token)
    active --> revoked: Daemon restart (in-memory store cleared)
    expired --> [*]
    revoked --> [*]
```

### Phase 3 `/attach` capability token minting flow

```mermaid
sequenceDiagram
    autonumber
    participant C as Client (Session Token / Pairing Code)
    participant D as oab-computer (Swift / Rust)
    participant S as SessionTokenStore (In-Memory SHA-256)
    participant R as Attach Registry & Dial Loop

    C->>D: POST /attach (runtime, session, profile, ttl_secs)
    D->>D: Validate request, profile, lease cap & mint slot
    D->>S: Pre-mint capability (session, grant_id, profile, runtime, expires_at, gen)
    alt expires_at <= now or generation bumped
        S-->>D: Reject (400 / 401)
        D-->>C: Error (no grant committed, no dial started)
    else Pre-mint succeeded
        S-->>D: Minted capability token (SHA-256 stored)
        D->>S: revoke_grant(old_id) if replacing (runtime, session)
        D->>R: Commit grant & start reverse-attach dial
        Note over D,S: On commit/start failure, rollback calls revoke_grant(grant_id)
        D-->>C: 202 Accepted { ...grant, capability_token, capability_scope, ... }
    end

    C->>D: POST /mcp (Authorization: Bearer <capability_token>)
    D->>S: Verify sha256, expiry, generation & principal
    S-->>D: Verified AttachCapabilityScope
    D-->>C: 200 OK (tools/list & tools/call filtered to scope.profile)

    C->>D: GET /attach/{other_id} or GET /attach or POST /attach
    D-->>C: 403 Forbidden (outside capability scope)

    C->>D: DELETE /attach/{grant_id}
    D->>R: Remove grant & cancel dial
    D->>S: revoke_grant(grant_id) immediately
    D-->>C: 204 No Content

    C->>D: GET /attach/{grant_id} (Authorization: Bearer <capability_token>)
    D-->>C: 401 Unauthorized (immediately invalidated)
```

### Phase 3 capability token lifecycle

```mermaid
stateDiagram-v2
    [*] --> pre_minted: Pre-minted before grant commit (F9 atomic)
    pre_minted --> active: Grant committed & dial started
    pre_minted --> revoked: Commit/start failed (rollback revoke_grant)
    active --> expired: Grant deadline reached (expires_at <= now)
    active --> revoked: DELETE /attach/{grant_id} (revoke_grant)
    active --> revoked: Grant replaced for same (runtime, session) incl. owner socket
    active --> revoked: Runtime session ended (Linux set_ended on 4002/4004/4010/deadline; macOS update on .ended)
    active --> revoked: Generation bump (rotate-token live reload)
    active --> revoked: Explicit self-revoke (DELETE /auth/token)
    active --> revoked: Daemon restart (in-memory store cleared)
    expired --> [*]
    revoked --> [*]
```

**Distribution.** The menu bar gains a "Copy Token" action (and shows a masked form) so a human
at the Mac can copy the token and paste it into Connect. The token is never logged or shown in
full in `agent.log`.

**Storage (client side, Connect).** `ScreenProfile` is persisted in `UserDefaults`, which is
**not** an appropriate place for a secret. The token is therefore stored in the **login
Keychain**, keyed by the profile name, and only a boolean "has token" travels in the Codable
profile. `MacAgentClient` sets `Authorization: Bearer <token>` when a token exists for the
profile.

## Changes

### oab-instance-mcp

- `scripts/deploy.sh`: generate/reuse `~/.config/oab-instance-mcp/token`, add `--token-file`.
- `StatusItemController`: read the token file; add a masked display line + "Copy Token" action.
- `AuthPolicy`: no code change (AND semantics already present); covered by existing tests.
- `README.md`: document that the deployed agent now requires a bearer token.

### OpenAB Connect (client side)

- `ScreenProfile`: add non-persisted `token` + a Keychain helper (`ScreenTokenStore`) keyed by
  profile name; `ScreenStore.save/remove` write/delete the Keychain item.
- `SidebarScreens.presentScreenSheet`: add a "Token" field (optional; blank = no token, for
  `--insecure-local` loopback use).
- `MacAgentClient.post`: send `Authorization: Bearer <token>` when present; extend the 401
  message to mention a missing/incorrect token as a cause.

## Verification

- Unit: `AuthPolicy` AND semantics already tested (token required even for an allow-listed
  login; wrong token denied).
- Live on the Mac: with the agent deployed with `--token-file`,
  - a request with correct login header but **no** `Authorization` → `401`;
  - the same request **with** `Authorization: Bearer <token>` → `200`;
  - Connect can watch the screen only after its profile's token is set.

## Matching rules (as implemented)

Pinned by `conformance/auth_vectors.json`; both backends pass it (Refs #79).

- The login compare is case-insensitive: the allowlist and the `Tailscale-User-Login` header are
  both lowercased (`AuthPolicy.swift:18-20,46`; `auth.rs:33,52,104`). The allowed principal is
  the lowercased login.
- The `Bearer` scheme is case-insensitive. The token after the scheme and its space is compared byte for byte, in
  constant time, so a case change is a bad token.
- The HTTP parser strips whitespace around every header value before the policy runs (RFC 9110
  §5.5; `HTTP.swift`, `http.rs`), so a trailing space on the wire is accepted. `decide()` itself
  does not trim: a value that still carries a trailing space, or an extra space after `Bearer`,
  is a bad token. The vectors are `decide()`-level, so their header strings are post-parse values.
- Deny reasons are logged, never sent: the caller gets `401` and nothing that says why. The
  reason strings are listed in `docs/parity-checklist.md` §4.
