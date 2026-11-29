//! MCP JSON-RPC dispatch (`initialize`, `tools/list`, `tools/call`), the local tool table, and re-serving an upstream MCP (e.g. @playwright/mcp) filtered by profile.

use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};

use serde_json::{json, Value};

use crate::backend::Upstream;
use crate::jobs::tools::JOB_TOOL_NAMES;
use crate::tools::sysinfo::AGENT_VERSION;
use crate::tools::{tool_bash, tool_key, tool_mouse, tool_result, tool_screenshot, tool_sys_info};

// Upstreams (the managed Playwright child or an external MCP on loopback) are re-served under our
// tools/list. The interface, both backends and the router are in `backend.rs`.
// ---------------------------------------------------------------------------

/// Whether an upstream tool (every `browser_*` tool and anything else an upstream
/// serves) is visible/callable under `profile`. The browser uses this node's persistent
/// profile and network, so it is owner-level (#59): `owner` gets every upstream tool,
/// `observe` none.
pub(crate) fn upstream_tool_allowed(_name: &str, profile: &str) -> bool {
    normalize_profile(profile) == Some("owner")
}

/// Local tools `observe` may call: look, never act (instance-mcp#45).
pub(crate) const OBSERVE_TOOLS: &[&str] = &["sys_info", "screenshot"];

/// What a tool can do, as far as a boundary is concerned (same classes as the
/// Swift `ToolProfile.ToolClass`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ToolClass {
    /// Reads only; changes nothing.
    Observe,
    /// Changes state, but cannot run code as the desktop user.
    #[allow(dead_code)]
    Act,
    /// Reaches the desktop user's shell, directly or by driving the GUI.
    #[cfg_attr(not(test), allow(dead_code))]
    Shell,
}

/// Every local tool, classified: its name, its class, and whether it drives this node's display
/// or input (`uses_desktop`, which `--no-desktop` hides). Exhaustive by test: a tool in
/// `LOCAL_TOOL_NAMES` (or served by `tool_list`) without an entry here fails `profile_tests`, so
/// a new tool cannot pass the boundary check just by not being listed as dangerous, and cannot
/// skip saying whether it needs a desktop.
pub(crate) const LOCAL_TOOL_CLASS: &[(&str, ToolClass, bool)] = &[
    ("sys_info", ToolClass::Observe, false),
    ("screenshot", ToolClass::Observe, true),
    ("bash", ToolClass::Shell, false),
    ("mouse", ToolClass::Shell, true), // can open a terminal
    ("key", ToolClass::Shell, true),   // can type into one
    ("exec_start", ToolClass::Shell, false),
    ("exec_poll", ToolClass::Shell, false), // reads what a shell job printed
    ("exec_list", ToolClass::Shell, false), // lists shell command lines
    ("exec_cancel", ToolClass::Shell, false),
];

pub(crate) fn local_tool_class(name: &str) -> Option<ToolClass> {
    LOCAL_TOOL_CLASS
        .iter()
        .find(|(n, _, _)| *n == name)
        .map(|(_, c, _)| *c)
}

/// Whether a local tool drives this node's display or input.
pub(crate) fn uses_desktop(name: &str) -> bool {
    LOCAL_TOOL_CLASS
        .iter()
        .any(|(n, _, desktop)| *n == name && *desktop)
}

/// Whether a profile honestly grants the node user's shell (instance-mcp#45).
#[cfg(test)]
pub(crate) fn profile_is_shell_equivalent(profile: &str) -> bool {
    normalize_profile(profile) == Some("owner")
}

/// Whether a local tool is visible/callable under `profile`.
pub(crate) fn local_tool_allowed(name: &str, profile: &str) -> bool {
    local_tool_allowed_with(name, profile, crate::config::no_desktop())
}

/// `local_tool_allowed` with `--no-desktop` given explicitly (tests). `--no-desktop` shapes what
/// the node offers (it hides the tools `LOCAL_TOOL_CLASS` marks `uses_desktop`); it is not
/// isolation, since `bash` can still run whatever the node user can.
pub(crate) fn local_tool_allowed_with(name: &str, profile: &str, no_desktop: bool) -> bool {
    if no_desktop && uses_desktop(name) {
        return false;
    }
    match normalize_profile(profile) {
        Some("owner") => true,
        // Both: on the allowlist *and* classified as observation. A tool added to the
        // allowlist by mistake is still refused unless it was also classified as
        // changing nothing.
        Some("observe") => {
            OBSERVE_TOOLS.contains(&name) && local_tool_class(name) == Some(ToolClass::Observe)
        }
        _ => false,
    }
}

/// The two profiles (#59), from widest to narrowest. The single source for tests
/// and the conformance vectors.
pub(crate) const PROFILES: &[&str] = &["owner", "observe"];

/// The profile of an attach request that names none. Fails closed.
pub(crate) const DEFAULT_PROFILE: &str = "observe";

/// The profile name removed in #59. Input only: it resolves to `observe`.
pub(crate) const RETIRED_DESKTOP: &str = "desktop";

/// The 400 body for an unknown profile. Byte-identical to Swift
/// `ToolProfile.rejectionMessage`, pinned in `conformance/profile_vectors.json`.
pub(crate) const PROFILE_REJECTION: &str = "profile must be one of [owner, observe]";

/// Shown to the granter when `desktop` was asked for (or stored) and `observe` is
/// served. Byte-identical to Swift `ToolProfile.retiredWarning`.
pub(crate) const DESKTOP_RETIRED_WARNING: &str = "The `desktop` profile was removed \
    (openab-computer#59). This grant runs as `observe`: sys_info and screenshot only. Grant \
    `owner` explicitly for shell and browser access.";

/// `owner` | `observe`. Exact, case-sensitive. The retired `desktop` and the old
/// `sandbox` are not profiles: this returns `None` for both, so no internal check can
/// widen on them. Input mapping of `desktop` happens only in the `resolve_*` functions.
pub(crate) fn normalize_profile(profile: &str) -> Option<&'static str> {
    PROFILES.iter().copied().find(|p| *p == profile)
}

/// What a profile name resolved to: the profile served, the name asked for, and the
/// warning the granter must see when they differ.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ProfileResolution {
    pub(crate) profile: &'static str,
    pub(crate) requested: String,
    pub(crate) warning: Option<&'static str>,
}

/// The warning for a requested name, if it was mapped.
pub(crate) fn profile_warning(requested: &str) -> Option<&'static str> {
    (requested == RETIRED_DESKTOP).then_some(DESKTOP_RETIRED_WARNING)
}

/// Resolve a name from an attach request (Swift `ToolProfile.resolve(requested:)`):
/// `desktop` → `observe` with the warning; any other unknown name → `None` (refuse).
pub(crate) fn resolve_requested_profile(name: &str) -> Option<ProfileResolution> {
    let profile = match normalize_profile(name) {
        Some(p) => p,
        None if name == RETIRED_DESKTOP => "observe",
        None => return None,
    };
    Some(ProfileResolution {
        profile,
        requested: name.to_string(),
        warning: profile_warning(name),
    })
}

/// Resolve a persisted grant row (Swift `ToolProfile.resolve(stored:requested:)`).
/// `requested` is display-only and never widens: the effective profile is the
/// narrower of the two. Either name unknown → `None` (drop the row).
pub(crate) fn resolve_stored_profile(
    stored: &str,
    requested: Option<&str>,
) -> Option<ProfileResolution> {
    let s = resolve_requested_profile(stored)?;
    let Some(requested) = requested else {
        return Some(s);
    };
    let r = resolve_requested_profile(requested)?;
    let profile = if s.profile == "observe" || r.profile == "observe" {
        "observe"
    } else {
        "owner"
    };
    Some(ProfileResolution {
        profile,
        requested: r.requested,
        warning: s.warning.or(r.warning),
    })
}

pub(crate) static UPSTREAMS: Mutex<Vec<Arc<dyn Upstream>>> = Mutex::new(Vec::new());

pub(crate) fn upstreams() -> Vec<Arc<dyn Upstream>> {
    UPSTREAMS.lock().map(|g| g.clone()).unwrap_or_default()
}

/// Upstream tools visible to `profile`, excluding names that collide with local tools.
pub(crate) fn upstream_tools_for_with(
    profile: &str,
    local_names: &[&str],
    ups: &[Arc<dyn Upstream>],
) -> Vec<(Arc<dyn Upstream>, Value)> {
    // A profile that sees no upstream tool must not make an upstream do work (the managed backend
    // would start its child to list tools nobody may see).
    if !upstream_tool_allowed("", profile) {
        return Vec::new();
    }
    let mut out = Vec::new();
    for up in ups {
        for t in up.tools() {
            let descriptor = forwarded_descriptor(t);
            let Some(name) = descriptor.get("name").and_then(|n| n.as_str()) else {
                continue;
            };
            if local_names.contains(&name) || !upstream_tool_allowed(name, profile) {
                continue;
            }
            if let Some(why) = schema_refusal(&descriptor) {
                eprintln!("upstream tool {name} is not served: {why}");
                continue;
            }
            out.push((up.clone(), descriptor));
        }
    }
    out
}

/// Why a forwarded descriptor must not be served, or nil: its inputSchema still has a banned
/// construct or a non-plain `type`. Takes the descriptor after `forwarded_descriptor`. A descriptor
/// without an inputSchema is checked as an empty object schema, as on the Swift side.
pub(crate) fn schema_refusal(descriptor: &Value) -> Option<String> {
    let name = descriptor
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or("?");
    let schema = descriptor
        .get("inputSchema")
        .cloned()
        .unwrap_or_else(|| json!({ "type": "object" }));
    crate::schema_shape::problems(&schema, name)
        .into_iter()
        .next()
}

/// The sentence option B removes from browser_emulate_media's description.
const NULL_CLAUSE: &str = "; null clears an override";

/// browser_emulate_media's five overrides are `anyOf: [enum string, null]` upstream (#145). Option B
/// (owner decision, PR #146): such a property becomes its plain string branch, so each override is
/// its plain enum, and the description drops the sentence about null. Only an `anyOf` of exactly one
/// string branch plus `{type: null}` branches is collapsed; any other union is left as is, so
/// `schema_refusal` hides the tool and logs why instead of silently dropping a branch. Mirrors
/// `UpstreamTool.forwardedDescriptor` on the Swift side. Every other descriptor passes unchanged.
pub(crate) fn forwarded_descriptor(mut t: Value) -> Value {
    if t.get("name").and_then(Value::as_str) != Some("browser_emulate_media") {
        return t;
    }
    let description = t
        .get("description")
        .and_then(Value::as_str)
        .map(|d| d.replace(NULL_CLAUSE, ""));
    if let Some(d) = description {
        t["description"] = Value::String(d);
    }
    let Some(props) = t
        .get_mut("inputSchema")
        .and_then(|s| s.get_mut("properties"))
        .and_then(Value::as_object_mut)
    else {
        return t;
    };
    for prop in props.values_mut() {
        let Some(obj) = prop.as_object_mut() else {
            continue;
        };
        let Some(string) = obj.get("anyOf").and_then(nullable_string_branch) else {
            continue;
        };
        obj.remove("anyOf");
        for (k, v) in string {
            obj.insert(k, v);
        }
    }
    t
}

/// The string branch of an `anyOf` of `[string, null...]`, or `None` when any other branch is not
/// exactly `{type: null}` or there is not exactly one string branch. Mirrors
/// `UpstreamTool.nullableStringBranch` on the Swift side.
fn nullable_string_branch(any_of: &Value) -> Option<serde_json::Map<String, Value>> {
    let mut string = None;
    for branch in any_of.as_array()? {
        let obj = branch.as_object()?;
        let kind = obj.get("type").and_then(Value::as_str);
        if kind == Some("string") {
            if string.is_some() {
                return None;
            }
            string = Some(obj.clone());
        } else if obj.len() != 1 || kind != Some("null") {
            return None;
        }
    }
    string
}

/// Why a `tools/call` must not be forwarded, or nil: the served browser_emulate_media schema offers
/// no nullable property (option B), so an explicit null for any argument is refused. This covers an
/// override a later upstream adds, not only today's five. Names the first such key in sorted order,
/// never the value. Mirrors `UpstreamTool.nullOverrideRefusal` on the Swift side.
pub(crate) fn null_override_refusal(name: &str, arguments: &Value) -> Option<String> {
    if name != "browser_emulate_media" {
        return None;
    }
    let key = arguments
        .as_object()?
        .iter()
        .filter(|(_, v)| v.is_null())
        .map(|(k, _)| k)
        .min()?;
    Some(format!(
        "browser_emulate_media: {key} cannot be null; omit it or send one of its enum values"
    ))
}

pub(crate) fn upstream_owning_with(
    name: &str,
    profile: &str,
    ups: &[Arc<dyn Upstream>],
) -> Option<Arc<dyn Upstream>> {
    if !upstream_tool_allowed(name, profile) {
        return None;
    }
    ups.iter()
        .find(|up| up.owns(name) && !refused_upstream_tool(up, name))
        .cloned()
}

/// True when the last list `up` served has `name` and its forwarded schema is refused. Such a tool
/// is neither served nor routed, so a call to it is not sent upstream. Decided from
/// `Upstream::cached_tools`, never a new `tools/list`: a call does not pay for a listing, and a down
/// backend answers the call with its own class. With nothing cached the tool is not refused here;
/// a client cannot have been offered it, and the call fails or is answered upstream on its own.
fn refused_upstream_tool(up: &Arc<dyn Upstream>, name: &str) -> bool {
    up.cached_tools().into_iter().any(|t| {
        t.get("name").and_then(Value::as_str) == Some(name)
            && schema_refusal(&forwarded_descriptor(t)).is_some()
    })
}

// ---------------------------------------------------------------------------
// answer(): MCP JSON-RPC dispatch
// ---------------------------------------------------------------------------

/// One frame through the same parse and dispatch `POST /mcp` uses, without the
/// HTTP layer (`http::mcp_route`). Tests only.
#[cfg(test)]
pub(crate) fn answer(text: &str, profile: &str) -> Option<String> {
    answer_with(text, profile, None)
}

/// The longest `bash` `timeout_secs` accepted on a reverse attach. The
/// openab-pty runtime fails any call that has no reply after 120 s
/// (`REQUEST_TIMEOUT`), so a longer one could only end in an error for the
/// caller.
pub(crate) const MAX_ATTACHED_BASH_TIMEOUT_SECS: u64 = 100;

/// `answer` for a frame on a reverse-attach socket: `cancel` is set when that
/// socket ends (a running `bash` then kills its process group), and a `bash`
/// with `timeout_secs` over `MAX_ATTACHED_BASH_TIMEOUT_SECS` is refused.
pub(crate) fn answer_attached(text: &str, profile: &str, cancel: &AtomicBool) -> Option<String> {
    answer_with(text, profile, Some(cancel))
}

/// The protocol version we prefer, and answer for a version we do not know
/// (Swift `MCPServer.protocolVersion`).
pub(crate) const PROTOCOL_VERSION: &str = "2025-06-18";

/// Versions a client may negotiate; we speak the same subset in each (Swift
/// `MCPServer.supportedVersions`).
pub(crate) const SUPPORTED_VERSIONS: &[&str] = &["2025-06-18", "2025-03-26", "2024-11-05"];

pub(crate) const PARSE_ERROR: i64 = -32700;
pub(crate) const INVALID_REQUEST: i64 = -32600;
pub(crate) const METHOD_NOT_FOUND: i64 = -32601;
pub(crate) const INVALID_PARAMS: i64 = -32602;

/// One JSON-RPC message that passed the envelope checks.
pub(crate) struct Request {
    /// `None` for a notification: no `id`, or `"id": null` (as Swift).
    pub(crate) id: Option<Value>,
    pub(crate) method: String,
    pub(crate) params: Value,
}

/// Same rules as Swift `MCPServer.parse(Data)`, in the same order:
/// - not JSON → -32700;
/// - a non-empty array (a batch, removed in 2025-06-18) → -32600; an empty
///   array → -32700;
/// - anything else without a string `jsonrpc` and a string `method` → -32700
///   (Swift's decoder fails before its version check);
/// - `jsonrpc` other than `"2.0"` → -32600.
pub(crate) fn parse_request(text: &str) -> Result<Request, (i64, String)> {
    parse_request_bytes(text.as_bytes())
}

/// `parse_request` over raw bytes, as Swift hands `JSONDecoder` the HTTP body
/// `Data`: a body that is not valid UTF-8 is a -32700, never decoded lossily.
pub(crate) fn parse_request_bytes(bytes: &[u8]) -> Result<Request, (i64, String)> {
    let v: Value =
        serde_json::from_slice(bytes).map_err(|e| (PARSE_ERROR, format!("Parse error: {e}")))?;
    if let Value::Array(items) = &v {
        return Err(if items.is_empty() {
            (PARSE_ERROR, "Parse error: empty array".to_string())
        } else {
            (
                INVALID_REQUEST,
                "batch requests are not supported".to_string(),
            )
        });
    }
    let (Some(jsonrpc), Some(method)) = (
        v.get("jsonrpc").and_then(Value::as_str),
        v.get("method").and_then(Value::as_str),
    ) else {
        return Err((
            PARSE_ERROR,
            "Parse error: a request needs a string jsonrpc and method".to_string(),
        ));
    };
    if jsonrpc != "2.0" {
        return Err((INVALID_REQUEST, "jsonrpc must be \"2.0\"".to_string()));
    }
    let id = match v.get("id") {
        None | Some(Value::Null) => None,
        Some(id) => Some(id.clone()),
    };
    Ok(Request {
        id,
        method: method.to_string(),
        params: v.get("params").cloned().unwrap_or(Value::Null),
    })
}

/// A JSON-RPC error response. Envelope errors carry `"id": null`, as in Swift.
pub(crate) fn error_response(id: &Value, code: i64, message: &str) -> String {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": { "code": code, "message": message }
    })
    .to_string()
}

fn answer_with(text: &str, profile: &str, cancel: Option<&AtomicBool>) -> Option<String> {
    match parse_request(text) {
        Ok(req) => answer_request(&req, profile, cancel),
        Err((code, message)) => Some(error_response(&Value::Null, code, &message)),
    }
}

/// Dispatch one parsed request (Swift `MCPServer.handle`). `None` for a
/// notification.
pub(crate) fn answer_request(
    req: &Request,
    profile: &str,
    cancel: Option<&AtomicBool>,
) -> Option<String> {
    answer_request_flagged(req, profile, cancel).map(|(body, _)| body)
}

/// `answer_request` plus whether the reply is an error: a JSON-RPC `error`, or a result with
/// `isError: true` (a failed tool call). The request log reads this flag instead of parsing the
/// reply again (#32 item 8).
pub(crate) fn answer_request_flagged(
    req: &Request,
    profile: &str,
    cancel: Option<&AtomicBool>,
) -> Option<(String, bool)> {
    let id = req.id.as_ref()?;
    let params = &req.params;

    let result: Result<Value, (i64, String)> = match req.method.as_str() {
        "initialize" => {
            let requested = params.get("protocolVersion").and_then(Value::as_str);
            let negotiated = requested
                .filter(|v| SUPPORTED_VERSIONS.contains(v))
                .unwrap_or(PROTOCOL_VERSION);
            Ok(json!({
                "protocolVersion": negotiated,
                "capabilities": { "tools": { "listChanged": false } },
                "serverInfo": {
                    "name": "oab-computer-rpi",
                    "version": AGENT_VERSION
                },
                "instructions": instructions(profile)
            }))
        }
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({ "tools": tool_list(profile) })),
        "tools/call" => match cancel.and_then(|_| refuse_long_bash(params, profile)) {
            Some(refusal) => Ok(refusal),
            None => handle_tool_call(params, profile, cancel),
        },
        "resources/list" | "resources/templates/list" => Ok(json!({ "resources": [] })),
        "prompts/list" => Ok(json!({ "prompts": [] })),
        other => Err((METHOD_NOT_FOUND, format!("Method not found: {other}"))),
    };

    Some(match result {
        Ok(res) => {
            let errored = res.get("isError").and_then(Value::as_bool) == Some(true);
            (
                json!({ "jsonrpc": "2.0", "id": id, "result": res }).to_string(),
                errored,
            )
        }
        Err((code, message)) => (error_response(id, code, &message), true),
    })
}

/// Every profile is told how long a call may run: the runtime fails a call with
/// no reply after 120 s, and older clients were dropped during long calls (#70).
const LONG_CALL_NOTICE: &str = "Keep each tool call on this node under about 60 seconds: a \
    longer call can time out or disconnect you.";

/// For profiles with the job tools: how to do long work without one long call.
const LONG_WORK_JOBS_NOTICE: &str = "For long work use `exec_start`, then check it with \
    `exec_poll` (pass the returned offsets to get only new output); a job keeps running if this \
    attach drops. Never `sleep` inside `bash`.";

/// Calls on one attach run concurrently (#70), so parallel input calls can
/// interleave on the screen.
const UI_ORDER_NOTICE: &str = "Tool calls run concurrently: issue `mouse` and `key` steps one at \
    a time and wait for each result before sending the next.";

pub(crate) fn instructions(profile: &str) -> String {
    instructions_with(profile, crate::config::no_desktop())
}

/// `instructions` with `--no-desktop` given explicitly (tests). With no desktop the notice about
/// `mouse` and `key` steps is left out: those tools are not served.
pub(crate) fn instructions_with(profile: &str, no_desktop: bool) -> String {
    let jobs = format!("{LONG_CALL_NOTICE} {LONG_WORK_JOBS_NOTICE}");
    if local_tool_allowed_with("exec_start", profile, no_desktop) {
        if no_desktop {
            jobs
        } else {
            format!("{UI_ORDER_NOTICE}\n\n{jobs}")
        }
    } else {
        LONG_CALL_NOTICE.to_string()
    }
}

/// A `bash` call over `MAX_ATTACHED_BASH_TIMEOUT_SECS` on an attach, refused as
/// a tool error the model sees rather than clamped, so a long command is not
/// killed early by surprise. Only when the profile serves `bash`: a hidden `bash`
/// must answer *unknown tool*, not a message that names it (#59).
fn refuse_long_bash(params: &Value, profile: &str) -> Option<Value> {
    if params.get("name").and_then(|n| n.as_str()) != Some("bash")
        || !local_tool_allowed("bash", profile)
    {
        return None;
    }
    let asked = params
        .get("arguments")
        .and_then(|a| a.get("timeout_secs"))
        .and_then(|t| t.as_f64())?;
    if asked <= MAX_ATTACHED_BASH_TIMEOUT_SECS as f64 {
        return None;
    }
    let how = "For long work start it in the background with exec_start, then check it with \
               exec_poll; never sleep inside bash.";
    let message = format!(
        "bash timeout_secs {asked} is over this attach's limit of {MAX_ATTACHED_BASH_TIMEOUT_SECS} s: \
         the runtime fails any call still running after 120 s. {how}"
    );
    Some(json!({
        "content": [ { "type": "text", "text": message } ],
        "isError": true
    }))
}

pub(crate) const LOCAL_TOOL_NAMES: &[&str] = &[
    "sys_info",
    "screenshot",
    "bash",
    "mouse",
    "key",
    "exec_start",
    "exec_poll",
    "exec_list",
    "exec_cancel",
];

pub(crate) fn tool_list(profile: &str) -> Value {
    tool_list_with(profile, &upstreams())
}

/// `tool_list` over an explicit upstream set (tests pass a fake).
pub(crate) fn tool_list_with(profile: &str, ups: &[Arc<dyn Upstream>]) -> Value {
    let sys_info = json!({
        "name": "sys_info",
        "description": "Report OS, CPU, memory, architecture and hostname of this node.",
        "inputSchema": { "type": "object", "properties": {}, "additionalProperties": false }
    });
    let screenshot = json!({
        "name": "screenshot",
        "description": "Capture the node's Wayland display (via grim) and return it as an image. \
                        `scale` (default 0.5 = 960x540 for a 1080p output, max 2.0) is output pixels \
                        per display pixel. `region` {x,y,width,height} in display pixels crops before \
                        scaling; use it to zoom into a dialog cheaply. `format` jpeg (default, \
                        `quality` 0-1, default 0.7; above 1 up to 100 is a percentage) or png. Coordinates are the \
                        space `mouse` uses; a crop's pixel (px,py) maps to (region.x + px/scale, \
                        region.y + py/scale).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "display": { "type": "integer", "description": "Display index; only 0 (the whole layout).", "default": 0 },
                "scale":   { "type": "number", "description": "Output pixels per display pixel. Default 0.5.", "minimum": 0.05, "maximum": 2.0 },
                "region":  {
                    "type": "object",
                    "description": "Crop rectangle in display pixels.",
                    "properties": {
                        "x": { "type": "number" }, "y": { "type": "number" },
                        "width": { "type": "number" }, "height": { "type": "number" }
                    },
                    "required": ["x", "y", "width", "height"]
                },
                "format":  { "type": "string", "enum": ["jpeg", "png"], "default": "jpeg" },
                "quality": { "type": "number", "description": "JPEG quality 0-1, floored at 0.1 (1 = 100%); values above 1 up to 100 are a percentage. Default 0.7.", "minimum": 0, "maximum": 100 }
            },
            "additionalProperties": false
        }
    });
    let bash = json!({
        "name": "bash",
        "description": "Run a command with `bash -c` on this node as the daemon user. Returns stdout, \
                        stderr, exit code and duration. The whole process group is killed on timeout \
                        (exit 137, timed_out=true). Output is capped per stream.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "command":          { "type": "string" },
                "cwd":              { "type": "string", "description": "working directory; leading ~ expands to $HOME" },
                "timeout_secs":     { "type": "integer", "description": "default 60, max 600 (100 on a reverse attach; run longer work in the background)" },
                "max_output_bytes": { "type": "integer", "description": "per stream, default 65536, max 1048576" }
            },
            "required": ["command"],
            "additionalProperties": false
        }
    });

    let mouse = json!({
        "name": "mouse",
        "description": "Pointer input on this node's Wayland display (wlroots virtual pointer). Coordinates \
                        are display pixels = screenshot pixels at scale 1 (1920x1080 here). Actions: move, \
                        click, double_click, right_click, drag (x,y → to_x,to_y), scroll (dy/dx in wheel \
                        notches/lines, positive = down/right).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": { "type": "string", "enum": ["move", "click", "double_click", "right_click", "drag", "scroll"] },
                "x": { "type": "number" }, "y": { "type": "number" },
                "to_x": { "type": "number" }, "to_y": { "type": "number" },
                "dx": { "type": "number" }, "dy": { "type": "number" }
            },
            "required": ["action"],
            "additionalProperties": false
        }
    });
    let key = json!({
        "name": "key",
        "description": "Keyboard input via wtype. `type`: send text (unicode, layout independent). `press`: \
                        a key combo such as \"Return\", \"Tab\", \"ctrl+c\", \"ctrl+shift+t\", \"alt+F4\" \
                        (xkb key names; modifiers ctrl/shift/alt/super).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": { "type": "string", "enum": ["type", "press"] },
                "text": { "type": "string" },
                "combo": { "type": "string" }
            },
            "required": ["action"],
            "additionalProperties": false
        }
    });

    // `owner` gets every local tool and every upstream tool. `observe` is the boundary:
    // sys_info + screenshot only, no upstream tool (#59).
    let mut tools: Vec<Value> = vec![sys_info, screenshot, bash, mouse, key]
        .into_iter()
        .chain(crate::jobs::tools::tool_specs())
        .filter(|t| local_tool_allowed(t["name"].as_str().unwrap_or_default(), profile))
        .collect();
    for (_, t) in upstream_tools_for_with(profile, LOCAL_TOOL_NAMES, ups) {
        tools.push(t);
    }
    Value::Array(tools)
}

pub(crate) fn handle_tool_call(
    params: &Value,
    profile: &str,
    cancel: Option<&AtomicBool>,
) -> Result<Value, (i64, String)> {
    handle_tool_call_with(params, profile, cancel, &upstreams())
}

/// `handle_tool_call` over an explicit upstream set (tests pass a fake).
pub(crate) fn handle_tool_call_with(
    params: &Value,
    profile: &str,
    cancel: Option<&AtomicBool>,
    ups: &[Arc<dyn Upstream>],
) -> Result<Value, (i64, String)> {
    let name = params.get("name").and_then(|n| n.as_str()).ok_or_else(|| {
        (
            INVALID_PARAMS,
            "Invalid params: missing tool name".to_string(),
        )
    })?;
    let arguments = params.get("arguments").cloned().unwrap_or(Value::Null);

    // A tool hidden from this profile's list is unknown here too, indistinguishable
    // from one that never existed (same rule as the Swift `scoped(to:)`). Unknown
    // is invalid params, as in Swift: the method exists, the name does not.
    if LOCAL_TOOL_NAMES.contains(&name) && !local_tool_allowed(name, profile) {
        return Err((
            INVALID_PARAMS,
            format!("Invalid params: unknown tool: {name}"),
        ));
    }
    match name {
        "sys_info" => Ok(tool_result(tool_sys_info())),
        "screenshot" => tool_screenshot(&arguments),
        "bash" => tool_bash(&arguments, cancel),
        "mouse" => tool_mouse(&arguments),
        "key" => tool_key(&arguments),
        // Not tied to `cancel`: a job outlives the attach that started it.
        n if JOB_TOOL_NAMES.contains(&n) => crate::jobs::tools::call(n, &arguments),
        other => match upstream_owning_with(other, profile, ups) {
            Some(up) => match null_override_refusal(other, &arguments) {
                Some(why) => Err((INVALID_PARAMS, format!("Invalid params: {why}"))),
                None => up.call(other, arguments).map_err(|e| (-32000, e)),
            },
            None => Err((
                INVALID_PARAMS,
                format!("Invalid params: unknown tool: {other}"),
            )),
        },
    }
}

// ---------------------------------------------------------------------------

#[cfg(test)]
mod profile_tests {
    use super::*;

    #[test]
    fn no_desktop_hides_the_display_and_input_tools_under_every_profile() {
        for profile in PROFILES {
            for (tool, _, desktop) in LOCAL_TOOL_CLASS {
                if *desktop {
                    assert!(
                        !local_tool_allowed_with(tool, profile, true),
                        "{tool} under {profile}"
                    );
                }
            }
        }
        // Off by default, and the rest of the surface is untouched.
        assert!(local_tool_allowed_with("screenshot", "observe", false));
        assert!(local_tool_allowed_with("mouse", "owner", false));
        assert!(local_tool_allowed_with("sys_info", "observe", true));
        assert!(local_tool_allowed_with("bash", "owner", true));
        assert!(local_tool_allowed_with("exec_start", "owner", true));
    }

    #[test]
    fn no_desktop_instructions_do_not_mention_mouse_or_key() {
        for profile in PROFILES {
            let i = instructions_with(profile, true);
            assert!(
                !i.contains("mouse") && !i.contains("`key`"),
                "{profile}: {i}"
            );
        }
        // The job notice stays; with a desktop the UI notice is still there.
        assert!(instructions_with("owner", true).contains("exec_start"));
        assert!(instructions_with("owner", false).contains("`mouse`"));
    }

    fn flagged(body: &str, profile: &str) -> (String, bool) {
        let req = parse_request_bytes(body.as_bytes()).unwrap();
        let cancel = AtomicBool::new(false);
        answer_request_flagged(&req, profile, Some(&cancel)).unwrap()
    }

    #[test]
    fn the_error_flag_covers_a_result_with_is_error_and_a_json_rpc_error() {
        // A real `result.isError: true`: bash asked to run longer than an attach allows is refused
        // as a tool error before anything runs.
        let (body, errored) = flagged(
            r#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"bash","arguments":{"command":"true","timeout_secs":100000}}}"#,
            "owner",
        );
        assert!(
            body.contains("\"result\"") && body.contains("\"isError\":true"),
            "{body}"
        );
        assert!(errored, "{body}");
        // A JSON-RPC error.
        let (body, errored) = flagged(
            r#"{"jsonrpc":"2.0","id":2,"method":"no/such/method"}"#,
            "owner",
        );
        assert!(body.contains("\"error\""), "{body}");
        assert!(errored);
        // An ordinary result is not an error.
        let (_, errored) = flagged(r#"{"jsonrpc":"2.0","id":3,"method":"ping"}"#, "owner");
        assert!(!errored);
    }

    #[test]
    fn the_desktop_tools_are_exactly_the_display_and_input_tools() {
        let mut desktop: Vec<&str> = LOCAL_TOOL_CLASS
            .iter()
            .filter(|(_, _, d)| *d)
            .map(|(n, _, _)| *n)
            .collect();
        desktop.sort_unstable();
        assert_eq!(desktop, ["key", "mouse", "screenshot"]);
        for t in desktop {
            assert!(LOCAL_TOOL_NAMES.contains(&t), "{t}");
            assert!(uses_desktop(t));
        }
        assert!(!uses_desktop("bash") && !uses_desktop("not-a-tool"));
    }

    #[test]
    fn unknown_profiles_including_the_old_sandbox_name_do_not_widen() {
        assert_eq!(PROFILES, ["owner", "observe"]);
        assert_eq!(normalize_profile("owner"), Some("owner"));
        assert_eq!(normalize_profile("observe"), Some("observe"));
        for name in [
            "desktop", "sandbox", "Sandbox", "Desktop", "browser", "OWNER", "",
        ] {
            assert_eq!(normalize_profile(name), None, "{name}");
            assert!(!local_tool_allowed("sys_info", name), "{name}");
            assert!(!upstream_tool_allowed("browser_navigate", name), "{name}");
        }
        let d = resolve_requested_profile("desktop").unwrap();
        assert_eq!(d.profile, "observe", "desktop never widens to owner");
        assert_eq!(d.requested, "desktop");
        assert_eq!(d.warning, Some(DESKTOP_RETIRED_WARNING));
        for name in ["sandbox", "Desktop", "OWNER", "browser", " owner", ""] {
            assert_eq!(resolve_requested_profile(name), None, "{name}");
        }
    }

    #[test]
    fn owner_gets_every_upstream_tool_and_observe_none() {
        for tool in [
            "browser_evaluate",
            "browser_run_code_unsafe",
            "browser_navigate",
            "browser_something_new",
        ] {
            assert!(upstream_tool_allowed(tool, "owner"), "{tool}");
            assert!(!upstream_tool_allowed(tool, "observe"), "{tool}");
        }
    }

    /// Local tool names as actually served under `profile` (no upstream in tests).
    fn served(profile: &str) -> Vec<String> {
        tool_list(profile)
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["name"].as_str().unwrap().to_owned())
            .filter(|n| !n.starts_with("browser_"))
            .collect()
    }

    #[test]
    fn every_served_tool_is_classified_and_the_lists_agree() {
        let served = served("owner");
        let mut sorted_served = served.clone();
        sorted_served.sort();
        let mut names: Vec<String> = LOCAL_TOOL_NAMES.iter().map(|s| s.to_string()).collect();
        names.sort();
        assert_eq!(
            sorted_served, names,
            "tool_list and LOCAL_TOOL_NAMES disagree"
        );
        let unclassified: Vec<_> = served
            .iter()
            .filter(|n| local_tool_class(n).is_none())
            .collect();
        assert!(
            unclassified.is_empty(),
            "classify in LOCAL_TOOL_CLASS: {unclassified:?}"
        );
        let stale: Vec<_> = LOCAL_TOOL_CLASS
            .iter()
            .filter(|(n, _, _)| !served.iter().any(|s| s == n))
            .collect();
        assert!(stale.is_empty(), "classified but not served: {stale:?}");
    }

    #[test]
    fn no_profile_claims_to_be_narrower_than_it_is() {
        for profile in PROFILES.iter().copied() {
            let shell: Vec<String> = served(profile)
                .into_iter()
                .filter(|n| local_tool_class(n) == Some(ToolClass::Shell))
                .collect();
            if profile_is_shell_equivalent(profile) {
                assert!(
                    !shell.is_empty(),
                    "{profile} is marked shell-equivalent; keep it honest"
                );
            } else {
                assert!(
                    shell.is_empty(),
                    "{profile} claims no shell but serves {shell:?}"
                );
                let acting: Vec<String> = served(profile)
                    .into_iter()
                    .filter(|n| local_tool_class(n) != Some(ToolClass::Observe))
                    .collect();
                assert!(
                    acting.is_empty(),
                    "{profile} serves tools that act: {acting:?}"
                );
            }
        }
    }

    #[test]
    fn observe_can_only_look() {
        for tool in ["sys_info", "screenshot"] {
            assert!(local_tool_allowed(tool, "observe"), "{tool}");
        }
        for tool in [
            "bash",
            "mouse",
            "key",
            "exec_start",
            "exec_poll",
            "exec_list",
            "exec_cancel",
            "something_new",
        ] {
            assert!(!local_tool_allowed(tool, "observe"), "{tool}");
        }
        for tool in [
            "browser_navigate",
            "browser_snapshot",
            "browser_take_screenshot",
        ] {
            assert!(!upstream_tool_allowed(tool, "observe"), "{tool}");
        }
        assert!(
            !local_tool_allowed("bash", "nonsense"),
            "unknown profiles get nothing"
        );
    }

    /// The job tools are shell-class and owner-only (#32 item 4): listed and
    /// callable under `owner`, absent and unknown under every other profile.
    #[test]
    fn job_tools_are_shell_class_and_owner_only() {
        for tool in JOB_TOOL_NAMES {
            assert_eq!(local_tool_class(tool), Some(ToolClass::Shell), "{tool}");
            assert!(local_tool_allowed(tool, "owner"), "{tool}");
            for profile in ["desktop", "observe", "sandbox", "nonsense"] {
                assert!(!local_tool_allowed(tool, profile), "{tool} under {profile}");
                assert!(
                    !served(profile).iter().any(|n| n == *tool),
                    "{tool} listed under {profile}"
                );
                let call =
                    json!({"name": tool, "arguments": {"job_id": "job-x", "command": "true"}});
                assert_eq!(
                    handle_tool_call(&call, profile, None).unwrap_err().0,
                    INVALID_PARAMS,
                    "{tool} callable under {profile}"
                );
            }
            assert!(!OBSERVE_TOOLS.contains(tool));
        }
        assert!(served("owner").iter().any(|n| n == "exec_start"));
    }

    /// A refused long `bash` and `initialize` point at `exec_start` + `exec_poll`.
    /// Under `observe` a long `bash` is not refused by name: it is an unknown tool (#59).
    #[test]
    fn long_work_advice_follows_the_job_tools() {
        let call = json!({"name": "bash", "arguments": {"command": "true", "timeout_secs": 101}});
        let text = |profile: &str| {
            refuse_long_bash(&call, profile).unwrap()["content"][0]["text"]
                .as_str()
                .unwrap()
                .to_string()
        };
        assert!(text("owner").contains("exec_start") && text("owner").contains("exec_poll"));
        assert!(!text("owner").contains("nohup"));
        assert!(instructions("owner").contains("exec_start"));
        assert!(instructions("owner").contains("exec_poll"));
        assert!(!instructions("observe").contains("exec_"));
        assert!(!instructions("observe").contains("nohup"));

        assert_eq!(refuse_long_bash(&call, "observe"), None);
        let frame =
            json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": call}).to_string();
        let cancel = AtomicBool::new(false);
        let r: Value =
            serde_json::from_str(&answer_attached(&frame, "observe", &cancel).unwrap()).unwrap();
        assert_eq!(r["error"]["code"], INVALID_PARAMS, "{r}");
        assert_eq!(r["error"]["message"], "Invalid params: unknown tool: bash");
    }
}
