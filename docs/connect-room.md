# Connect a session agent to a switchboard room (`connect-room`)

The daemon can connect a session agent that runs **on the same macOS host** to a switchboard chat room with one request, switch it to another room, and disconnect it. OpenAB Connect's "Connect to a Room" action is the caller. This is the MVP of [#330](https://github.com/openabdev/openab-computer/issues/330).

Out of scope for the MVP: agents inside pods, the Linux node, short-lived client provisioning (openab-sb#50) and single scope change (openab-sb#51), and tearing down when a session ends on its own (use an explicit disconnect).

## Routes

They live on the same listener as `/mcp` and `/attach`, with the same authentication as `/attach` (the human's credential, never the agent's). Without a config file (below) the routes answer 404.

| Request | Effect |
| --- | --- |
| `POST /connect-room` with `{"session": "...", "room": "...", "kind": "agy", "from": ["alice", "bob"]}` | Connect, or switch if the session is already connected to another room, agent kind, or normalized `from` allowlist. `from` is optional (omit or `[]` for unfiltered; max 32 entries, max 64 chars each, no control characters or commas). Repeating the same room, kind, and `from` does nothing. |
| `GET /connect-room` | `{"connections": [...]}`: session, room, client, kind, optional `from`, `verified`, `verifiedAt`, and a `note` where one applies. |
| `DELETE /connect-room/{session}` | Remove the agent-side MCP entry. 404 if the session is not connected. |

Errors are `{"error": "...", "code": "..."}`: `BAD_REQUEST` and `UNSUPPORTED_KIND` (400), `ROOM_NOT_CONFIGURED` (403), `NOT_CONNECTED` (404), `EGRESS_UNREACHABLE`, `CREDENTIAL_REFUSED` and `VERIFICATION_FAILED` (502), `TOKEN_FILE` and `AGENT_CONFIG_WRITE_FAILED` (500).

## What connect does, in order

1. **Egress check.** `GET <switchboard>/healthz` from this host. If it fails the request fails with `EGRESS_UNREACHABLE`; nothing is written and no other route is tried.
2. **Credential.** The pre-provisioned client for the room, from `connect-room.json`. The token file must be a regular file with no group or world permission bits.
3. **Agent MCP entry.** One entry named `oab-room-<room>` is written to the agent's own MCP configuration (table below) pointing at `<switchboard>/mcp` (or `<switchboard>/mcp?from=<allowlist>` when `from` is non-empty, matching `openab-sb#59` where `/mcp?from=` sets the default sender allowlist for `room_fetch` and `room_poll`). The normalized `from` allowlist is also persisted in `connect-room-state.json` and exposed via `GET /connect-room`.
4. **Verification.** From the daemon, with the session client's token: `initialize`, then an unfiltered `room_fetch` with `limit: 1` (reachability and membership probe only, so verification does not scan past filtered-out backlog). If it fails, the entry is removed again and the request fails. Nothing is left behind.

`verified: true` means the credential and the room are reachable from this host. It does not mean the agent has loaded the tools. Note that `room_fetch` moves that client's own read cursor by up to one message.

The `from` allowlist is delivery filtering only; it is not authorization and not proof of sender trust.

## Config: `connect-room.json`

Looked up in the state directory (`--state-dir`, default `~/Library/Application Support/oab-computer`). The file holds paths only:

```json
{
  "switchboard": "https://sb.example.ts.net",
  "clients": [
    { "room": "agy-muse", "client": "agy-muse", "tokenFile": "/Users/me/.config/oab-computer/connect-room/agy-muse.token" }
  ]
}
```

A room that is not listed is refused. Live connections are remembered in `connect-room-state.json` in the same directory (no tokens), so a restarted daemon can still disconnect them.

## Agent kinds

| kind | File | Entry |
| --- | --- | --- |
| `agy` | `~/.gemini/config/mcp_config.json` | The HTTP schema takes only a `url`, so the entry uses the documented `mcp-remote` stdio bridge with an `Authorization` header (needs `npx`). A running agy session does not load new MCP servers: the tools appear in the next session. |
| `opencode` | `~/.config/opencode/opencode.json`, key `mcp` | `{"type": "remote", "url": ..., "headers": {...}}`. The file is edited as text, so comments and formatting are kept. |
| `kiro` | `~/.kiro/settings/mcp.json`, key `mcpServers` | `{"url": ..., "headers": {...}}`. An empty (truncated) file is read as an empty config. |
| `devin` | not supported | Its MCP config location is not verified; connect answers `UNSUPPORTED_KIND`. |

Every write backs the original up once (`<file>.oab-room-backup`, never overwritten), goes through a temporary file in the same directory and a rename, and leaves the file mode 0600 because it holds the client token. A file that cannot be parsed is left untouched and the request fails.

## Secrets

Only the session client's own token is written, and only into the agent's MCP config. The room secret is never read, written to a file or the environment, or logged. Disconnect removes the agent-side entry; the pre-provisioned client itself stays until an operator cleans it up (the daemon logs this).
