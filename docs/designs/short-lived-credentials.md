# Design — short-lived session and capability tokens (Phases 2–3)

> Status: Phase 1 implemented in [#317](https://github.com/openabdev/openab-computer/pull/317); Phase 2 (bootstrap-only static bearer and short-lived session tokens) implemented for [#292](https://github.com/openabdev/openab-computer/issues/292); Phase 3 (scoped `/attach` capability tokens) tracked as a separate follow-up. Builds on [`authn.md`](../requirements/authn.md).

## Goals

- Keep Phase 1's per-node static bearer as a **bootstrap credential** only; keep data-plane MCP and `/attach` requests authenticated by **expiring, hash-stored session tokens** (with Phase 3 `/attach` capability tokens deferred to a separate follow-up).
- Preserve fail-closed first-hand `tailscale whois` enforcement on the direct TLS listener: network identity and bearer proof remain independent gates.
- Leave TLS termination, WhoIs binding policy, and the switchboard secret lifecycle unchanged.

## Phase 2 — Minting short-lived session tokens from the bootstrap credential

1. **Bootstrap-only minting endpoint (`POST /auth/token`).**
   - Requires (a) the configured per-node bootstrap bearer (`--token-file` / `MCP_TOKEN_FILE`) and (b) first-hand `tailscale whois` matching `--allow-login` / `MCP_REQUIRE_USER` / `MCP_REQUIRE_TAG` when configured.
   - Mints an opaque 256-bit session token with a bounded default TTL (15 minutes; configurable ceiling), returns the plaintext once to the caller, and stores **only its SHA-256 hash**, owning principal/node identity, expiry instant, and current daemon generation in memory.
2. **Data plane rejects the raw bootstrap bearer.**
   - Once Phase 2 is enabled, `/mcp`, `/attach`, and `/connect-room` accept only minted session tokens (matched in constant time against hashed entries). Presenting the raw bootstrap bearer directly to `/mcp`, `/attach`, or `/connect-room` fails with `401 Unauthorized`.
   - Clients (OpenAB Connect / agent callers) exchange the bootstrap credential for a session token before calling `/mcp`, `/attach`, or `/connect-room`, and re-mint transparently on `401` after expiry or daemon restart.
3. **Revocation and restart semantics.**
   - Minted tokens live solely in the daemon's memory (matching `openab-pty` attach tokens) so a restart clears every outstanding minted token with zero stale persistence on disk.
   - Session/policy generation bumps (or rotating the bootstrap file via `oab-computer rotate-token`) revoke active minted tokens or block renewal at the next mint boundary.

### Minting and data-plane separation flow

```mermaid
sequenceDiagram
    autonumber
    participant C as Client (OpenAB Connect / Caller)
    participant D as oab-computer Direct TLS Listener
    participant W as tailscaled WhoIs
    participant M as In-Memory Token Store (SHA-256)

    C->>D: POST /auth/token (Authorization: Bearer <bootstrap>)
    D->>D: Verify bootstrap credential (TokenFileMonitor / Watcher)
    D->>W: First-hand lookup by TLS peer IP
    W-->>D: Verified login / tags
    D->>M: Store sha256(session_token), principal, TTL, generation
    D-->>C: 200 OK { token, expires_in_secs }

    C->>D: POST /mcp or POST /attach (Authorization: Bearer <session_token>)
    D->>M: Lookup sha256(session_token) && !expired && gen == current
    M-->>D: Valid principal
    D-->>C: 200 OK (served)

    C->>D: POST /mcp (Authorization: Bearer <bootstrap>)
    D-->>C: 401 Unauthorized (bootstrap rejected on data plane)
```

### Minted token lifecycle

```mermaid
stateDiagram-v2
    [*] --> minted: POST /auth/token succeeds (bootstrap + WhoIs)
    minted --> active: SHA-256 digest stored with TTL & generation
    active --> expired: TTL elapses
    active --> revoked: Generation bump or explicit revoke
    active --> revoked: Daemon restart (in-memory store cleared)
    expired --> [*]
    revoked --> [*]
```

## Phase 3 — Scoped capability tokens for `/attach`

- After establishing first-hand WhoIs identity (and optional bootstrap mint), `/attach` issuance returns a scoped, expiring capability token bound to one attach profile: `observe` (read-only screen/state), `control` (input without shell escalation), or `owner`.
- Minting an `owner`-scoped capability token remains strictly presence-gated through the local owner gate (`owner.sock` + passphrase / LocalAuthentication) so remote callers cannot self-escalate to `owner` solely over the tailnet.

## Break-glass when the minter is unreachable or restarted

- **Bootstrap rotation recovery:** Running `oab-computer rotate-token` locally atomically replaces `~/.config/oab-computer/token` (mode `600`); live daemons pick up the new bootstrap secret automatically without restart, immediately blocking compromised callers from minting new tokens.
- **Restart / stateless recovery:** Because minted tokens are strictly in-memory, restarting `oab-computer` drops all active session tokens cleanly. Legitimate clients holding the current bootstrap secret and passing WhoIs automatically re-mint on their next `401`.
- **Emergency operator access:** If the bootstrap token is lost or the minter endpoint is impaired while host access is available, an operator with local user access rotates `--token-file` via `oab-computer rotate-token` and copies the new file, or falls back to local `oab-computer owner` UNIX-socket administration.
