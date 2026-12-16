# ADR: Reverse Attach — the Mac dials the sandbox

**Renamed** from `oab-instance-mcp` to `oab-computer` in 0.12.0 (the product name is OpenAB Computer). This is a dated record: paths, unit, label and artifact names below are the 0.8–0.11 names (`oab-instance-mcp`, `dev.openab.instance-mcp`, `oab-pw-mcp.service`).

- **Status:** Accepted. Implemented and shipped in every release (0.6.0 and later) (reverse attach, tool profiles, `/attach`).
- **Date:** 2026-09-25
- **Requirement:** [`docs/requirements/reverse-attach.md`](../requirements/reverse-attach.md) (full design, threat model, phasing)
- **Related:** [openabdev/openab#1544](https://github.com/openabdev/openab/issues/1544) (brain/hands split), [`connect-closed-loop.md`](../requirements/connect-closed-loop.md) Phase 4, [`sandbox-adapter.md`](sandbox-adapter.md)

## Context

A coding CLI (kiro-cli / claude / openab) running inside the `openab-pty` sandbox — a k8s pod
or an ECS Fargate task — must be able to call `oab-instance-mcp` tools on a Mac (screenshot,
mouse, key, osascript, exec) so the agent can drive the Mac while the human watches in OpenAB
Connect.

Three facts about the sandbox constrain the answer:

1. The shell runs as `uid 1000` with no host credentials and a read-only rootfs. openab-pty's
   standing invariant is that **the shell holds no host or cloud credential**. (It is not
   credential-free: the agent CLI's own model login lives in the container, and a session may
   carry others, such as git.)
2. The tailscale sidecar is the pod's only tailnet identity and it is **inbound-only**:
   tailnet → sidecar → loopback runtime, via `tailscale serve`.
3. The sidecar runs `--tun=userspace-networking` on both k8s and ECS. There is no tun device,
   so "egress" does not exist by default; it can only be added as a SOCKS5/HTTP proxy that each
   client must opt into. Kernel mode would need `NET_ADMIN` + `/dev/net/tun`, which Fargate
   does not provide.

Every earlier draft started from "give the sandbox an egress path to the Mac". This ADR records
why we start from the opposite premise.

## Alternatives considered

| Alternative | Why rejected |
|---|---|
| **Sidecar as SOCKS/HTTP proxy + `HTTPS_PROXY` in the shell** | Honouring proxy env vars is a per-client convention (Node `fetch`/undici ignores it; raw `hyper`/custom Go transports ignore it). MCP Streamable HTTP + SSE is proxy-hostile. The bearer token lands in the shell — breaks invariant 1. |
| **Agent holds the bearer token and connects to the Mac itself** | Token in the shell (`uid 1000`, prompt-injectable). Breaks invariant 1 outright. |
| **Runtime holds the token and reverse-proxies to the Mac** | Keeps the token out of the shell, but a compromised agent can bind its own loopback relay to the sidecar's egress and reach **any** tailnet node. Needs destination lock-down + ACLs; per-tool scoping would mean parsing MCP inside a proxy. |
| **ACL-scoped egress** — the previous variant plus a Tailscale ACL `tag:oab-pty → tag:instance-mcp:<port>` | Viable, not chosen. Fixes the "any tailnet node" flaw, but: egress is still a per-client proxy opt-in (fact 3); trust becomes **per tag, per port** — every pod with the tag reaches every Mac with the other tag until the policy is edited, so per-session grant / TTL / revoke must be rebuilt as a server-side allowlist; the security boundary now includes the ACL file (the default `src:["*"], dst:["*:*"]` rule silently defeats the tag rule; `serve :443` on the Mac multiplexes other services, so `:443` grants all of them). Kept as the documented fallback — see the requirement doc for the exact conditions. |
| **Rendezvous via `openab-cp`** (both sides dial the control plane) | Consistent with the openab-pty → CP-runtime direction, but the pod would still need egress to dial the CP, and it adds a third component to the first cut. Revisit when openab-pty becomes a CP runtime. |

## Decision

**The sandbox gets no tailnet egress. The Mac dials the pod.**

"Egress" in this ADR means **tailnet** egress. The pod's ordinary internet egress is open by
default — the agent CLI needs it for its model API, git remotes and package registries, and the
ECS tasks run with `assignPublicIp: true`. Restricting it is a deployment choice (an egress
allowlist), not something this design provides.

1. **openab-pty runtime** gains an inbound endpoint `WS /tools/attach` on its existing loopback
   listener, reached through the sidecar's existing `tailscale serve` exactly like
   `/pty/{session}`. It is credentialed like the admin plane: the pod stores a `sha256:`
   **verifier** only, never a usable secret.
2. **`oab-instance-mcp`** gains a **reverse-attach client**: it dials
   `wss://<pod>.<tailnet>.ts.net/tools/attach` with a credential *it* holds and serves MCP over
   that socket.
3. The runtime exposes a **loopback MCP listener** (`http://127.0.0.1:<port>/mcp`) to the CLI
   and multiplexes requests over the reverse socket by JSON-RPC `id`. The CLI's `mcp.json`
   points at a plain local URL — no token, no TLS, no proxy; its HTTP stack is irrelevant.
4. **The Mac chooses the tool profile per attach.** The Mac *is* the MCP server, so scoping is
   a per-connection tool list in `MCPServer` (today `owner` = everything, `observe` =
   `sys_info` + `screenshot`; see the 2026-11 amendment below for the history). No MCP parsing
   in a proxy.
   **Amended 2026-09-30 ([#45](https://github.com/openabdev/openab-computer/issues/45)):** a tool
   list over one desktop session is not a privilege boundary. `osascript` (`do shell script`),
   `key` and `mouse` each reach the desktop user's shell, so `desktop` is shell-equivalent and the
   earlier rationale — "no `exec` because the agent already has a shell" — described a
   convenience, not a restriction. The profile was renamed to say so; the pod-side isolation (no
   tailnet egress — internet egress is open by default — and a shell without host credentials)
   is unaffected and remains the boundary this ADR claims. A real
   narrower tier must be built from tools that cannot reach a shell (`observe`: `sys_info` +
   `screenshot`; `browser`: Playwright with a per-grant throwaway profile), and the hands
   themselves are isolated only by lending a dedicated machine or VM.
   **Amended 2026-11 ([openab-computer#59](https://github.com/openabdev/openab-computer/issues/59)):
   two profiles only. `owner` is the full local and upstream tool set, every `browser_*` tool
   included: the browser uses this computer's persistent profile and network, so it is
   owner-level, like the shell. `observe` is `sys_info` + `screenshot` and is the default for an
   attach that names no profile, on both platforms. `desktop` (formerly `sandbox`) is removed. As
   input, a requested or stored `desktop` resolves to `observe`, never to `owner`; the grant
   reports `requested_profile` and a `warning` so the granter sees it. Unknown names, `sandbox`
   included, are refused with `400 profile must be one of [owner, observe]`. Alternatives
   rejected: aliasing `desktop` to `owner` (silently widens live and persisted grants to `exec*`
   and arbitrary JavaScript in the logged-in browser); refusing `desktop` with a 400 like
   `sandbox` (fails every existing attach call and leaves stored rows that cannot be served;
   `sandbox` was never a granted profile, `desktop` was); an alias with explicit client opt-in
   (a consent flow to keep a name that is going away, where an explicit `owner` grant gives the
   same consent); keeping `desktop` as a named preset (fewer accidents, but keeps the three-name
   confusion; revisit as a custom policy); building the isolated browser tier (#45) first (not
   required: the collapse is reversible and the tier can be added later as a new profile or a
   proxy). Tool lists and the upgrade table: `docs/tool-profiles.md`.
5. **The human decides which pod the Mac dials**, from OpenAB Connect (Mac) **or OpenAB Remote
   (iPhone)**: pick a PTY session → "lend my Mac to this agent" with profile + TTL → the client
   calls `POST /attach {runtime, session, profile, ttl}` on `oab-instance-mcp` with the human's
   credential → the Mac mints the attach secret, installs its verifier in the pod, and dials in.
   The grant lives on the Mac: explicit, per-session, time-bounded, revocable from either
   client, attributed to the human login; the granting device need not stay online.

   > **Amendment (2026-12).** The `POST /attach` flow above, remote renewal
   > and the 24 h ceiling now apply to `observe` grants only. Unpaired `owner` grants are never created over
   > `/attach` (the daemon answers 403). `owner` grants are created locally on the machine they control via
   > **Create owner grant…** in the macOS menu bar (which verifies local presence and mints a short-lived,
   > single-use pairing code that an agent redeems over a verified direct tailnet `:8444` `POST /attach`,
   > or via the row shortcut for an existing session) or `oab-computer owner create` on Linux.
   > `OwnerRuntimePolicy` validates `wss://` runtimes on loopback, `100.64.0.0/10`, or verified tailnet peers
   > (such as MagicDNS switchboard hosts). They are memory-only, are cleared by a restart, and are capped at
   > 365 days. The text above is kept as history.

### `computer_id` routing label & threat model (2026-12, [#384](https://github.com/openabdev/openab-computer/issues/384), [#389](https://github.com/openabdev/openab-computer/issues/389))

Each computer derives a stable `computer_id` (`{sanitized_host_label}-{sha256(machine_id)[0..12]}`,
matching `[a-zA-Z0-9_-]{1,64}` without `__`) to select a `(session, computer_id)` slot.
`computer_id` is a **routing label, not an identity claim** or authentication boundary:

- It is derived from controllable inputs (hostname + machine id) and exposed in attach URLs,
  grant JSON, mint responses, runtime audit records (`computer={computer}`), and tool-name
  prefixes (`<computer>__<tool>`). Anyone who can read those surfaces learns the label, and a
  caller holding the admin credential can mint a secret for another computer's slot — the
  runtime verifies `(session, computer_id)` + secret hash, not cryptographic possession of the
  machine that derived the label. Note that `--max-lease` up to 365 days widens any
  slot-sharing window.
- Allowing the hostname-derived label in audit records and tool prefixes is an intentional
  usability choice for human-readable routing, not a secret.
- If verifiable computer identity is ever required, it needs its own design (keypair signing
  or runtime-registered certificates) — a longer hash does not provide it.
- **Persisted fallback hardening, race-free publish, & format divergence:** When hardware/OS
  machine IDs (`IOPlatformUUID` on macOS, `/etc/machine-id` or `/var/lib/dbus/machine-id` on
  Linux) are unavailable, both platforms fall back to a persisted `computer-id` file. New
  directories are created with mode `0700` and new files with mode `0600`; existing
  directories/files are accepted iff they are non-symlinks owned by `geteuid()` with no
  group/other permission bits (`(mode & 0o077) == 0`, e.g. `0700`/`0500` dir or `0600`/`0400`
  file), opened with `O_NOFOLLOW`, and non-blank (existing blank files are rejected without
  overwrite). First-create publishes via a no-replace rename (`renamex_np(..., RENAME_EXCL)` on
  macOS, `renameat_with(..., RenameFlags::NOREPLACE)` on Linux) so concurrent creators never
  overwrite each other and any loser re-reads the winner's ID. Swift generates a lowercase UUID
  string whereas Linux generates 32 lowercase hex chars; both are SHA-256 hashed during
  derivation, so the final `computer_id` format is identical.
- **Upgrade compatibility (fail-closed):** Pre-hardening fallback directories or files created
  under a permissive umask (e.g. `0755` dir / `0644` file) are intentionally rejected
  (fail-closed) rather than silently `chmod`-migrated, so potentially tampered fallback state
  is never promoted. Affected hosts fall back once to the hostname-derived `computer_id` on
  upgrade.

### Prior art

This is the OpenClaw node ↔ gateway shape: nodes (the side with hands) dial a WebSocket hub,
pass a human pairing approval, advertise capabilities, and the agent's tool calls are routed
over that socket. The same reasoning appears in `cloudflared`/ngrok tunnels, GitHub Actions
self-hosted runners, and `ssh -R`. The analogy inverts in one place: OpenClaw's hub is
long-lived and its nodes ephemeral; here the hub (pod) is ephemeral and the node (the Mac) is
long-lived — which is why the Mac must be *told* whom to dial (step 5) and why retry ownership
sits on the Mac.

## Consequences

**Gained**

- Sidecar and deploy manifests unchanged; works on Fargate as-is (userspace mode, no tun).
- No credential in the pod that a compromised shell could use. A verifier cannot connect
  anywhere.
- A compromised agent cannot reach any tailnet node: there is nothing to bypass through, and an
  over-permissive Tailscale ACL changes nothing.
- Per-session grant, TTL and revoke are native (delete the verifier), not a layer on top.
- Tool scoping is server-side and exact; `exec` can later be approval-gated in Connect without
  touching the pod.

**Paid**

- New code on both sides: `WS /tools/attach` + loopback mux in openab-pty; WS client +
  per-connection tool list + `POST /attach` in instance-mcp; a "lend my Mac" action in Connect
  and Remote.
  Both runtimes already have the building blocks (WS handling, verifier store, `MCPServer`).
- "Who dials whom" needs Connect (or a later CP rendezvous) — the Mac cannot discover pods.
- Retry/reconnect is the Mac's job. Pod recreated ⇒ verifier gone ⇒ (observe) Connect re-mints; the Mac
  keeps redialling for the remainder of the grant TTL. An owner grant has no remote re-mint: it is
  recreated locally (menu action **Create owner grant…** or `oab-computer owner create`).
- **Assumption that must hold in deployment: the k8s node is not itself a tailnet member.** If it
  is, pods reach the whole tailnet through the node's tailscale routing regardless of the
  sidecar (measured on the k3s node, 2026-09-26; see the requirement doc's 4a results). Document it in
  the openab-pty k8s how-to; opt-in egress `NetworkPolicy` if the node must run tailscaled.
- Residual, by design: a compromised agent can call the tools it *was* granted. Every design
  that gives an agent hands carries this; here the hands are exactly as large, and last exactly
  as long, as the human chose.
- **Pairing-code bearer semantics, optional redeemer binding, and threat model (#335):**
  - *Who may redeem:* In default bearer mode (`expectedPrincipal == nil`), any WhoIs-verified direct-bind tailnet peer holding the one-time pairing code within its validity window may redeem it; the WhoIs identity is recorded as the audit principal and `sessionHint` is an optional anti-confusion check. Both the menu-bar **Create owner grant…** dialog and `oab-computer create-owner-pairing-code` CLI expose `expectedPrincipal` as an **opt-in** input while keeping bearer as the production default. When `expectedPrincipal` is set at issuance, redemption is additionally bound to that exact WhoIs-verified principal and mismatches are refused with HTTP `403` before grant creation, `OwnerTable` insertion, or code consumption.
  - *Mitigations:* Single-use (`inFlightPairingCodes` serialization + removal on commit), 10-minute default expiry (`defaultPairingCodeTTL = 600s`), local owner presence-gated issuance (`OwnerPresenceGate`), memory-only storage (`pairingCodes` never persisted to disk), revocable grants (`OwnerTable` + `revoke`), and optional `sessionHint` + `expectedPrincipal` binding.
  - *Accepted residual risk (bearer mode):* When `expectedPrincipal` is omitted, a compromised agent process or any tailnet node that obtains the pairing code (and optional `sessionHint`) inside its 10-minute window can redeem it, including toward a different verifier-approved runtime.

## Non-goals

- Egress from the sandbox of any kind. If reverse attach proves unworkable, the fallback is
  ACL-scoped egress under the conditions listed in the requirement doc, as a separate ADR.
- Pod discovery on the Mac. The Mac dials only what `POST /attach` tells it to (observe) or what a local owner action creates (menu action **Create owner grant…**, `oab-computer owner create`).
- A new wire protocol. The reverse socket carries plain MCP JSON-RPC frames.

## Acceptance criteria

Verified on the real hop (Mac → pod inbound → loopback mux → CLI), never Mac-direct:

- From inside the shell, with no `*_PROXY` set: `curl http://127.0.0.1:<port>/healthz` succeeds
  while attached.
- One `sys_info` and one streaming call round-trip end to end.
- `tools/list` under the `observe` profile contains only `sys_info` and `screenshot`; a forced
  `tools/call exec` is an *unknown tool*. (Originally verified under the profile then named
  `sandbox`, later `desktop`, removed in #59; see decision 4's amendments.)
- Deleting the attach verifier (or TTL expiry) closes the socket; the CLI's next call fails
  cleanly and `tools/list` reports "not attached" rather than an error.
- From inside the shell, `curl` to any other tailnet node **fails** — the property this
  decision buys.
