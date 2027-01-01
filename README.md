# OpenAB Computer (`oab-computer`)

<p align="center"><img src="docs/images/oab-computer-hero.png" alt="Diagram: an AI agent on the left reaches, over MCP, a Mac or a Linux computer such as a Raspberry Pi (directly or through a switchboard), to see the screen, operate the desktop and run commands, under an Observe (read-only) or Owner (full control) profile." width="720"></p>
<p align="center"><em>Lend your own computer to a remote AI agent: see the screen, operate the desktop, run commands, under an Observe (read-only) or Owner (full control) profile. Both platforms support direct tailnet access and outbound switchboard mode.</em></p>

> **Name.** The product is OpenAB Computer (repository `openabdev/openab-computer`, tracked in
> [#63](https://github.com/openabdev/openab-computer/issues/63)). Since 0.12.0 the executable, bundle
> id (`dev.openab.computer`), LaunchAgent, systemd units, directories and release assets are all named
> `oab-computer`. It was `oab-instance-mcp` up to 0.11; see
> [Upgrading from 0.11 or earlier](#upgrading-from-011-or-earlier). Commands in this README use the new names.

## Features

- **Screen and desktop:** `screenshot`, `mouse` and `key` on macOS and Linux, plus `osascript` (AppleScript and JXA) on macOS. See [Tools](#tools).
- **Accessibility tree (macOS):** `ui_snapshot` reads a native window's controls, and `ui_action` acts on them by ref without moving the pointer. Linux is deferred ([#102](https://github.com/openabdev/openab-computer/issues/102)). See [Tools](#tools).
- **Shell and background jobs:** `exec` on macOS, `bash` on Linux, and `exec_start` / `exec_poll` / `exec_list` / `exec_cancel` for long builds that keep running if the connection drops. See [Tools](#tools).
- **Browser tools:** 32 `browser_*` tools from a managed Playwright that the app installs and runs (on Linux, in releases after 0.12.0), or from an external one via `--upstream`. See [Browser tools](#browser-tools).
- **Auth:** as installed on macOS, a caller needs a bearer token and (when `--allow-login` is set) an allow-listed Tailscale login verified via `tailscale whois`. Every check that is configured must pass. See [Auth](#auth).
- **Profiles:** `observe` is read-only (`sys_info` and `screenshot`), and `owner` is full control (every local and browser tool). Only `observe` is a security boundary. See [`docs/tool-profiles.md`](docs/tool-profiles.md).
- **Reverse attach:** lend the machine to a sandboxed agent session with a time-limited grant that can be revoked; the machine dials the session. See [Reverse attach](#lending-this-mac-to-a-sandboxed-agent-reverse-attach).
- **Switchboard mode:** the computer dials out to an openab-sb switchboard, so callers reach it without publishing an inbound port on the computer, each with its own bearer token and an optional tool allowlist. On Linux this mode does not start the HTTP listener. See [Switchboard](#serving-a-switchboard---switchboard).
- **macOS app:** a signed, notarized `.pkg` with a permissions wizard and a menu bar item. See [Download and install](#download-and-install) and [Menu bar](#menu-bar).
- **Linux hands nodes:** a Raspberry Pi or a mini PC on arm64 or amd64, set up with `install-linux.sh`. See [Platforms](#platforms) and [`docs/linux-setup.md`](docs/linux-setup.md).

The "hands and feet" half of [openabdev/openab#1544](https://github.com/openabdev/openab/issues/1544):
a thin daemon that lives in a computer's logged-in desktop session (a Mac, or a Linux node) and exposes the machine to a
coding CLI or agent elsewhere on the tailnet as **MCP servers**. Nothing here is smart; all
the intelligence stays in the caller.

> **Read before deploying.** `exec` is an unrestricted shell as the logged-in user, and `mouse`,
> `key` and `osascript` drive the desktop. There are two profiles: `observe` (`sys_info` and
> `screenshot`) and `owner` (every local tool and browser tool). As installed, every `/mcp` and `/attach`
> request, and every switchboard caller, must present a bearer token. A switchboard can also keep
> a per-caller allow-list. `owner` is not a security boundary
> ([#45](https://github.com/openabdev/openab-computer/issues/45)). Run this only on a Mac you own,
> for callers you would trust with your keyboard.
>
> Installing the `.pkg` (or `install-prebuilt.sh`, macOS 15+) or launching the app binds only the
> node's tailnet IPv4 address on port `8444` with daemon-issued TLS (`tailscale cert`, first-hand
> `tailscale whois`, no `tailscale serve`, no `127.0.0.1` loopback listener). If no tailnet address
> is available, no network listener is started until Tailscale is connected. A caller always needs
> the bearer token (and an allowed Tailscale login when `--allow-login` is set). See
> [Download and install](#download-and-install).

```mermaid
flowchart LR
    subgraph callers["Callers, where the model runs"]
        cli["Coding CLI or agent with an MCP client"]
        connect["OpenAB Connect"]
    end

    sb["Switchboard openab-sb, one bearer token per caller"]
    rt["Agent runtime that was lent this Mac, reverse attach"]

    subgraph mac["The Mac, with a desktop user logged in"]
        subgraph app["oab-computer, LaunchAgent dev.openab.computer"]
            ep["Direct-bind TLS endpoint on tailnet IPv4 port 8444 (paths mcp, attach, healthz). Verified by bearer token and tailscale whois"]
            mcp["MCP server, shared by the HTTP endpoint and both dial-out clients"]
            tools["Local tools, sys_info exec screenshot ui_snapshot ui_action mouse key osascript"]
            router["BrowserRouter, one Playwright slot, 32 browser tools, owner profile only"]
            dial["Dial-out clients, switchboard and reverse attach"]
        end
        managed["Managed Playwright when installed, a node child over stdio with no port. Used when --upstream browser is not given"]
        ext["External Playwright MCP, 127.0.0.1 port 8794, a separate process. Used instead when --upstream browser is given"]
        ae["Apple Events tier, planned and not built"]
        os["Shell, display, input and apps of the logged-in user, gated by TCC grants"]
    end

    cli -- "HTTPS, MCP over HTTP" --> ep
    connect --> ep
    cli -- "HTTPS, MCP through the switchboard" --> sb
    dial -- "WSS dialed out to vm attach" --> sb
    sb -- "tool calls down that socket" --> dial
    dial -- "WS dialed out after POST attach" --> rt
    rt -- "tool calls back down the same socket" --> dial
    ep --> mcp
    dial --> mcp
    mcp --> tools
    mcp --> router
    router --> managed
    router --> ext
    router -.-> ae
    tools --> os
```

Read it left to right: the model and its reasoning live in the caller; the machine only receives
tool calls, and the daemon can do nothing a logged-in user sitting at it could not do. Without a
switchboard, everything on the right is one machine and no cloud hop: on macOS the daemon binds the
tailnet IPv4 address directly with `tailscale cert` TLS and verifies each caller's bearer token
plus `tailscale whois` identity. The switchboard path (`--switchboard`) lets the computer dial out instead.
The daemon dials the switchboard, and the switchboard routes caller requests down that socket. On
macOS the tools that touch screen or input are gated by TCC, granted once to the stable bundle id.
The loop the tools are built for: `screenshot` → decide →
`mouse` / `key` / `osascript` / `exec` → `screenshot` to confirm. SSH already gives you a shell;
this exists for what SSH cannot reach.

The browser part of the diagram is covered in [Browser tools](#browser-tools). The
Apple Events tier is drawn with a dotted arrow because it is planned and not built. The diagram shows
the macOS app. The Linux node is described in [`docs/linux-setup.md`](docs/linux-setup.md).

## Contents

- [Features](#features) · [Goal](#goal) · [Status and known limits](#status-and-known-limits) · [Quick start](#quick-start) · [Platforms](#platforms)
- [Tools](#tools) · [Auth](#auth) · [Network interfaces and ports](#network-interfaces-and-ports)
- [Reverse attach](#lending-this-mac-to-a-sandboxed-agent-reverse-attach) · [Switchboard](#serving-a-switchboard---switchboard) · [Browser tools](#browser-tools)
- Deploy & operate: [Download and install](#download-and-install) · [Upgrading from 0.13.x](#upgrading-from-013x-to-0140) · [Upgrading from 0.11](#upgrading-from-011-or-earlier) · [Build & test](#build--test-on-the-build-mac-the-laptop-never-compiles-swift) · [Deploy](#deploy-run-on-the-target) · [Menu bar](#menu-bar) · [Operate](#operate)
- Operator notes: [TCC & signing](#tcc-grants-survive-re-deploys-only-if-the-signature-does) · [Gotchas](#gotchas)
- Detail: [Docs index](docs/README.md) · [Upgrade guide](docs/upgrade-0.12.md) · [Browser tools guide](docs/browser-tools.md) · [UI tools](docs/ui-tools.md) · [Operator notes and gotchas](docs/operators.md)

Components: `oab-computer` is this package (Swift on macOS, zero deps; Rust on Linux). Browser
tools come from `@playwright/mcp`, which is not our code. On macOS the app installs, runs and
removes it for you (see [Browser tools](#browser-tools)); an
external one is the advanced option ([`poc/pw-mcp/README.md`](poc/pw-mcp/README.md)).
Design notes: [`docs/requirements/connect-closed-loop.md`](docs/requirements/connect-closed-loop.md).

## Goal

![OpenAB Computer overview: agents on your tailnet reach your own computers: a Mac or Linux node directly over the tailnet, or through a switchboard the node dials out to (no inbound port).](docs/images/oab-computer-overview.svg)

Let agents on your tailnet use your own computers, a Mac mini, a Linux mini PC or a Raspberry Pi,
once you have authorized or paired them with a token and a tool profile. An agent can drive the
browser and everything else you would do on that machine: build, compile and test, use the desktop,
and run everyday tasks. Each grant is per agent and can be revoked. The `observe` profile gives
read-only access (screenshot and system info), and `owner` gives full control. On macOS the full
tool set is available, including the accessibility-tree tools. On Linux the browser, shell,
screenshot, mouse and key tools are available, but the accessibility-tree tools are not yet
([#102](https://github.com/openabdev/openab-computer/issues/102)).

## Status and known limits

- macOS has `ui_snapshot` (0.9.0) and `ui_action` (0.10.0). Linux has neither yet; the AT-SPI port
  is deferred ([#102](https://github.com/openabdev/openab-computer/issues/102)).
- `owner` is not a security boundary ([#45](https://github.com/openabdev/openab-computer/issues/45)).
  Only `observe` is.
- Switchboard callers are authorized by bearer token only. Binding a caller to its tailnet identity
  is open ([openabdev/openab-sb#20](https://github.com/openabdev/openab-sb/issues/20)).
- Switchboard audit logs record `ui_action` values and `key` text in full unless openab-sb 0.2.2 or
  later is in use ([#14](https://github.com/openabdev/openab-sb/issues/14),
  [#16](https://github.com/openabdev/openab-sb/pull/16)).
- Browser tools use one persistent browser profile per computer, with its cookies and logins.
- The browser router in 0.12.0 has only the Playwright backend. The Apple Events tier is not built,
  and neither is the "use my installed Chrome" fallback if macOS refuses the downloaded Chromium.
  That fallback applies from the next release after 0.12.0
  ([#128](https://github.com/openabdev/openab-computer/issues/128)): your Chrome is then not
  version-pinned and not digest-checked by the app (see [What the app downloads](#what-the-app-downloads)).
- Linux in 0.12.0 and earlier has no managed browser tier: Playwright there is an external unit on
  `127.0.0.1:8794`. The managed tier ([#119](https://github.com/openabdev/openab-computer/issues/119),
  [ADR](docs/adr/linux-browser-tier.md)) comes in releases after 0.12.0; the tarball's installer and
  `oab-computer browser ...` then replace that unit. See [Linux setup](docs/linux-setup.md).
- The Linux installer asked for `wlrctl` in 0.12.0 and earlier, although nothing uses it, and exited 78 on
  Ubuntu arm64 where it is not packaged. It no longer asks for it
  ([#130](https://github.com/openabdev/openab-computer/issues/130)).
- <a id="known-limit-tailscale-194-login"></a>With Tailscale 1.94 the `.pkg` cannot read your
  Tailscale login and the install fails ("could not determine the Tailscale login")
  ([#188](https://github.com/openabdev/openab-computer/issues/188)).
  Workaround: run `install-prebuilt.sh <app> --allow-login <your-login>` (see
  [Download and install](#download-and-install)) so `--allow-login` is passed explicitly and both
  bearer and `tailscale whois` login checks apply.

## Quick start

**macOS** — download `oab-computer-VERSION-universal.pkg` from
[Releases](https://github.com/openabdev/openab-computer/releases), double-click, and follow the
permissions wizard ([details](#download-and-install); with Tailscale 1.94, see the
[known limit](#known-limit-tailscale-194-login)). Then point a caller at it. The file `~/.config/oab-computer/token` on the Mac holds the **bootstrap** bearer token: exchange it at `POST /auth/token` for a short-lived session token (900s default TTL) before calling `/mcp` or `/attach`:

```sh
BOOTSTRAP=$(ssh <host> 'cat ~/.config/oab-computer/token')
SESSION=$(curl -fsS -X POST https://<host>.<tailnet>.ts.net:8444/auth/token \
  -H "Authorization: Bearer $BOOTSTRAP" \
  | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')
```

For clients like `kiro-cli` 3.6 that take a static header in `~/.kiro/settings/mcp.json`, register the URL and put the minted session token in `headers.Authorization` (re-minting when it expires):

```sh
kiro-cli mcp add --name mac-mcp --url https://<host>.<tailnet>.ts.net:8444/mcp --scope global --timeout 30000
```

```json
{
  "mcpServers": {
    "mac-mcp": {
      "url": "https://<host>.<tailnet>.ts.net:8444/mcp",
      "timeout": 30000,
      "headers": {
        "Authorization": "Bearer <session token minted via POST /auth/token>"
      }
    }
  }
}
```

**Through a switchboard** (the usual path for a Mac that dials out): the caller uses the
switchboard's per-computer route and its own bearer token. The first call is `initialize`. If the
response sets `Mcp-Session-Id`, send that header on later calls.

```sh
curl -s https://<switchboard>.<tailnet>.ts.net/mcp/<computer> \
  -H "Authorization: Bearer <caller-token>" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"0"}}}'
```

**Linux** (Raspberry Pi, Intel mini PC) — one installer does the whole node
([full guide](docs/linux-setup.md)):

```sh
V=X.Y.Z   # a release after 0.12.0: this page describes its installer. 0.12.0 ships the older installer
         # (unauthenticated browser unit on 8794, root actions through sudo, exits 78 on Ubuntu arm64)
A=$(dpkg --print-architecture)   # arm64 | amd64
curl -fsSLO "https://github.com/openabdev/openab-computer/releases/download/v$V/oab-computer-$V-linux-$A.tar.gz"
tar xzf oab-computer-$V-linux-$A.tar.gz && cd oab-computer-$V-linux-$A
./install-linux.sh --apply-system-changes   # or run the printed sudo commands yourself
                                            # a box with no desktop: add --headless-seat
```

On both macOS and Linux, the direct-bind base URL is `https://<host>.<tailnet>.ts.net:8444` and the bootstrap bearer token is in
`~/.config/oab-computer/token` on the node (exchange it at `POST /auth/token` for a short-lived session token before calling `/mcp` or `/attach`).

## Platforms

| | macOS | Linux |
|---|---|---|
| Implementation | Swift (Network.framework + ScreenCaptureKit) | Rust (`poc/reverse-attach-linux/`) |
| Screen / input | ScreenCaptureKit · CGEvent, gated by TCC | grim (JPEG encoded in-process) · wlroots virtual pointer · wtype on a wlroots seat (labwc, sway) |
| Shell | `exec` / `exec_start*` (`zsh -f`) | `bash` / `exec_start*` (`bash -c`) |
| Apps | `osascript` / JXA | — (use `bash`: `gdbus`, `xdg-open`) |
| Accessibility tree (`ui_snapshot` / `ui_action`) | ✅ (0.9.0 / 0.10.0) | deferred ([#102](https://github.com/openabdev/openab-computer/issues/102)) |
| Browser tools | managed Playwright (installed from the wizard, stdio child, no port) or external via `--upstream` | managed Playwright (`oab-computer browser install`, stdio child, no port) after 0.12.0; external unit on loopback `8794` in 0.12.0 and earlier ([#119](https://github.com/openabdev/openab-computer/issues/119)) |
| Reverse attach | ✅ | ✅ |
| Install | signed/notarized `.pkg` | `-linux-{arm64,amd64}.tar.gz` + `install-linux.sh` |
| Guide | this README | [`docs/linux-setup.md`](docs/linux-setup.md) |

The rest of this README is the macOS reference; the two platforms share the wire contract, auth
and reverse-attach shape, so callers configure them identically. On Linux the job tools
(`exec_start`, `exec_poll`, `exec_list`, `exec_cancel`) take the same arguments and return the
same `structuredContent`; their logs are under `$XDG_STATE_HOME/oab-computer/jobs/`
(default `~/.local/state/…`), and they are `owner`-only there too
([`docs/linux-setup.md`](docs/linux-setup.md#background-jobs)).

## Tools

| tool | what | notes |
|---|---|---|
| `sys_info` | host, OS, chip, displays, tailnet IPs, console user, TCC status | call first; tells the model what will work |
| `exec` | `zsh -f -c <command>` as the desktop user | `cwd` (a leading `~` is expanded and validated — a missing dir or unreadable external volume returns a clear error, not a hang), `env`, `timeout_secs` (≤600), `max_output_bytes` (≤1 MiB/stream). Spawned with `POSIX_SPAWN_SETSID`; timeout → `killpg` → exit 137, `timed_out=true`. `structuredContent` carries exit/stdout/stderr/duration. Use for commands that finish in seconds |
| `exec_start` | start a background job, return a `job_id` immediately | for work that outlives one request (release builds). Same shell/session/TCC as `exec`; `cwd`, `env`, `timeout_secs` (0 = no timeout, stop via `exec_cancel`). stdout/stderr are tee'd to `~/Library/Logs/oab-computer/jobs/<job_id>.out`/`.err` (never truncated; survive after the job is forgotten; `tail -f`-able) |
| `exec_poll` | fetch a job's state + incremental output | `job_id`, optional `stdout_since`/`stderr_since` byte offsets (from the prior poll) for only-new output; reads from the log files by seek. Terminal `state` (`exited`/`killed`) carries `exit_code`; `out_path`/`err_path` point at the files |
| `exec_list` | all running jobs + the 10 most recently finished | recover a forgotten `job_id` or see what is running; each entry has state, pid, exit_code, command, cwd, timestamps, stdout/stderr byte sizes |
| `exec_cancel` | stop a running job (or drop a finished one) | `job_id`, `signal` `KILL` (default) / `TERM` — signals the whole process group; poll once more for final output. Finished jobs are dropped from the registry (log files stay on disk) |
| `screenshot` | ScreenCaptureKit → JPEG/PNG as MCP `image` content | `display`, `scale` (px per point, default 1.0), `region` {x,y,w,h} crop in points, `format`, `quality`. Needs Screen Recording TCC. Read small UI text with `region` + `scale: 2` |
| `ui_snapshot` | Accessibility tree of a native app's window, read-only | Read-only. `owner` only. Targets the frontmost window by default; arguments, bounds and masking are in [docs/ui-tools.md](docs/ui-tools.md#ui_snapshot). Needs Accessibility TCC. macOS only |
| `ui_action` | Act on a `ui_snapshot` node by ref, without moving the pointer | `owner` only. Actions: `press`, `set_value`, `focus`, `show_menu`, `confirm`, `cancel`, `increment`, `decrement`. Refs are tied to a snapshot; stale refs are refused. No pointer movement; `activate: true` is opt-in. Secure fields are refused over a switchboard by default. Full detail: [docs/ui-tools.md](docs/ui-tools.md#ui_action). Needs Accessibility TCC. macOS only |
| `mouse` | CGEvent: `move` `click` `double_click` `right_click` `drag` `scroll` | coordinates in display points = screenshot pixels at scale 1. `modifiers`. Needs Accessibility TCC |
| `key` | CGEvent: `type` (unicode, layout-independent) / `press` combos (`cmd+shift+4`) | Needs Accessibility TCC |
| `osascript` | AppleScript / JXA via `/usr/bin/osascript` in the GUI session | `timeout_secs` (default 15). First script against an app raises an Automation consent dialog on the Mac — screenshot, then `mouse` click Allow |
| `browser_*` (32) | Playwright browser tools, `owner` only (`observe` sees none) | On macOS they go through the browser router to the managed or external Playwright; on Linux (after 0.12.0) they come from the managed Playwright, and in 0.12.0 and earlier from the external one (`MCP_UPSTREAM`). Names are listed below the table. `browser_evaluate` runs arbitrary code in the page and `browser_run_code_unsafe` in Node, both in the computer's persistent profile. See [Browser tools](#browser-tools) and [docs/tool-profiles.md](docs/tool-profiles.md) |

The 32 `browser_*` names, grouped by how well the planned Apple Events tier could serve them
(`BrowserToolCatalog`). That tier is not built in 0.12.0, so today every call goes to Playwright and the
grouping only shows what a later tier could cover:

| Planned Apple Events support | Tools |
|---|---|
| full | `browser_navigate`, `browser_navigate_back`, `browser_fill_form`, `browser_select_option`, `browser_wait_for`, `browser_close` |
| limited | `browser_snapshot`, `browser_find`, `browser_click`, `browser_type`, `browser_press_key`, `browser_hover`, `browser_tabs`, `browser_resize`, `browser_evaluate`, `browser_mouse_wheel` |
| none | `browser_take_screenshot`, `browser_console_messages`, `browser_run_code_unsafe`, `browser_file_upload`, `browser_drop`, `browser_pdf_save`, `browser_network_requests`, `browser_network_request`, `browser_handle_dialog`, `browser_emulate_media`, `browser_drag`, `browser_mouse_move_xy`, `browser_mouse_click_xy`, `browser_mouse_drag_xy`, `browser_mouse_down`, `browser_mouse_up` |

Which tool reads the screen: `browser_snapshot` for web pages, `ui_snapshot` for native apps
(exact roles, titles and frames, cheaper than reading an image), and `screenshot` + `mouse` for
custom-drawn or canvas content that has no accessibility tree. A `ui_snapshot` contains field
values and on-screen text (secure text fields are masked, other fields are not), so a caller
that stores snapshots must mask them first. An element whose role cannot be read is kept as a
leaf with no value and no children, since it cannot be ruled out as a secure field.

To act on a native app without taking the pointer: `ui_snapshot` → `ui_action {snapshot_id, ref,
action}` → `ui_snapshot` again to confirm. `set_value` replaces the whole value, and some apps
commit a field only on `confirm` or when focus moves. Drags, gestures and custom-drawn content
that has no accessibility node stay on `screenshot` + `mouse`. Ref containment and stale-ref
rules are in [docs/ui-tools.md](docs/ui-tools.md#refs-and-stale-refs).

The loop the tools are designed for: `screenshot` → decide → `mouse`/`key`/`osascript` → `screenshot` to confirm.
Verified 2026-09-22 from the laptop: open TextEdit, type a line, read it back, close via the save
sheet's Delete button located from a screenshot, quit — 0.15–0.8 s per call.

Planned: a streaming capture sink for OpenAB Connect (see requirement doc).

## Auth

Evaluated per request in `AuthPolicy`; the server refuses to start with nothing configured.
Configured checks are **AND**-combined: a request must pass every check that is set.

- `--allow-login <email>` — matches the caller's Tailscale login case-insensitively (both sides are
  lowercased; the principal logged is the lowercased login). On macOS direct-bind, the daemon strips
  any client-supplied identity headers and resolves the peer's login first-hand via `tailscale whois`
  with a Tailscale WhoIs check against the caller's tailnet identity.
- `--allow-tag <tag[@node]>` — repeatable tag-based allow-list entry that coexists with
  `--allow-login` (pure either-match: matching **any** login entry **or** **any** tag entry,
  bound or unbound, allows the caller).
  - Unbound form: `--allow-tag tag:computer` allows any caller carrying `tag:computer`.
  - Node-bound form: `--allow-tag tag:computer@nExampleNode123` (or `--allow-tag tag:computer@workstation`)
    allows only that specific node ID (exact match) or first DNS label (case-insensitive) carrying
    `tag:computer`. Optional `id:` / `name:` prefixes remove the fallback ambiguity:
    `--allow-tag tag:computer@id:nExampleNode123` matches only `Node.StableID` (exact), and
    `--allow-tag tag:computer@name:workstation` matches only the first DNS label (case-insensitive;
    prefixes must be lowercase `id:` / `name:` — uppercase `ID:` / `NAME:` are treated as legacy
    unprefixed values. Name matching uses ASCII folding on Linux/Rust and Unicode `lowercased()` on
    macOS/Swift, which agree for ASCII DNS labels).
    When both a bound and an unbound entry match the same caller tag, the more specific `tag+node`
    match is reported in audit output.
  - On Linux direct-bind, the same syntax is accepted as a comma-separated list in `MCP_REQUIRE_TAG`
    (e.g. `MCP_REQUIRE_TAG=tag:computer` or `MCP_REQUIRE_TAG=tag:computer@nExampleNode123,tag:agent@worker-1`).
  - Audit records record `match_kind` (`login`, `tag`, or `tag+node`) plus `matched_tag` and
    `matched_node` when applicable, and emit distinct deny reasons (`tag-node-mismatch`,
    `tag-not-in-allow-list`, `tagged-node-no-user`, `no-whois`, `login-not-in-allow-list`;
    allow reasons: `user-matched`, `tag-matched`, `tag-node-matched`, `no-binding`).
  - Worked example (macOS, allow both a user login and any `tag:computer` peer):
    ```bash
    oab-computer --allow-login alice@example.com --allow-tag tag:computer --token-file ~/.config/oab-computer/token
    ```
  - Worked example (Linux, allow a login and a node-bound `tag:computer` peer):
    ```bash
    MCP_WHOIS_MODE=enforce MCP_REQUIRE_USER=alice@example.com MCP_REQUIRE_TAG=tag:computer@nExampleNode123
    ```
- `--token <s>` / `--token-file <p>` — configures the **bootstrap** bearer credential, required with `Authorization: Bearer` (constant-time compared; mandatory on macOS direct-bind). The token after the `Bearer` scheme (case-insensitive) must match byte for byte; whitespace around the whole header value is stripped by the HTTP parser, nothing inside it is.
  **Bootstrap vs. session tokens:** the static file token is a **bootstrap credential only** — it is accepted **only** at `POST /auth/token` (together with `tailscale whois` / `--allow-login`) to mint a short-lived session token (900s default TTL, 3600s max). Data-plane endpoints (`/mcp`, `/attach`, `/connect-room`) **reject** the raw bootstrap token with `401 Unauthorized` and require a minted session token.
  **The installer (`install-prebuilt.sh`, which the `.pkg` and `deploy.sh` both run) generates the bootstrap token at
  `~/.config/oab-computer/token` (mode 600) and passes `--token-file`**, so the deployed agent requires *both* an allow-listed Tailscale login *and* the
  bootstrap bearer token to mint a session token. This is defence-in-depth: a leaked tailnet auth key that enrols a node as
  your Tailscale login passes the login check but still gets `401` without the bootstrap token (verified
  2026-09-23: no token → 401, correct token → 200, wrong token → 401). The bootstrap token is stable across
  re-deploys; rotate by deleting `~/.config/oab-computer/token` (macOS) and re-deploying (or `oab-computer rotate-token`, which also revokes active session tokens). The first 0.12 run copies a 0.11 token from `~/.config/oab-instance-mcp/token` once, when `~/.config/oab-computer` is created; after that the old file is never read again, so a deleted token is not restored from it. The menu bar shows a masked form and
  copies the full bootstrap token (see below); it is never written to `agent.log`.
- `/healthz` is unauthenticated and says only `ok`.
- Loopback flags (`--host`, `--port`, `--insecure-local`, `--direct-bind`) were retired in `0.14.0`; local scripts should exchange the bootstrap token at `POST /auth/token` for a short-lived session token and target `https://<host>.<tailnet>.ts.net:8444/mcp` with `Authorization: Bearer <session-token>`. Note: until OpenAB Connect / static-header clients automate `POST /auth/token`, this is a transitional breaking change for static-header callers, which must manually re-mint a session token on `401` or after the 900s default TTL.

Trust model: `exec` is a full shell as the logged-in user. `/mcp` is "my CLI on my Mac". A
sandboxed agent never gets `/mcp`; it gets a **reverse attach** under the `observe` or `owner`
profile (below).

## Network interfaces and ports

On macOS (`0.14.0+`, #288), tailnet direct-bind (`:8444`, daemon-issued TLS via `tailscale cert`,
first-hand `tailscale whois`) is the sole network listener. The `127.0.0.1:8795` loopback listener
and `tailscale serve` `:8444` management are retired; if no tailnet IPv4 address is available,
no network listener is started.

### Listening sockets

| Address:port | Protocol | Who can reach it | What it is for | How it is enabled | Auth |
|---|---|---|---|---|---|
| `<tailnet-ipv4>:8444` (`--direct-bind-port`; `--path` for `/mcp`) | HTTPS (TLS via `tailscale cert`), HTTP/1.1 | Your tailnet only | `/auth/token` (POST, DELETE), `/mcp` (POST, DELETE), `/attach` (reverse attach; off with `--no-attach`), `/healthz`. Anything else is 404 | Always on when a tailnet IPv4 address exists (no opt-out, no loopback fallback) | `POST /auth/token`: bootstrap bearer (`--token` / `--token-file`) + `tailscale whois`. `/mcp` and `/attach`: short-lived session token minted via `POST /auth/token` + `tailscale whois`. `/healthz`: none |
| `127.0.0.1:8794` | TCP, HTTP | Processes on this Mac only. Other machines reach the browser tools only through the app's `--upstream` | Playwright MCP, a **separate process** the app only connects to (`--upstream`). It has no `:8443` or other tailnet access path | Its own LaunchAgent (`poc/pw-mcp/install.sh`), which binds `--host 127.0.0.1` and creates no `tailscale serve` mapping. The app never starts this one. The *managed* Playwright (see [Browser tools](#browser-tools)) is a different thing: a child over stdio that listens on nothing | None in Playwright. The app's [Auth](#auth) applies to callers before it relays browser tools |

The macOS app opens one listening socket (when a tailnet IPv4 address exists). It uses no UDP and no Unix domain sockets. The tables here describe the macOS app; the Linux node's listeners are in
[Linux setup](docs/linux-setup.md#ports) and in the section "macOS app and Linux node" below. The macOS
app and installer no longer create any `tailscale serve` `:8444` mapping. Older versions of
`poc/pw-mcp/install.sh` did (`tailscale serve --bg --https=8443 http://127.0.0.1:8794`), which put
the unauthenticated Playwright MCP on your whole tailnet. Re-running the new installer does **not**
auto-remove `:8443` mappings (automatic cleanup only checks `:8444`). Check for it and remove it on
any Mac that ran the old Playwright installer:

```sh
tailscale serve status              # look for :8443 pointing at http://127.0.0.1:8794
tailscale serve --https=8443 off    # remove only that mapping
```

Browser tools keep working afterwards, because the app reaches Playwright over loopback.

### Upgrading from 0.13.x to 0.14.0

- **Migrated automatically by the `.pkg` / `install-prebuilt.sh`:**
  - Rewrites `~/Library/LaunchAgents/dev.openab.computer.plist` to the `0.14.0` flag set (drops retired `--port`, `--direct-bind`, `--host`, and `--insecure-local` flags; writes `--allow-login`, `--token-file`, `--direct-bind-port`, and `--public-url`, and re-derives `--upstream` from the Playwright agent and `--switchboard*` from the saved switchboard config files). **Note:** customized plist flags do not survive a `.pkg` rebuild — `postinstall` hard-codes `--allow-login auto` and recomputes `--direct-bind-port` and `--public-url`.
  - Preserves `~/.config/oab-computer/token`.
  - Inspects `tailscale serve status` and removes `:8444` automatically (`tailscale serve --https=8444 off`) when it matches the historical app-created shape — a single `(tailnet only)` stanza (never Funnel) with a single `|-- /` proxy handler targeting `http://127.0.0.1:8795`, `http://[::1]:8795`, or `http://localhost:8795` with no subpath — and appends a `tailscale_serve_8444_removed` audit record to `~/Library/Application Support/oab-computer/audit.jsonl` (mode `600`). Funnel, subpath, multi-handler, or user-managed `:8444` mappings are left untouched with a warning.
  - Surfaces upgrade migration notes and warnings (retired loopback flags, `:8444` removal or untouched `:8444` warning, legacy `0.11` agents, retired `desktop` switchboard profile, signing-requirement changes) in `~/Library/Application Support/oab-computer/migration-notes.json` (mode `600`), shown automatically once in the **Upgrade Migration Notes** GUI window on first menu-bar launch after upgrade (without changing CLI installer output). Reopen anytime via **Upgrade Migration Notes…** in the menu bar; no window is shown when no migration notes are pending.
- **Preserved by the signing identity:** macOS TCC permissions (Screen Recording, Accessibility, Full Disk Access) survive upgrades between Developer-ID signed releases without re-granting.
- **What to verify after upgrading:**
  - `launchctl print "gui/$(id -u)/dev.openab.computer"` shows the LaunchAgent running (not crash-looping with exit 64).
  - Re-apply any custom LaunchAgent flags (e.g. via `install-prebuilt.sh`) if you previously customized the plist.
  - `curl -fsS https://<host>.<tailnet>.ts.net:8444/healthz` prints `ok`.
  - `tailscale serve status` shows no unwanted `:8444` or legacy `:8443` Playwright mappings.

### Outbound connections

| What | To where | When | What it is for |
|---|---|---|---|
| On-demand Playwright install, HTTPS | The app's own downloads (Node, Chromium) go to `nodejs.org` and `storage.googleapis.com` and refuse redirects to any other host. The downloaded Node's `npm ci` then connects to `registry.npmjs.org`; the app does not bound or inspect npm's connections or redirects, and the lockfile pins every package to that host and to a `sha512` digest. The install's final health check also starts the installed Chromium once, and its own connections are Chromium's (see below) | Only when you choose to install or update Playwright (the install step is offered, pre-checked, and you can uncheck it). Never at launch, never in the background | Download Node, the pinned `@playwright/mcp` and the pinned Chromium. See [What the app downloads](#what-the-app-downloads) |
| Upstream MCP, HTTP(S) | The URL given to `--upstream`. The installer uses `http://127.0.0.1:8794/mcp`. The app does not require loopback | Only with `--upstream`. The installer adds it when the Playwright agent is loaded | Browser tools |
| Switchboard, WebSocket | `wss://<switchboard-host>.<tailnet>.ts.net/vm/attach`. `ws://` only to loopback | Only with `--switchboard` or a saved switchboard config. Redials for the life of the process | [Serving a switchboard](#serving-a-switchboard---switchboard) |
| Reverse attach, WebSocket | `ws(s)://<runtime>/tools/attach/<session>`. The runtime and port come from the grant | Only after a `POST /attach` (`observe`) or a locally created owner grant. Saved `observe` grants are redialled at launch; owner grants are memory only and are cleared by a restart | [Reverse attach](#lending-this-mac-to-a-sandboxed-agent-reverse-attach) |
| Mint call, HTTP(S) | `http(s)://<runtime>/admin/sessions/<session>/tools-attach` | Only when the `/attach` body carries an `admin_credential` (`observe`), or when an owner grant is created from the menu bar's **Create owner grant…** on macOS. On Linux, `oab-computer owner create` makes no mint call: the operator mints the secret at the pod and the CLI posts it to the local owner socket | Get a one-time attach secret |
| `tailscale status --self --peers=false --json` | Local child process (read-only) | On the no-flag first-run launch, on every menu-bar launch with an allow list (to read the login), when the app reads the existing mapping at launch, and when resolving direct-bind status | Find your Tailscale login and tailnet name, and tell whether `tailscaled` is running |
| `tailscale status --json` | Local child process (read-only) | Only when the login is looked up and the self-only status above has no user entry for this node, as with Tailscale 1.94.1 on macOS ([#188](https://github.com/openabdev/openab-computer/issues/188)). The installer does the same. This output lists every peer; the app reads only the login of this node from it | Find your Tailscale login |
| `tailscale ip -4` | Local child process (read-only) | On direct-bind listener startup and every 30 s tick | Resolve the node's tailnet IPv4 address (`100.64.0.0/10`) to bind |
| `tailscale cert --cert-file … --key-file … <fqdn>` | Local child process | At launch and every 12 hours (10 min retry on failure) | Issue or renew the node's TLS certificate for direct-bind `:8444` |
| `tailscale whois --json <peer-ip>` | Local child process (read-only) | On each direct-bind connection when `--allow-login` or audit logging runs | Verify the caller's tailnet login identity |

The menu bar and the permission wizard also start local processes (`open`, `launchctl`, a
`--permission-check` re-run of the app). These make no network connections.

### What the app downloads

This section is about the macOS app. The Linux install downloads the same three pinned things (Linux builds, about 259 MB, see [Linux setup](docs/linux-setup.md#what-the-install-downloads)).

Nothing is bundled in the app and nothing is fetched until you ask. The on-demand Playwright install
downloads three things into `~/Library/Application Support/oab-computer/playwright/` (never inside
the app bundle), for the architecture of this Mac:

| What | From | Version |
|---|---|---|
| Node.js (includes `npm`) | `https://nodejs.org/dist/v24.22.3/` | 24.22.3 |
| `@playwright/mcp` and its dependencies (3 npm packages) | `https://registry.npmjs.org/`, fetched by the downloaded Node's `npm ci --ignore-scripts` | 0.0.82 (with `playwright-core` 1.64.0-alpha-1789764292000) |
| Chromium (Chrome for Testing) | `https://storage.googleapis.com/chrome-for-testing-public/154.0.8037.0/` | 154.0.8037.0 |

Download: about 249 MB (Apple silicon) or 260 MB (Intel). On disk once installed: about 593 MB (Apple silicon) or 606 MB (Intel).
While it runs, the install needs the downloads plus the unpacked files, so about 842 MB of free space on Apple silicon
(about 867 MB on Intel), and an internet connection. The check is the larger of three times the download and the download plus the
unpacked size. It is not the 593 MB figure: that is what remains afterwards.

- Every file is checked against sizes and SHA-256 digests built into the signed app, **before** it is
  extracted. The npm packages are checked against a lockfile built into the app (`sha512` integrity
  for each package, all from `registry.npmjs.org`). The downloaded Node must also pass a code-signature
  check against the Node.js release team. A mismatch installs nothing.
- Archives are checked before anything is written (no absolute paths, `..`, links that leave the
  folder, devices, or oversize entries) and are extracted by the app itself, not by `tar` or `unzip`.
- `npm` makes its own connections to `registry.npmjs.org`; the app's host list does not bound `npm`,
  which is why the lockfile allows no other host.
- The app never adds or removes `com.apple.quarantine`. If macOS refuses to run the downloaded
  browser, the install stops with that message.
- **After 0.12.0 (applies from the next release):** if the stop was macOS refusing the downloaded
  Chromium and Google Chrome is installed, the page and the menu also offer **Use my installed Google
  Chrome**. It asks first. Playwright then drives your Chrome program with this app's own browser
  profile (`playwright/profile`), never your Chrome profile. Only Node.js and the Playwright MCP
  server are downloaded and checked as above; **Chromium is not downloaded, and your Chrome is not
  version-pinned and no digest of it is checked by the app**, so whatever version you have is what
  agents drive, including after Chrome updates itself. What the app does check, at install and
  again when it starts the browser: the app is `Google Chrome.app` in `/Applications` or
  `~/Applications` (not a link, not Chromium, Chrome Beta or another fork), it carries Google LLC's code signature
  (requirement `identifier "com.google.Chrome"`, an Apple-rooted chain, a Developer ID Application
  leaf and team `EQHXZ8M8AV`), and its major version is 120 or newer. If a check fails the browser tools stop
  until it passes. The choice is stored in `install.json`; the menu shows it with the version read
  from the Chrome bundle and a way back to the downloaded Chromium. Remove Playwright removes that
  choice as a setting. The app never copies, moves, changes or deletes Chrome, and never touches its profile.
- The Chromium it installs is a browser: the connections it makes while running (the pages it opens, and any background service Chrome for Testing contacts) are Chromium's, not the installer's, and the app does not bound them. On the pinned build it opened no listening TCP or UDP socket, and it exits when its stdin closes.
- The install adds no LaunchAgent and no listener. An update is only ever offered, never applied
  silently. Removing Playwright deletes the version folders that carry the installer's marker (even when `install.json` is unreadable, invalid or hand-made), and also the browser profile and its cookies when the installer's own, readable `install.json` confirms it created that profile (a profile or output folder that already existed is never used: install stops and leaves it alone). A hand-made `install.json` is never replaced or removed: install refuses and remove leaves it alone (a version folder carrying the installer's marker is still removed). An `install.json` that is unreadable or invalid proves nothing, so remove leaves it and the profile and output folder too, even if this app created them.
- The numbers above come from the manifest in `release/playwright-pins/`; the release check
  (`scripts/playwright-pins.py`, run in CI) fails if they drift.

### What the app never does

This is about the macOS app process. Tools such as `exec` start child processes that can do anything
your user can.

- It opens no UDP socket and no Unix domain socket.
- It never binds `127.0.0.1`, `0.0.0.0`, or a LAN interface — it binds only the node's tailnet IPv4 address (`100.64.0.0/10`) with daemon-issued TLS (`tailscale cert`), and starts no network listener if no tailnet address exists.
- It never runs `tailscale serve`, `tailscale funnel`, `tailscale up`, or `tailscale set`.
- Nothing in the menu's Network section probes a port or changes a setting. The rows are read from
  the app's own state.
- On the switchboard path it dials out and opens no extra listener.
- It downloads nothing at launch and nothing in the background. The only download is the on-demand Playwright install, which runs when you ask for it and is listed under [What the app downloads](#what-the-app-downloads).
- It never adds or removes `com.apple.quarantine` on anything it downloads.

### Exposing it

Direct-bind on `<tailnet-ipv4>:8444` is always on when a tailnet IPv4 address and certificate are
available (no opt-out flag, no loopback fallback). If Tailscale is not logged in or no tailnet
address exists, no network listener is started and the daemon retries every 30 s.

A caller must pass every configured check. The bearer token (`--token` / `--token-file`) is always
required, and when `--allow-login` is configured the caller's identity from `tailscale whois` must
also be on the allow list (client-supplied identity headers are stripped). Playwright MCP has no auth
of its own, so it stays on loopback (or stdio when managed) and is reached only through the app.

### What the menu shows

The menu bar item has a **Network** section with one row for each of the app's own listener and connections described above. The rows come
from the app's own state (`--direct-bind-port`, `--upstream`, the resolved tailnet FQDN from `DirectBindRenewal`, and its
attach manager), not from a port scan. The menu connects to nothing to fill them in. When no tailnet
address is available yet, the `Tailnet MCP` row reads `not listening (waiting for tailnet address)`.
Example:

```
Network
Tailnet MCP: https://<host>.<tailnet>.ts.net:8444/mcp (tailnet only)
Browser tools: Playwright ready
Switchboard: not configured
Reverse attach: 0 live grants
```

The `Tailnet MCP` row comes from `DirectBindRenewal` (or `--public-url` if configured).
The Browser tools row says "this Mac only" about the app's own `--upstream` address. Playwright has
no tailnet mapping; the note under the table above covers older installs.

Clicking the top URL or the `Tailnet MCP` row copies it. Browser tools
shows the external `--upstream browser` address (and says "(remote)" for a
non-loopback host), or, with no such upstream, the managed Playwright state ("Playwright ready", "Playwright not installed", "Playwright install not usable" or "Playwright unavailable"),
for example `Browser tools: Playwright ready`. Reverse attach reads "off" with `--no-attach`. The Switchboard actions (Configure, Reconnect, Disconnect & forget)
stay in the menu after the permissions block.

### macOS app and Linux node

The Linux node (`poc/reverse-attach-linux/`) is direct-only, matching macOS: direct tailnet HTTPS on port `8444` (`MCP_DIRECT_BIND_PORT`, default `8444`, `tailscale cert` TLS, first-hand `tailscale whois`) is its sole network listener, with no loopback HTTP listener and no `tailscale serve` `:8444` proxy. After 0.12.0 the browser is a managed child with no TCP or UDP port of its own (it holds
two private Unix sockets in its own `0700` temporary directory, which the status self-check and the release smoke hold to the rule in
[Linux setup](docs/linux-setup.md#ports)); historical `0.12.0` and earlier, and any host that still runs the old
browser unit, also had a Playwright listener on `8794` with no authentication. The differences from
macOS:

- It is direct-only (configured via `MCP_DIRECT_BIND_PORT`, default `8444`). Passing `MCP_DIRECT_BIND=off` or `--access-mode serve` is refused with exit 64, and permanent bind errors (`EADDRINUSE`, `EACCES`) exit non-zero.
- `/attach` is always on. There is no `--no-attach`.
- There is no switchboard and no menu bar.
- The Linux node does use a Unix domain socket: it connects, as a client, to the Wayland socket for
  display and pointer control. The daemon itself listens on one: `owner.sock` (`$XDG_STATE_HOME/oab-computer/owner.sock`, else
  `~/.local/state/oab-computer/owner.sock`), the local-only route behind `oab-computer owner create`, which `/attach` cannot reach. The managed browser's process
  tree holds two listening Unix sockets of its own in a private `0700` directory (see above).
- The mint call follows the runtime scheme: `ws://` mints over `http://`, `wss://` over `https://` with the system trust roots.

0.12.0 and earlier, and any host that still runs the old browser unit:

- 0.12.0 and earlier: `install-linux.sh` runs `sudo tailscale serve` when passwordless sudo exists, and installs
  `oab-computer-pw-mcp.service` on unauthenticated `127.0.0.1:8794` plus an `MCP_UPSTREAM` line when
  `node` and `npm` exist, unless `--no-browser` is given.
- A host that still runs an old browser unit has an **unauthenticated** port 8794: any local user on
  this node can call every browser tool there, including `browser_run_code_unsafe` (arbitrary Node
  code). The installer warns with the exact `systemctl --user disable --now <unit>` command and does
  not touch the unit; see [Upgrading a host that already has a browser unit](docs/linux-setup.md#upgrading-a-host-that-already-has-a-browser-unit)
  and, for the procedure with its rollback, [the cutover guide](docs/linux-cutover.md).

After 0.12.0 (`main`, the first release that contains these; 0.12.0 does not):

- Historical (`0.12.0`–`0.15.0`): `0.12.0` and earlier ran `sudo tailscale serve` and installed `oab-computer-pw-mcp.service`; `0.13`–`0.15.0` defaulted to `tailscale serve` `:8444` with `--access-mode direct` opt-in. Starting with direct-only Linux, `install-linux.sh` prints each root action (`tailscale set --operator`, removing any stale `tailscale serve` mapping, `loginctl enable-linger`, the AppArmor profile, missing libraries, fonts) with its exact command and reason, runs them with `--apply-system-changes` (or only the browser preflight subset — AppArmor profile, missing libraries — with `--apply-browser-root-actions`), and blocks if a stale `tailscale serve` mapping is present without `--apply-system-changes`.
- After 0.12.0, `install-linux.sh` downloads nothing without consent. On a terminal it shows what the browser
  install downloads and asks `[Y/n]`; with no terminal it downloads only with `--browser managed` or
  `--yes`; `--browser none` (or `--no-browser`) skips it. It writes no browser unit and no
  `MCP_UPSTREAM` line. What is downloaded, how big and where it goes is in
  [Linux setup](docs/linux-setup.md#what-the-install-downloads); it matches the macOS table above
  except for the per-architecture sizes, the install root below, and that the downloaded Node.js gets no code-signature check on Linux (only the pinned SHA-256)
  and there is no quarantine step. The install root is `${XDG_DATA_HOME:-$HOME/.local/share}/oab-computer/playwright/`,
  and `oab-computer browser remove` deletes only what carries the installer's marker.
- `MCP_UPSTREAM` takes plain `http://` URLs only, and every `name=url` entry the daemon uses must be a literal loopback
  `http://127.0.0.1:<port>` or `http://[::1]:<port>` URL: any other host stops the daemon with exit 64. A `browser=` entry that a managed install ignores is not checked.
  A managed install wins over a `browser=` entry unless `MCP_BROWSER_BACKEND=external` is set.
- After 0.12.0, sign in once, for a login the browser keeps: `ssh -t <node> '~/.local/oab-computer/oab-computer browser signin'`
  ([Sign in](docs/linux-setup.md#sign-in)). The profile is obfuscated with `--password-store=basic`,
  not strongly encrypted.

## Lending this Mac to a sandboxed agent (reverse attach)

An agent in an `openab-pty` session cannot reach this Mac — the pod has no tailnet egress by design
(it does reach the internet, for its model API, git and package registries). So
**this Mac dials the pod** and serves MCP over that socket with a narrowed tool list. Design:
[`docs/adr/reverse-attach.md`](docs/adr/reverse-attach.md); wire contract: openab-pty
`CLIENT-CONTRACT.md` §9.

```
  Connect / Remote ──POST /attach (your credential)──► this Mac ──WS dials in──► openab-pty pod
                                                                                    └─► CLI in the session
```

```sh
# "lend my Mac to session laptop for an hour, look only"; the Mac mints the attach secret at
# the runtime with its admin credential (used once, not stored) and dials in. This route is
# observe-only: "owner" returns 403. Owner grants are created on the computer itself, by the macOS
# menu bar action or the Linux `oab-computer owner create` CLI (see docs/tool-profiles.md).
BOOTSTRAP=$(ssh <host> 'cat ~/.config/oab-computer/token')
SESSION_TOKEN=$(curl -fsS -X POST -H "Authorization: Bearer $BOOTSTRAP" \
  https://<host>.<tailnet>.ts.net:8444/auth/token \
  | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')
curl -s -X POST -H "Authorization: Bearer $SESSION_TOKEN" -H 'Content-Type: application/json' \
  -d '{"runtime":"ws://<pod>.<tailnet>.ts.net:8090","session":"laptop","profile":"observe",
       "ttl_secs":3600,"admin_credential":"<openab-pty admin credential>"}' \
  https://<host>.<tailnet>.ts.net:8444/attach
# → 202 {"id":"…","profile":"observe","requested_profile":"observe","state":"idle"|"attached",…}
#   GET /attach lists · DELETE /attach/{id} revokes
```

- **`/attach` uses the same `AuthPolicy` as `/mcp`** — the human's tailnet login + minted session token (exchanged from the bootstrap credential via `POST /auth/token`). The grant
  lives on this Mac; the phone can be put away after the tap.
- **Profiles** are per grant and fixed for its life. There are two
  ([#59](https://github.com/openabdev/openab-computer/issues/59)): `owner` = every local tool and
  every browser tool; `observe` = `sys_info` + `screenshot` only. A request without `profile` gets
  `observe`. Any other value is a 400 `profile must be one of [owner, observe]`, including the
  removed name `sandbox`. The retired `desktop` runs as `observe` and the grant says so
  (`requested_profile`, `warning`); see
  [Upgrading from 0.8.x](docs/tool-profiles.md#upgrading-from-08x-59). Hidden tools are absent
  from `tools/list`, and a forced `tools/call` is an *unknown tool* error. Widening is a new
  grant. Full per-profile tool lists: [`docs/tool-profiles.md`](docs/tool-profiles.md).
- ⚠️ **`owner` is not a security boundary; only `observe` is**
  ([#45](https://github.com/openabdev/openab-computer/issues/45)). `owner` includes a shell in
  several forms (`exec`, `osascript`, `key`, `mouse`), and the browser tools run with this
  computer's logged-in browser profile. Filtering text cannot fix this. When an agent needs full
  control, **lend a dedicated computer** (a Linux hands node or a throwaway VM), not the Mac you
  work on. `ProfileBoundaryTests` fails any profile that claims to be narrower while still allowing
  a shell-capable tool.
- Either `secret` (already minted by the operator at the runtime) or `admin_credential` (the Mac
  mints, TTL is the runtime's) — exactly one. A new grant for the same runtime+session replaces the
  old one; that is renewal. `ttl_secs` is forwarded all the way to the runtime (not just held by
  the Mac). For `observe` grants, Connect/Remote offer exactly 1/2/4/12/24 hours and OpenAB Computer by default accepts up to 24h.
  The stored deadline follows what the runtime granted: the shorter of the requested lease and the
  runtime's `expires_in_secs` (`min(requested, 24h)` when the runtime reports none).
- **Local-only owner grants vs. optional longer `observe` leases:** `owner` grants are created locally only
  (macOS menu bar **Create owner grant…**; Linux `oab-computer owner create`), are memory-only, are cleared on restart, and are capped at 365 days; `POST /attach` with `"profile": "owner"` is refused with `403`. For `observe` grants, the operator of a computer can raise its ceiling
  with `--max-lease <duration>` (a whole number plus `s`, `m`, `h` or `d`, from `1h` to `365d`, for
  example `7d`; `owner_max_lease_secs` reported by discovery stays capped at `30d`). A value outside that range stops the daemon with exit 64, and with the LaunchAgent's
  `KeepAlive` it then relaunches in a loop until fixed. For the installed LaunchAgent, write the value
  to `~/.config/oab-computer/max-lease` (one line); `install-prebuilt.sh` checks it before it stops the
  running agent and adds the flag. The daemon never reads the file: after every change to it, or after removing it (which returns to 24h), re-run `install-prebuilt.sh`. A dangling symlink at that path is refused (exit 64). A launch from Finder always
  uses 24h. `GET /attach` reports `max_lease_secs`, the ceiling for `observe` (an absent field means
  24h), and `owner_max_lease_secs` (never above `30d`). A request above a
  profile's ceiling is a `400` whose message, `max_ttl_secs` and `max_ttl_profile` state the real
  limit. `max_ttl_profile` names that profile, or `runtime` when the runtime's own cap is the limit.
  The message wording differs by daemon: macOS says `ttl_secs must be 1...N`, Linux says
  `ttl_secs must be in 1..=N`. Clients should read the limit from `max_ttl_secs`, not from the text.
  Leases above 24h need that operator ceiling, and with `admin_credential` the runtime's own ceiling
  applies as well (`[pty].tools_attach_ttl_ceiling` on the openab-pty runtime, which its operator must
  raise together with `tools_attach_ttl` and `absolute_session_ttl`). A runtime that refuses a lease
  answers `400` with the real cap in `max_ttl_secs`, and it is passed on as this daemon's `400`. On the macOS mint path, the runtime-returned expiry shortens the lease when it is earlier than the requested one; a `201` from the runtime is never refused afterwards (`min(requested, 24h)` when the runtime reports no positive `expires_in_secs`). A grant keeps the deadline it was given when the ceiling is lowered later; `DELETE /attach/{id}` ends one early.
- **Redial:** close codes and backoff follow openab-pty
  [CLIENT-CONTRACT §9.2](https://github.com/openabdev/openab-pty/blob/main/runtime/CLIENT-CONTRACT.md).
  Tool lists per profile are in [`docs/tool-profiles.md`](docs/tool-profiles.md).
- **Liveness and exec:** the Mac keeps a receive outstanding during tool calls, so it answers the
  runtime's pings, and pings the runtime every 15 s. On these attaches `exec` refuses a
  `timeout_secs` over 100 s, because the runtime fails any call still running after 120 s; use
  `exec_start` + `exec_poll` for long work. Nothing on the attached socket is trusted as identity:
  the grant is the identity, and a `Tailscale-User-Login` header there would be pod-supplied.
- `--no-attach` disables the plane (`/attach` → 404).

### Serving a switchboard (`--switchboard`)

An [openab-sb](https://github.com/openabdev/openab-sb) switchboard lets callers (Connect,
agents) reach a computer that can only dial out. This daemon can be that computer: it dials the
switchboard's `GET /vm/attach` and serves its tools there, under one profile, for as long as it
runs. For Linux, see the [outbound-only setup](docs/linux-setup.md#outbound-only-switchboard);
the example below is for macOS.

```sh
openab-sb gen-secret                    # on the switchboard: verifier → [vm].secret_sha256
oab-computer --token-file ~/.config/oab-computer/token \
  --switchboard wss://<switchboard>.<tailnet>.ts.net/vm/attach \
  --switchboard-secret-file ~/.config/oab-computer/switchboard.secret \
  --switchboard-profile observe         # observe (default) | owner
```

- **Profile:** the profile here is this computer's ceiling. The switchboard's per-caller
  allowlist applies on top, so a caller gets the intersection. With `owner` that allowlist is the
  only limit. This is outside the local-only, memory-only owner grant model: the `owner` switchboard
  profile is served from the on-disk secret, with no owner table, creation gate, expiry cap or
  per-frame currency check, and no per-grant revoke. It is a documented residual risk.
  The retired `desktop` serves `observe` with a warning in the agent log (historically, pre-#369
  installers also mapped a `switchboard.profile` of `desktop` to `--switchboard-profile observe`;
  post-#369, the installer no longer derives `--switchboard-profile` from files, and a sealed
  `desktop` profile loads as `observe` at runtime).
- **Audit exposure:** the switchboard writes its audit line before it forwards a call, so this
  daemon cannot keep argument values out of that log. openab-sb 0.2.2 or later
  ([openabdev/openab-sb#16](https://github.com/openabdev/openab-sb/pull/16)) redacts `ui_action`
  `value` and `key` `text` to a redacted length. An older switchboard with `audit_args = true`
  records them in full, so do not send secrets through `set_value` or `key` over one. Upgrading
  does not clean an existing log, so rotate audit files written by an older release.
- **Secure fields:** `ui_action` `set_value` on a password field is refused through a switchboard
  by default, and nothing is typed into the app. To allow it, write `allow` to
  `~/.config/oab-computer/switchboard.secure-set-value` and re-run the installer (flag
  `--switchboard-allow-secure-set-value`). Do this only when the switchboard has
  `audit_args = false` or runs openab-sb 0.2.2 or later. Otherwise, fill secure fields over a
  direct `/mcp` connection.
- **Transport:** `ws://` is accepted for loopback only. Anything else needs `wss://`.
- **Redial:** stops on `4002` (replaced by another daemon) and `4003` (secret revoked). Redials
  with backoff (1 s → 60 s, ±20 %) on `4005`, `1001`, drops and proxy errors. Retries every ~5
  minutes on `401`/`403` instead of stopping. The contract is openab-sb `SOUTHBOUND-CONTRACT.md`.
- **Rotation:** the secret file is re-read on every dial. Update the file, and the next retry
  picks it up.
- **Installed with the package:** `scripts/install-prebuilt.sh` does **not** derive
  `--switchboard`, `--switchboard-secret-file`, or `--switchboard-profile` from files in
  `~/.config/oab-computer/` (configure those from the menu bar, which seals `switchboard.url` and
  `switchboard.profile` with the Keychain-backed `switchboard.menu-digest`). The only switchboard
  flag the installer derives from `~/.config/oab-computer/` is `--switchboard-allow-secure-set-value`
  when `switchboard.secure-set-value` says `allow` (a named, closed exception; the installer prints a
  prominent `stderr` warning whenever it enables it — see `SECURITY.md`).
- **Saved files (menu bar):** Configure writes `switchboard.url`, `switchboard.secret` and
  `switchboard.profile` together with a digest marker over the URL and profile. The daemon dials the
  saved files only when the marker matches, so a URL or profile edited by hand is ignored until the
  menu bar saves again, and the daemon logs one line saying so. Rotating the secret by hand keeps
  the saved config. Saved files apply in two cases only: the flags name the installer's
  `switchboard.secret`, or the process is a `--menu-bar` process given no switchboard flags. A
  headless process with no switchboard flags never dials from saved files. A process given explicit
  flags for another secret file dials those flags, and its menu cannot edit the saved files. When
  saved files apply, the daemon logs one line saying so.
- **Unreadable secret:** if the flagged secret file is missing and nothing is saved, a `--menu-bar`
  process starts with the switchboard off and logs why. It keeps serving `/mcp` and `/attach`, and
  it does not exit. A headless process (no `--menu-bar`) exits with status 66, as before. Configure
  the switchboard from the menu bar or re-run the installer.
- **Exiting:** the HTTP endpoint keeps serving after the switchboard attach stops. To dial again
  after a `4002` or `4003`, choose **Reconnect** in the menu bar, or restart the process.

### Browser tools

On macOS the app installs, runs and removes its own Playwright (the managed tier; see
[What the app downloads](#what-the-app-downloads)), and serves the 32 `browser_*` tools to every
caller with the `owner` profile: direct `/mcp`, a switchboard, or a lent session. An external
Playwright is the other option (`--upstream`, below). Both feed the same router.

The router reads an `OAB-Browser-Backend` request header (direct `/mcp` requests only; switchboard
and reverse-attach callers use the stored preference, or `auto`) with the values `auto`, `playwright` or
`appleEvents`. Only the Playwright backend exists in 0.12.0, so `appleEvents` answers "not set up".
The Apple Events tier is not built. Design: [ADR](docs/adr/browser-tiers.md).

```mermaid
flowchart TB
    caller["Caller with the owner profile, observe sees no browser tools"]
    pref{"Which backend. The OAB-Browser-Backend header first, else the stored preference (no menu control sets it in 0.12.0), else auto"}
    pready{"Playwright ready"}
    aready{"Apple Events ready"}
    noBackend["No backend. No browser tools are listed and a call says browser tools are not set up"]
    subgraph tierp["Playwright tier, shipped in 0.12.0"]
        which{"Was --upstream browser given"}
        ext["External Playwright, 127.0.0.1 port 8794, a separate process you started. The managed child is not used"]
        man["Managed Playwright, a stdio child of the app with no listener"]
    end
    tiera["Apple Events tier, NOT BUILT, so it is never ready in 0.12.0"]
    caller --> pref
    pref -- "auto or playwright" --> pready
    pref -- "appleEvents" --> aready
    pready -- "yes" --> which
    pready -- "no, and auto" --> aready
    pready -- "no, and pinned to playwright" --> noBackend
    aready -- "yes" --> tiera
    aready -- "no" --> noBackend
    which -- "yes" --> ext
    which -- "no" --> man
```

Under `auto` Playwright wins whenever it is ready. A named backend that is not ready is never
replaced silently. Every result from a selected backend carries `structuredContent.backend`; the
"not set up" and guarded-selection errors come before a backend is chosen and carry none.

User guide for both platforms: [`docs/browser-tools.md`](docs/browser-tools.md).

#### Lent sessions and `--upstream`

The sandbox has no path to any browser, so browser control is served **from this Mac**: with
`--upstream browser=http://127.0.0.1:8794/mcp` (the installer adds it when the external Playwright MCP
LaunchAgent from [`poc/pw-mcp`](poc/pw-mcp/README.md) is installed; most Macs use the managed Playwright from the
wizard instead and need no `--upstream`) the daemon re-serves
Playwright's tools under its own `tools/list`, filtered by the connection's profile:

- `owner` sees the 32 `browser_*` tools the catalog lists; `observe` sees none (#59). On macOS the
  tools go through a router ([ADR](docs/adr/browser-tiers.md)); a tool Playwright adds later is
  filtered out until the catalog, the vector file and the tests are updated together. Port 8794 is
  loopback, not private: any process on this Mac can reach it, and the daemon uses it only when
  you pass `--upstream browser=…` (literal `127.0.0.1` or `::1`, no redirects) and the listener
  runs as your user. The browser is this computer's persistent profile, with its cookies, so browser access is
  owner-level: `browser_evaluate` runs arbitrary code in the page and `browser_run_code_unsafe` in Node there.
- `browser_navigate` + `browser_snapshot` returns the page as an accessibility tree — the first
  video title on a channel page is one text line, no screenshot, no OCR. The browser is a real
  window on this Mac's desktop, so Connect's Screens pane shows what the agent is doing.
- Upstream down → its tools are absent from `tools/list`; everything else works. The upstream's
  `Mcp-Session-Id` is re-established automatically. Local tool names win on collision.
- **Managed Playwright (no listener).** Without `--upstream browser=…` the app can run an installed
  Playwright MCP itself, as a child process over stdio: nothing listens on any port. It looks under
  `~/Library/Application Support/oab-computer/playwright/` (`--playwright-root <dir>` changes it;
  `install.json` there names the install). The child starts on first use, is restarted with a
  backoff (1 s, 2 s, 4 s, up to 30 s) and is marked unavailable after 5 failures in 2 minutes. Its
  stderr is kept in memory only and is never written to a log. With nothing installed, the browser
  tools are not listed, a call says Playwright is not installed, and `sys_info` and the menu show
  the same.
- **Installing, updating and removing the managed Playwright.** The setup wizard has a **Browser
  tools** page after Full Disk Access. Its Playwright box is
  **pre-checked**; the text shows the download size, the three hosts, the install folder and the free
  disk needed, all taken from the manifest built into the app, and says to **uncheck it to skip**.
  Nothing is downloaded until you press **Continue** with the box checked; with the box unchecked,
  Continue goes on and downloads nothing. The wizard always finishes: offline, or after a failed
  download or check, the page shows what went wrong with **Retry** and **Continue without**, and
  Playwright simply stays not installed. Closing the window is not completion. The same steps are in
  the menu bar: **Set up browser tools…**, **Install Playwright…** (asks first, with the same text),
  **Update Playwright… (x → y)** (shown only when this app carries a newer pinned version; it asks
  before downloading, and a failed update leaves the installed version running), **Remove
  Playwright…** (asks first; removes the marker-carrying version folders even when `install.json` is bad, and
  the browser profile and its cookies when the app's own readable `install.json` confirms it created that profile. A hand-made, unreadable or invalid
  `install.json` and what it points to stay, and the app then says it removed only part; Chrome,
  Safari and `~/.local/oab-computer/` are never touched), and **Open Playwright
  window to sign in…**. After 0.12.0 (applies from the next release), after macOS refuses the
  downloaded Chromium the page and the menu add **Use my installed Google Chrome…**, and while it is in
  use the menu adds **Use the downloaded Chromium instead…**. With `--upstream browser=…` the page and the menu items (except sign-in) are still offered,
  with a note that the external provider is used first in Automatic mode. A launch with every
  permission granted opens the Browser tools page until it has been completed once. Opening the
  menu reads `install.json` and checks the installed files, and starts nothing. The installer
  and what it fetches are described under [What the app downloads](#what-the-app-downloads); an
  install, update or removal takes effect on the next `browser_*` call with no restart.
- **Signing in once.** **Open Playwright window to sign in…** starts the managed browser if needed and
  opens a headed Chromium window on the managed browser's own persistent profile (not your Chrome or
  Safari). Sign in to the sites you want agents to use; the session stays in that profile, including
  after the app or the browser restarts. Removing Playwright deletes the profile only when this app
  created it and its install record is readable; otherwise the profile stays. The profile holds cookies, so
  browser tools are owner-level (see above). Some sites may refuse an automated browser, and the app
  cannot change that.

## Download and install

Tagged releases publish a universal, Developer-ID-signed and Apple-notarized installer:

1. Download `oab-computer-VERSION-universal.pkg` from
   [GitHub Releases](https://github.com/openabdev/openab-computer/releases).
2. Sign into Tailscale and keep a desktop user logged in.
3. Double-click the package. It auto-detects your Tailscale login/name (this fails with Tailscale 1.94; see the
   [known limit](#known-limit-tailscale-194-login) for the workaround), preserves or creates the
   bearer token, detects the Playwright upstream, and installs the LaunchAgent configured for tailnet
   direct-bind TLS on `:8444`. **So the Mac is reachable on your tailnet at `:8444` as soon as the
   package finishes and the certificate is issued.** A caller still needs the bearer token and an
   allowed Tailscale login. If no tailnet address exists yet, the daemon starts no network listener
   until Tailscale is connected.
4. On first launch, the **Set Up Mac Permissions** window opens if a required permission is missing. It
   has three pages. Page 1 asks for Screen Recording and Accessibility, and you cannot finish it until
   both are on. Click Allow on each row, turn the switch on in System Settings, and return to the
   wizard, which re-tests on its own. Use Check Again if the row does not update. Page 2 is optional
   Full Disk Access, which has a Skip link. Page 3 offers to install Playwright (pre-checked; uncheck it
   to skip; see [Browser tools](#browser-tools)), and the wizard completes
   with or without it. Browser tools work without Full Disk Access. Future Developer-ID signed releases
   keep the same Developer ID + bundle id, so grants survive (the 0.12 rename changed the bundle id once; see [Upgrading from 0.11 or earlier](#upgrading-from-011-or-earlier)).
5. The same wizard remains available from the menu bar as **Set Up Permissions…** (and **Set up browser tools…**, which opens it on the Browser tools page); use the menu
   item to copy the MCP URL and bearer token into OpenAB Connect/Remote.

Linux hands nodes: see [Quick start](#quick-start) and [`docs/linux-setup.md`](docs/linux-setup.md).

The `.app.zip` beside the package is an advanced/manual artifact. After unzipping:

```sh
/path/to/oab-computer.app/Contents/Resources/install-prebuilt.sh \
  /path/to/oab-computer.app --allow-login auto
```

The installer never re-signs the app: doing so would change the identity TCC grants are bound to.
See [`docs/releasing.md`](docs/releasing.md) for artifacts, signing/notarization, required secrets and
local packaging smoke.

## Upgrading from 0.11 or earlier

A step-by-step guide with backup and rollback is in [`docs/upgrade-0.12.md`](docs/upgrade-0.12.md). The summary follows.

0.12.0 renames the product's technical names from `oab-instance-mcp` to `oab-computer`. This is a
breaking change with no compatibility layer: nothing is read from or written to the old names, except
the token copy in step 3 (the old path is its source only) and the warn-only check for the old agent. The product name stays OpenAB Computer.

| | 0.11 and earlier | 0.12.0 |
|---|---|---|
| Executable, app file | `oab-instance-mcp`, `oab-instance-mcp.app` | `oab-computer`, `oab-computer.app` |
| Bundle id, LaunchAgent label | `dev.openab.instance-mcp` | `dev.openab.computer` |
| Playwright LaunchAgent, Linux unit | `dev.openab.instance-mcp.pw-mcp`, `oab-pw-mcp.service` | `dev.openab.computer.pw-mcp`, `oab-computer-pw-mcp.service` |
| Linux unit | `oab-instance-mcp.service` | `oab-computer.service` |
| Install, config, logs | `~/.local/oab-instance-mcp`, `~/.config/oab-instance-mcp`, `~/Library/Logs/oab-instance-mcp` | `~/.local/oab-computer`, `~/.config/oab-computer`, `~/Library/Logs/oab-computer` |
| Saved grants, audit log (macOS), state (Linux) | `~/Library/Application Support/oab-instance-mcp`, `$XDG_STATE_HOME/oab-instance-mcp` | `~/Library/Application Support/oab-computer`, `$XDG_STATE_HOME/oab-computer` |
| Keychain service (attach secrets) | `dev.openab.instance-mcp.grant` | `dev.openab.computer.grant` |
| Environment variables | `OAB_INSTANCE_MCP_*` | `OAB_COMPUTER_*` |
| Release assets | `oab-instance-mcp-VERSION-*` | `oab-computer-VERSION-*` |

To upgrade:

1. Install 0.12.0 with the new installer (the `.pkg`, `install-prebuilt.sh`, or `install-linux.sh` from the
   new Linux tarball). The installer only warns when it finds the old agent. It never stops or removes it.
2. macOS: grant Screen Recording and Accessibility again (and Full Disk Access if you use it). TCC
   grants are keyed to the bundle id, which changed. To drop the stale entries, run
   `tccutil reset ScreenCapture dev.openab.instance-mcp` and
   `tccutil reset Accessibility dev.openab.instance-mcp` (and `tccutil reset SystemPolicyAllFiles dev.openab.instance-mcp` for Full Disk Access).
3. The bearer token is copied automatically from `~/.config/oab-instance-mcp/token` to
   `~/.config/oab-computer/token`, mode 600, and the old file stays in place. macOS: the copy happens when the
   new config directory is first created. Linux: `install-linux.sh` copies whenever
   `~/.config/oab-computer/token` does not exist yet. If `~/.config/oab-computer` already exists on macOS, nothing is copied and a new token is generated when the token file is missing. An existing new token is never overwritten. On Linux a new token is generated only when neither file exists. A user who never had an old token gets a new one and must update their clients.
4. Not migrated, so redo them by hand, but only after the new installer or app has run once so that `~/.config/oab-computer` exists: switchboard settings (`switchboard.url`, `switchboard.secret`,
   `switchboard.profile`, `switchboard.secure-set-value`), saved grants and their Keychain secrets (lend again),
   logs and audit files (on Linux, grants and audit under `~/.local/state/oab-instance-mcp` stay there too). You may copy the switchboard files, logs and audit files from the old directory
   if you want them. Do not copy `grants.json`: the grant secrets stay under the old Keychain service, so
   lend each grant again.
5. Remove the old 0.11 agent (if upgrading from 0.11 or earlier; its Playwright agent on `8794` conflicts with the new Playwright agent).

   macOS:

   ```sh
   launchctl bootout gui/$(id -u)/dev.openab.instance-mcp
   rm ~/Library/LaunchAgents/dev.openab.instance-mcp.plist
   # only if you used the Playwright agent:
   launchctl bootout gui/$(id -u)/dev.openab.instance-mcp.pw-mcp
   rm ~/Library/LaunchAgents/dev.openab.instance-mcp.pw-mcp.plist
   # then restart the new agent:
   launchctl kickstart -k gui/$(id -u)/dev.openab.computer
   ```

   If you used the Playwright agent, you can instead install the managed Playwright from the wizard
   (menu: **Set up browser tools…**) and not reinstall the external agent. To keep the external agent, install the new one
   from a clone of this repo (`poc/pw-mcp/install.sh`),
   then run the main installer (the `.pkg` or `install-prebuilt.sh`) again. The installer adds the browser
   upstream to the agent only when the new Playwright agent is already loaded, and a restart alone does not.

   Linux:

   ```sh
   systemctl --user disable --now oab-instance-mcp.service
   rm ~/.config/systemd/user/oab-instance-mcp.service
   # only if you used the Playwright unit. With an installer after 0.12.0, run this disable only once
   # `oab-computer browser status` shows the managed browser working:
   systemctl --user disable --now oab-pw-mcp.service
   # the unit file stays until the soak is over; then remove it, see
   # docs/linux-setup.md#removing-the-old-browser-setup-after-the-soak
   systemctl --user daemon-reload
   # then restart the new unit:
   systemctl --user enable oab-computer.service   # restart alone does not enable it for the next login
   systemctl --user restart oab-computer.service
   ```

   (After 0.12.0 the installer enables the unit itself once the old one is gone, if the unit carries the installer's marker line; run it again after the `disable --now`. For a unit it did not write, it prints the `enable --now` command instead.)

   After the new agent works you can delete the old directories.

## Build & test (on the build Mac; the laptop never compiles Swift)

```sh
rsync -a --delete --exclude .build --exclude .git ./ <mac>:~/src/oab-computer/
ssh <mac> 'cd ~/src/oab-computer && swift build -c release && swift test'
ssh <mac> 'cd ~/src/oab-computer && bash scripts/smoke.sh'   # loopback, every step time-bounded
```

`~/src` is on the internal disk on purpose: `~/build` is a RAID symlink and LaunchAgents cannot
read the RAID (TCC on external volumes).

## Deploy (run on the target)

```sh
ssh <mac> 'cd ~/src/oab-computer && \
  KEYCHAIN=~/Library/Keychains/signing.keychain-db KEYCHAIN_PASSWORD_FILE=~/.config/signing/keychain-password \
  bash scripts/deploy.sh you@example.com <codesign-identity-sha1>'
```

`deploy.sh` wraps the binary in `~/.local/oab-computer/oab-computer.app` (bundle id
`dev.openab.computer`) so TCC grants bind to a stable identity, signs it with the
given Apple Development identity (any cert of yours; TCC grants are keyed on identity + bundle id, so keep using the same one), and installs LaunchAgent `dev.openab.computer` in `gui/$(id -u)` configured for tailnet direct-bind on `:8444`.

Then, once, on the Mac's own screen, System Settings → Privacy & Security:

- Screen & System Audio Recording → enable **oab-computer** (shown as OpenAB Computer on some systems, see [#185](https://github.com/openabdev/openab-computer/issues/185))
- Accessibility → enable **oab-computer** (same name note)

The menu bar shows **OpenAB Computer**. Finder and System Settings may list the app as
`oab-computer` ([#185](https://github.com/openabdev/openab-computer/issues/185)). Its bundle id is
`dev.openab.computer` since 0.12.0 (earlier builds used `dev.openab.instance-mcp`), so grants made to
a build before 0.12.0 do not carry over.

then `launchctl kickstart -k gui/$(id -u)/dev.openab.computer`. `sys_info` reports both as `true` when
done. Grants survive re-signing with the same identity + bundle id (verified across 0.1.0→0.2.0).

Also on the Mac: `sudo pmset -a displaysleep 0`. With display sleep on, an idle Mac returns black
screenshots and, once the lock engages, drops injected input.

## Menu bar

With `--menu-bar` (deploy.sh sets it) the agent shows a status item: the name "OpenAB Computer" and version, the public MCP URL
(click to copy), a masked bearer token line (click to copy the full token), live ✓/✗/? rows for
Screen Recording, Accessibility, and Full Disk Access, **Set Up Permissions…** (the same window, which opens on launch when a permission is missing and
reopens while Screen Recording or Accessibility is still off), **Upgrade Migration Notes…** (shown when installer upgrade notes exist; opens automatically once on first GUI launch while pending), session / call counters with the
last tool call, the Playwright items (install, update, remove, sign in; see [Browser tools](#browser-tools)), Open Log, Restart Agent, and Quit (labelled "Quit Agent (stops launchd job)" when launchd runs it). The setup window opens the exact System Settings pane
for each permission. Its Allow button calls the system permission request and re-tests, and it
opens the pane only if the permission is still off. The window re-tests when the app becomes
active or the user clicks Check Again. The menu bar checks Screen Recording and Accessibility every
30 seconds without prompting, and it calls the system permission request only when you click Allow.
It never captures a screenshot by itself. The icon fills briefly on each
tool call.

With `--menu-bar`, the menu also shows a switchboard section and the reverse-attach grant list. The
switchboard section appears in every menu bar process and reads "not configured" until a switchboard
is saved. The setup is described in [Serving a switchboard](#serving-a-switchboard---switchboard),
and the profiles in [docs/tool-profiles.md](docs/tool-profiles.md). The menu offers:

- **Switchboard status:** connected (with its profile), dialling, backing off (with the seconds
  until the next try), or stopped, plus the last close code and time and this computer's name.
  A startup note appears when saved files override the launch flags (their URL or profile differs),
  and a disabled state appears when the flagged secret is unreadable.
- **Configure…:** the URL, the secret and the profile. The secret field is never shown back; the
  dialog only says whether one is saved. Leave it blank to keep the saved secret. The profile
  offers `observe` (the default) and `owner`. Choosing `owner` asks for confirmation first, because
  `owner` is shell-equivalent. Changing the URL or profile reconnects at once and drops the current
  attach. A new secret applies on the next dial; if the switchboard is not attached, saving dials
  at once.
- **Reconnect:** drops the current attach and dials again. After a `4002` it asks first, since
  another daemon with the same secret would be displaced again.
- **Disconnect & forget…:** after confirmation, deletes `switchboard.url`, `switchboard.secret`,
  `switchboard.profile`, and `switchboard.menu-digest` and stops dialling, so on restart the
  `--menu-bar` daemon starts with the switchboard off (if `--switchboard-allow-secure-set-value` is
  set in the LaunchAgent plist, remove `switchboard.secure-set-value` and re-run the installer to
  clear it).
- **Reverse-attach grants:** each live grant, with its session, profile, state and expiry. `owner`
  grants are marked shell-equivalent. A grant whose request named a retired profile shows that name
  and the warning. **Revoke** asks for confirmation, then ends the grant on this Mac. An owner grant is
  created from a row's **Create owner grant…** item (on Linux, with `oab-computer owner create` on the
  node); `POST /attach` refuses `owner`.

## Operate

```sh
ssh <mac> 'launchctl print gui/$(id -u)/dev.openab.computer | grep -E "state|pid"'
ssh <mac> 'tail -20 ~/Library/Logs/oab-computer/agent.log'      # one line per session open / tools/call / deny
ssh <mac> 'launchctl kickstart -k gui/$(id -u)/dev.openab.computer'  # restart
ssh <mac> '/Applications/Tailscale.app/Contents/MacOS/Tailscale ip -4'
curl -s https://<host>.<tailnet>.ts.net:8444/healthz
ssh <mac> 'ls -lt ~/Library/Logs/oab-computer/jobs/'             # exec_start job logs (<id>.out/.err), GC'd after 7 days
ssh <mac> 'tail -f ~/Library/Logs/oab-computer/jobs/<job_id>.out'  # follow a background build live
```

Measured from the laptop: `sys_info` 0.75 s, `exec` 0.47 s, a 1 s exec timeout returns in 1.6 s.

## TCC grants survive re-deploys only if the signature does

Screen Recording, Accessibility and Full Disk Access are keyed on the **code-signing identity +
bundle id**, not the path. So a grant you make once in System Settings stays across upgrades
**only if every build is signed by the same identity**. An ad-hoc signature (`codesign -s -`)
has no stable identity — macOS treats each one as a new app and silently drops every grant, and
the symptom is the Screens pane freezing / `screen_recording=false` after a deploy.

Therefore `deploy.sh` **refuses to install anything but a Team-signed bundle** (team `6LPQNY95AQ`).
Run it from a console session (the login keychain is locked over SSH, which is why ad-hoc kept
sneaking in). You grant each permission **once**; later versions keep it. Override for a throwaway
local build with `ALLOW_ADHOC=1`, accepting that you will have to re-grant.

## Gotchas

The gotchas that each cost a deploy cycle, with their fixes, are in
[`docs/operators.md`](docs/operators.md).
