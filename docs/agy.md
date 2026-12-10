# Using OpenAB Computer with Antigravity (`agy`)

Antigravity (`agy`) can reach an `oab-computer` node in two ways:

1. **Static native MCP registration** via `mcp_config.json` (the tools appear directly in the agent's tool list at session start).
2. **Ephemeral session grants** via `OPENAB_TOOLS_MCP_URL` and `OPENAB_TOOLS_MCP_TOKEN` (injected automatically by the host harness for temporary grants; no config edit required).

## Option 1: Register as a native MCP server (`mcp_config.json`)

Antigravity reads global MCP servers from `~/.gemini/config/mcp_config.json` (or from a plugin's `mcp_config.json`). Only **Streamable HTTP** (`/mcp`) and **Stdio** transports are supported; legacy HTTP+SSE (`/sse`) is not supported.

### A. Unauthenticated local / switchboard endpoint (Streamable HTTP)

If the endpoint does not require an `Authorization` header (for example, a local switchboard proxy):

```json
{
  "mcpServers": {
    "openab-computer": {
      "url": "http://127.0.0.1:8091/mcp"
    }
  }
}
```

### B. Bearer-token endpoint (Stdio bridge via `mcp-remote`)

If your node requires a bearer token (for example, `https://<host>.<tailnet>.ts.net:8444/mcp`), Antigravity's Streamable HTTP schema only takes `url`. Use `mcp-remote` over Stdio to pass the `Authorization` header:

```json
{
  "mcpServers": {
    "openab-computer": {
      "command": "npx",
      "args": [
        "-y",
        "mcp-remote",
        "https://<host>.<tailnet>.ts.net:8444/mcp",
        "--header",
        "Authorization: Bearer <token>"
      ]
    }
  }
}
```

> **Note:** An active `agy` session cannot hot-load new native MCP tools mid-conversation. Restart or start a new session after editing `mcp_config.json`, then verify in the UI under **Additional Options (`...`) > MCP Servers**.

## Option 2: Use an injected session grant (`OPENAB_TOOLS_MCP_URL`)

When you grant an Antigravity session temporary access to a node (for example, a 24-hour reverse-attach grant), the harness injects two environment variables into the agent's shell:

- `OPENAB_TOOLS_MCP_URL`: the Streamable HTTP endpoint for that grant
- `OPENAB_TOOLS_MCP_TOKEN`: the bearer token for that grant

Do not hardcode these values into `mcp_config.json`, as the token is short-lived and scoped to the grant. The agent can call it directly from `run_command` using Streamable HTTP JSON-RPC:

```bash
curl -sS -X POST "$OPENAB_TOOLS_MCP_URL" \
  -H "Authorization: Bearer $OPENAB_TOOLS_MCP_TOKEN" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
```

And invoke a tool (for example, `sys_info` to inspect the host):

```bash
curl -sS -X POST "$OPENAB_TOOLS_MCP_URL" \
  -H "Authorization: Bearer $OPENAB_TOOLS_MCP_TOKEN" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"sys_info","arguments":{}}}'
```
