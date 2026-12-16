//! Outbound half of reverse attach: mint an attach secret at the runtime, dial `/tools/attach/{session}` over WebSocket, serve MCP on it with the grant's profile, redial/stop per the disposition table.

use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};
use std::io::{ErrorKind, Read};
use std::net::{IpAddr, Shutdown, SocketAddr, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use serde_json::{json, Value};
use tungstenite::http::Request;
use tungstenite::protocol::{frame::coding::CloseCode, CloseFrame, WebSocketConfig};
use tungstenite::stream::MaybeTlsStream;
use tungstenite::{Error, HandshakeError, Message, WebSocket};

use super::owner_table::{Binding, OwnerTable};
use super::*;
use crate::mcp::{answer_attached, error_response, parse_request};

// mint(): replicate the Swift runtimeMintRequest contract (http/ws and https/wss)
// ---------------------------------------------------------------------------

/// Largest mint response read. A real one is a few hundred bytes of JSON.
const MINT_MAX_BODY: u64 = 64 * 1024;
const MINT_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const MINT_READ_TIMEOUT: Duration = Duration::from_secs(15);
const MINT_TOTAL_TIMEOUT: Duration = Duration::from_secs(30);

/// Root certificates a `https` mint verifies the runtime against. There is no way to turn
/// verification off. Production uses `system()`; tests build one around their own root with
/// `with_root_der`, which only exists in test builds.
pub(crate) struct MintTrust {
    roots: ureq::tls::RootCerts,
}

impl MintTrust {
    /// The system root store, the same source the dial's `rustls-tls-native-roots` reads. A
    /// host with no usable system roots falls back to the bundled webpki roots, never to
    /// "trust anything".
    pub(crate) fn system() -> Self {
        let roots = match rustls_native_certs::load_native_certs() {
            Ok(certs) if !certs.is_empty() => ureq::tls::RootCerts::from(
                certs
                    .iter()
                    .map(|c| ureq::tls::Certificate::from_der(c.as_ref()).to_owned()),
            ),
            _ => ureq::tls::RootCerts::WebPki,
        };
        MintTrust { roots }
    }

    #[cfg(test)]
    pub(crate) fn with_root_der(der: &[u8]) -> Self {
        MintTrust {
            roots: ureq::tls::RootCerts::from([ureq::tls::Certificate::from_der(der).to_owned()]),
        }
    }
}

/// Replaces every occurrence of the credential in text that may reach a log or an error.
fn redact(text: &str, credential: &str) -> String {
    if credential.is_empty() {
        text.to_string()
    } else {
        text.replace(credential, "[redacted]")
    }
}

/// Fixed hint for a non-2xx mint status. Runtime bytes are never copied into the error: a
/// runtime can echo the credential in an encoded form (base64, entities, escapes, a partial
/// echo) that no redaction list can cover.
pub(crate) fn mint_error_hint(status: u16) -> &'static str {
    match status {
        401 | 403 => "the runtime refused the admin credential",
        404 => "the runtime has no such session or endpoint; check the runtime address and session",
        400 => "the runtime rejected the request; check the session id and the requested lifetime",
        429 => {
            "the runtime is rate-limiting failed admin credential attempts; check the credential, wait, and try again"
        }
        503 => "the runtime or proxy is temporarily unavailable or busy; try again",
        501 => {
            "the runtime's tools-attach plane is disabled; set [pty].tools_listen or PTY_TOOLS_LISTEN on the runtime"
        }
        _ => "the runtime refused the request",
    }
}

/// Decodes `%XX` escapes, or returns None when an escape is not two hex digits.
fn percent_decode(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = bytes.get(i + 1..i + 3)?;
            if !hex.iter().all(u8::is_ascii_hexdigit) {
                return None;
            }
            let byte = u8::from_str_radix(std::str::from_utf8(hex).ok()?, 16).ok()?;
            out.push(byte);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    Some(String::from_utf8_lossy(&out).into_owned())
}

/// A failed mint: the redacted message, plus the runtime's own cap when its 400 named one.
#[derive(Debug)]
pub(crate) struct MintFailure {
    pub(crate) message: String,
    /// `max_ttl_secs` of a runtime 400: an unsigned integer in 1..=365 d and below the requested
    /// lease. Nothing else from the runtime's body is read or echoed.
    pub(crate) max_ttl_secs: Option<u64>,
}

pub(crate) struct MintOutcome {
    pub(crate) secret: String,
    pub(crate) expires_in: u64,
    pub(crate) computer_id: Option<String>,
}

#[allow(dead_code)]
pub(crate) fn mint_detailed(
    runtime: &str,
    session: &str,
    admin_credential: &str,
    ttl_secs: u64,
) -> Result<(String, u64), MintFailure> {
    mint_detailed_with(
        &MintTrust::system(),
        runtime,
        session,
        admin_credential,
        ttl_secs,
    )
}

pub(crate) fn mint_slot(
    runtime: &str,
    session: &str,
    admin_credential: &str,
    ttl_secs: u64,
    computer_id: Option<&str>,
    legacy_slot: bool,
) -> Result<MintOutcome, MintFailure> {
    mint_slot_with(
        &MintTrust::system(),
        runtime,
        session,
        admin_credential,
        ttl_secs,
        computer_id,
        legacy_slot,
    )
}

pub(crate) fn mint_slot_with(
    trust: &MintTrust,
    runtime: &str,
    session: &str,
    admin_credential: &str,
    ttl_secs: u64,
    computer_id: Option<&str>,
    legacy_slot: bool,
) -> Result<MintOutcome, MintFailure> {
    let mut cap = None;
    mint_inner(
        trust,
        runtime,
        session,
        admin_credential,
        ttl_secs,
        computer_id,
        legacy_slot,
        false,
        &mut cap,
    )
    .map_err(|e| MintFailure {
        message: redact(&e, admin_credential),
        max_ttl_secs: cap,
    })
}

#[cfg(test)]
pub(crate) fn mint_with(
    trust: &MintTrust,
    runtime: &str,
    session: &str,
    admin_credential: &str,
    ttl_secs: u64,
) -> Result<(String, u64), String> {
    mint_detailed_with(trust, runtime, session, admin_credential, ttl_secs).map_err(|f| f.message)
}

pub(crate) fn mint_detailed_with(
    trust: &MintTrust,
    runtime: &str,
    session: &str,
    admin_credential: &str,
    ttl_secs: u64,
) -> Result<(String, u64), MintFailure> {
    // Every error is redacted once more after all caller-derived text (the runtime authority
    // included) is interpolated, so no path can echo the credential.
    let mut cap = None;
    let cid = super::computer_id::current();
    mint_inner(
        trust,
        runtime,
        session,
        admin_credential,
        ttl_secs,
        Some(&cid),
        false,
        true,
        &mut cap,
    )
    .map(|o| (o.secret, o.expires_in))
    .map_err(|e| MintFailure {
        message: redact(&e, admin_credential),
        max_ttl_secs: cap,
    })
}

/// A JSON number that is a whole non-negative integer, as the macOS daemon reads it
/// (`JSONValue.intValue`): `86400.0` counts, `86400.5` and `"-1"` do not.
fn whole_u64(v: &Value) -> Option<u64> {
    if let Some(n) = v.as_u64() {
        return Some(n);
    }
    let n = v.as_f64()?;
    if n.fract() == 0.0 && (0.0..=u64::MAX as f64).contains(&n) {
        Some(n as u64)
    } else {
        None
    }
}

/// The runtime's `max_ttl_secs` from a 400 body, only a whole number in 1..=365 d.
fn runtime_cap(body: &str) -> Option<u64> {
    let n = serde_json::from_str::<Value>(body.trim())
        .ok()?
        .get("max_ttl_secs")
        .and_then(whole_u64)?;
    (1..=crate::lease_cap::MAX_SECS).contains(&n).then_some(n)
}

struct MintTarget {
    https: bool,
    rest: String,
}

/// Pure validation of the caller-controlled mint inputs, before any request or
/// persistence. Kept separate so the Swift conformance vectors exercise the same
/// rules on both implementations.
fn mint_target(runtime: &str, session: &str, admin_credential: &str) -> Result<MintTarget, String> {
    // Map scheme ws->http, wss->https. Plain http stays what it was: any ws:// runtime.
    let (https, rest) = if let Some(rest) = runtime.strip_prefix("wss://") {
        (true, rest)
    } else if let Some(rest) = runtime.strip_prefix("ws://") {
        (false, rest)
    } else {
        return Err("unsupported runtime scheme for mint: use ws:// or wss://".to_string());
    };
    let rest = strip_trailing_slashes(rest);
    // The runtime string is never echoed below: it must not carry userinfo, a query or a
    // fragment, so nothing in it can be a second credential or a redirect of the request.
    // Percent escapes are allowed in the path prefix only. The decoded path must pass the
    // same check, so `%40` or `%3F` cannot smuggle userinfo or a query past it.
    let has_bad_char = |s: &str| {
        s.chars()
            .any(|c| c.is_control() || c.is_whitespace() || matches!(c, '@' | '?' | '#' | '\\'))
    };
    let host_part = rest.split('/').next().unwrap_or(rest);
    let decoded = percent_decode(rest);
    if rest.is_empty()
        || rest.starts_with('/')
        || host_part.contains('%')
        || has_bad_char(rest)
        || decoded.as_deref().is_none_or(|d| {
            d.chars()
                .any(|c| c.is_control() || matches!(c, '@' | '?' | '#' | '\\'))
        })
    {
        return Err(
            "runtime must be ws://host[:port][/prefix] or wss://host[:port][/prefix], \
             with no user info, query or fragment"
                .to_string(),
        );
    }
    if admin_credential.chars().any(|c| c.is_control()) {
        return Err("admin credential contains a control character".to_string());
    }
    // The runtime and session are stored in grants.json and shown by the grant list, so the
    // admin credential must not be a substring of either: refuse before any request, and
    // without echoing either value.
    if !admin_credential.is_empty()
        && (runtime.contains(admin_credential)
            || decoded
                .as_deref()
                .is_some_and(|d| d.contains(admin_credential))
            || session.contains(admin_credential))
    {
        return Err(
            "runtime and session must not contain the admin credential; the runtime address \
             is stored and listed"
                .to_string(),
        );
    }
    Ok(MintTarget {
        https,
        rest: rest.to_string(),
    })
}

/// Test-only entry point for the shared conformance vectors. `mint_inner` calls
/// `mint_target` directly; this wrapper exists so the vectors can assert the
/// accept/reject decision without a runtime.
#[cfg(test)]
pub(crate) fn validate_mint_inputs(
    runtime: &str,
    session: &str,
    admin_credential: &str,
) -> Result<(), String> {
    mint_target(runtime, session, admin_credential).map(|_| ())
}

#[allow(clippy::too_many_arguments)]
fn mint_inner(
    trust: &MintTrust,
    runtime: &str,
    session: &str,
    admin_credential: &str,
    ttl_secs: u64,
    computer_id: Option<&str>,
    legacy_slot: bool,
    allow_legacy_omission: bool,
    cap_out: &mut Option<u64>,
) -> Result<MintOutcome, String> {
    let MintTarget { https, rest } = mint_target(runtime, session, admin_credential)?;
    let authority = rest.split('/').next().unwrap_or(&rest).to_string();
    let url = format!(
        "{}://{}/admin/sessions/{}/tools-attach",
        if https { "https" } else { "http" },
        rest,
        session
    );
    let body = match computer_id {
        Some(cid) if !cid.is_empty() => {
            json!({ "ttl_secs": ttl_secs, "computer_id": cid }).to_string()
        }
        _ => json!({ "ttl_secs": ttl_secs }).to_string(),
    };

    let tls = ureq::tls::TlsConfig::builder()
        .root_certs(trust.roots.clone())
        .build();
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .proxy(None)
        .https_only(https)
        .max_redirects(0)
        .max_redirects_will_error(false)
        .http_status_as_error(false)
        .user_agent("oab-computer")
        .accept_encoding("identity")
        .tls_config(tls)
        .timeout_connect(Some(MINT_CONNECT_TIMEOUT))
        .timeout_per_read(Some(MINT_READ_TIMEOUT))
        .timeout_global(Some(MINT_TOTAL_TIMEOUT))
        .build()
        .into();

    let mut response = agent
        .post(&url)
        .header("Authorization", format!("Bearer {admin_credential}"))
        .content_type("application/json")
        .send(body.as_str())
        .map_err(|e| {
            let detail = redact(&e.to_string(), admin_credential);
            if https {
                format!(
                    "mint to {authority} failed: {detail} (the runtime's certificate must be \
                     valid for that host and chain to a system root certificate)"
                )
            } else {
                format!("mint to {authority} failed: {detail}")
            }
        })?;

    let status = response.status().as_u16();
    if (300..=399).contains(&status) {
        return Err(format!(
            "mint HTTP {status}: the runtime redirected the request; redirects are never \
             followed, so use the runtime's final address"
        ));
    }
    if !(200..=299).contains(&status) {
        if status == 400 {
            // Best-effort read for `max_ttl_secs`; an oversized or unreadable 400 body still
            // reports `mint HTTP 400: ...` instead of hiding the status behind a body error.
            let mut raw = Vec::new();
            if response
                .body_mut()
                .as_reader()
                .take(MINT_MAX_BODY + 1)
                .read_to_end(&mut raw)
                .is_ok()
                && raw.len() as u64 <= MINT_MAX_BODY
            {
                let resp_body = String::from_utf8_lossy(&raw);
                // Only a cap below the lease asked for is a cap the caller can act on.
                *cap_out = runtime_cap(&resp_body).filter(|n| *n < ttl_secs);
            }
        }
        return Err(format!("mint HTTP {status}: {}", mint_error_hint(status)));
    }
    if status != 201 {
        return Err(format!(
            "mint response unexpected HTTP {status}; expected 201"
        ));
    }

    let mut raw = Vec::new();
    response
        .body_mut()
        .as_reader()
        .take(MINT_MAX_BODY + 1)
        .read_to_end(&mut raw)
        .map_err(|e| {
            format!(
                "mint response read failed: {}",
                redact(&e.to_string(), admin_credential)
            )
        })?;
    if raw.len() as u64 > MINT_MAX_BODY {
        return Err(format!(
            "mint response from {authority} exceeds {MINT_MAX_BODY} bytes; refused"
        ));
    }

    let (secret, expires_in, resp_cid, resp_attach) =
        parse_mint_response_with_slot(status, &raw, admin_credential, ttl_secs)?;
    let bound_cid = bind_mint_slot(
        session,
        computer_id,
        legacy_slot || allow_legacy_omission,
        resp_cid.as_deref(),
        resp_attach.as_deref(),
    )?;
    Ok(MintOutcome {
        secret,
        expires_in,
        computer_id: bound_cid,
    })
}

/// Pure parser for a 2xx mint response, shared with the conformance vectors.
#[cfg(test)]
pub(crate) fn parse_mint_response(
    status: u16,
    raw: &[u8],
    admin_credential: &str,
    ttl_secs: u64,
) -> Result<(String, u64), String> {
    let (secret, expires_in, _, _) =
        parse_mint_response_with_slot(status, raw, admin_credential, ttl_secs)?;
    Ok((secret, expires_in))
}

fn parse_mint_response_with_slot(
    status: u16,
    raw: &[u8],
    admin_credential: &str,
    ttl_secs: u64,
) -> Result<(String, u64, Option<String>, Option<String>), String> {
    if status != 201 {
        return Err(format!(
            "mint response unexpected HTTP {status}; expected 201"
        ));
    }
    let resp_body = String::from_utf8_lossy(raw);
    let v: Value = serde_json::from_str(resp_body.trim())
        .map_err(|e| format!("mint response parse error: {e}"))?;

    let secret = v
        .get("secret")
        .and_then(|s| s.as_str())
        .ok_or_else(|| "mint response missing secret".to_string())?
        .to_string();
    if secret.is_empty() {
        return Err("mint response returned an empty attach secret; refused".to_string());
    }
    // Checked on the decoded value: a JSON-escaped echo of the credential only shows up
    // here, and would otherwise be stored in grants.json as the attach secret.
    if !admin_credential.is_empty() && secret.contains(admin_credential) {
        return Err(
            "mint response carried the admin credential as the attach secret; refused".to_string(),
        );
    }

    // Without a positive `expires_in_secs` the lease asked for is kept, but never more than 24 h, so a
    // reply without the field cannot leave a long grant stored here (same rule as the macOS daemon).
    let expires_in = v
        .get("expires_in_secs")
        .and_then(whole_u64)
        .filter(|e| *e > 0)
        .unwrap_or(ttl_secs.min(crate::lease_cap::DEFAULT_SECS));

    let resp_cid = v
        .get("computer_id")
        .and_then(|s| s.as_str())
        .map(String::from);
    let resp_attach = v.get("attach").and_then(|s| s.as_str()).map(String::from);

    Ok((secret, expires_in, resp_cid, resp_attach))
}

/// Verifies and binds the `(session, computer_id)` slot returned by a 201 mint response (#384).
/// Fails closed on malformed `attach`/`computer_id`, slot mismatch, or an unrequested legacy omission.
pub(crate) fn bind_mint_slot(
    session: &str,
    requested_computer_id: Option<&str>,
    legacy_slot: bool,
    mint_computer_id: Option<&str>,
    mint_attach: Option<&str>,
) -> Result<Option<String>, String> {
    let mut attach_slot: Option<&str> = None;
    if let Some(raw_attach) = mint_attach {
        if !raw_attach.starts_with("/tools/attach/")
            || raw_attach.contains('?')
            || raw_attach.contains('#')
            || raw_attach.contains('\\')
            || raw_attach
                .chars()
                .any(|c| c.is_control() || c.is_whitespace())
        {
            return Err("mint response returned an invalid attach path; refused".to_string());
        }
        let suffix = &raw_attach["/tools/attach/".len()..];
        let parts: Vec<&str> = suffix.split('/').collect();
        match parts.as_slice() {
            [s] if *s == session => attach_slot = None,
            [s, slot] if *s == session && super::computer_id::is_valid(slot) => {
                attach_slot = Some(*slot)
            }
            _ => return Err("mint response returned an invalid attach path; refused".to_string()),
        }
    }
    if let Some(cid) = mint_computer_id {
        if !super::computer_id::is_valid(cid) {
            return Err("mint response returned an invalid computer_id; refused".to_string());
        }
        if let Some(slot) = attach_slot {
            if slot != cid {
                return Err(
                    "mint response computer_id did not match attach path; refused".to_string(),
                );
            }
        }
    }
    let bound_slot = mint_computer_id.or(attach_slot).map(String::from);
    if let Some(req_cid) = requested_computer_id {
        match bound_slot {
            None => {
                if legacy_slot {
                    Ok(None)
                } else {
                    Err(
                        "mint response omitted computer_id and attach; pass legacy_slot: true for legacy runtimes"
                            .to_string(),
                    )
                }
            }
            Some(slot) => {
                if slot != req_cid {
                    Err(
                        "mint response computer_id did not match requested computer_id; refused"
                            .to_string(),
                    )
                } else {
                    Ok(Some(slot))
                }
            }
        }
    } else {
        Ok(bound_slot)
    }
}

// ---------------------------------------------------------------------------
// WebSocket dial loop
// ---------------------------------------------------------------------------

pub(crate) struct DialGrant {
    pub(crate) runtime: String,
    pub(crate) session: String,
    pub(crate) computer_id: Option<String>,
    pub(crate) secret: String,
    pub(crate) profile: String,
    pub(crate) deadline_epoch_secs: u64,
    pub(crate) registry: Registry,
    pub(crate) grant_id: String,
    pub(crate) cancelled: Arc<AtomicBool>,
    pub(crate) tuning: DialTuning,
    /// Set for an owner grant: every dial binds this row first and attaches only while the binding is current.
    pub(crate) owner: Option<OwnerDial>,
}

/// The owner-table row one dial is bound to. Observe grants have none. The
/// owner socket passes one for every row it creates (`http::start_owner_dial`).
pub(crate) struct OwnerDial {
    pub(crate) table: Arc<OwnerTable>,
    /// The row id in `table`.
    pub(crate) id: String,
    /// Verified tailnet peer IPs (`100.64.0.0/10`) pinned at grant creation time, if any.
    pub(crate) pinned_ips: Option<Vec<IpAddr>>,
    /// Test gate, run on the dial thread between the bind and the connect.
    #[cfg(test)]
    pub(crate) after_bind: Option<Arc<dyn Fn() + Send + Sync>>,
}

/// Timers of one attached socket. Production uses `Default`; tests change them.
#[derive(Clone, Copy)]
pub(crate) struct DialTuning {
    /// How often we ping the runtime while attached, below its 20 s ping
    /// interval (any inbound frame counts as alive there). `None` turns our own
    /// pings off (tests).
    pub(crate) keepalive: Option<Duration>,
    /// A connection that stayed up this long resets the redial backoff.
    pub(crate) stable_after: Duration,
    /// How long one read may block while no call runs (`IDLE_READ_POLL`).
    pub(crate) idle_read_poll: Duration,
    /// Redial a silent peer past this limit so a half-open socket recovers cleanly
    /// (above the runtime's 20 s ping interval × 3).
    pub(crate) inbound_idle: Option<Duration>,
    pub(crate) max_calls: Option<usize>,
}

impl Default for DialTuning {
    fn default() -> Self {
        DialTuning {
            keepalive: Some(Duration::from_secs(15)),
            stable_after: Duration::from_secs(60),
            idle_read_poll: IDLE_READ_POLL,
            inbound_idle: Some(Duration::from_secs(75)),
            max_calls: None,
        }
    }
}

const DIAL_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const DIAL_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(8);

/// How long one `read` may block while a call is running. The attached loop is
/// also the socket's only writer, so this bounds how long a finished call's reply
/// waits to be sent.
const READ_POLL: Duration = Duration::from_millis(20);

/// How long one `read` may block on an idle attach (no call running), capped at
/// the next keepalive ping. Inbound frames, including the runtime's pings, end
/// the read at once; this only bounds how long a DELETE waits to close the
/// socket.
const IDLE_READ_POLL: Duration = Duration::from_millis(250);

pub(crate) fn dial_loop(config: DialGrant) {
    let DialGrant {
        runtime,
        session,
        computer_id,
        secret,
        profile,
        deadline_epoch_secs,
        registry,
        grant_id,
        cancelled,
        tuning,
        owner,
    } = config;
    let mut backoff: u64 = 1;
    let cap: u64 = 30;
    let mut reconnect_attempts: u32 = 0;
    let mut last_binding: Option<Binding> = None;

    loop {
        if cancelled.load(Ordering::Acquire) {
            eprintln!("attach {session}: shutting down; stopping reconnect loop");
            return;
        }
        if now_epoch_secs() >= deadline_epoch_secs {
            break;
        }

        set_state(&registry, &grant_id, "dialing");
        // An owner dial binds its row under the table lock before every dial, so each redial takes the same path.
        // A refused bind (unknown row, wrong or empty secret, expired or revoked) ends the grant without a dial.
        let binding = match owner.as_ref() {
            None => None,
            Some(o) => match o.table.bind(&o.id, &secret, now_epoch_secs()) {
                Some(b) => Some(b),
                None => {
                    // A refused secret leaves the row alone; a row past its expiry goes now.
                    if let Some(o) = owner.as_ref() {
                        o.table.remove_if_expired(&o.id, now_epoch_secs());
                    }
                    set_ended(&registry, &grant_id, "owner bind refused");
                    return;
                }
            },
        };
        last_binding = binding.clone();
        #[cfg(test)]
        run_after_bind(owner.as_ref());
        let current = || attach_current(owner.as_ref(), binding.as_ref());
        if !current() {
            retire_owner(owner.as_ref(), binding.as_ref());
            set_ended(&registry, &grant_id, "owner no longer current");
            return;
        }
        let url = attach_url(&runtime, &session, computer_id.as_deref());

        let disconnect_reason: String;
        if let Ok(req) = build_ws_request(&url, &secret) {
            match dial_with_timeout_pinned(
                req,
                DIAL_CONNECT_TIMEOUT,
                DIAL_HANDSHAKE_TIMEOUT,
                16 * 1024 * 1024,
                owner.as_ref().and_then(|o| o.pinned_ips.as_deref()),
            ) {
                Ok(mut socket) => {
                    // A revoke or a newer bind during the handshake: close without attaching.
                    if !current() {
                        let _ = socket.close(None);
                        let _ = socket.flush();
                        retire_owner(owner.as_ref(), binding.as_ref());
                        set_ended(&registry, &grant_id, "owner no longer current");
                        return;
                    }
                    let connected_at = Instant::now();
                    let attached_epoch = now_epoch_secs();
                    if reconnect_attempts > 0 {
                        let stamp = format_iso8601_utc(attached_epoch);
                        eprintln!(
                            "attach {session}: reconnected after {reconnect_attempts} attempt(s) at {stamp}"
                        );
                    } else {
                        eprintln!("attach {session}: attached");
                    }
                    reconnect_attempts = 0;
                    set_attached(&registry, &grant_id, attached_epoch);
                    let log_prefix = format!("attach {session}");
                    let end = serve_socket_logged(
                        &mut socket,
                        &profile,
                        cancelled.as_ref(),
                        &tuning,
                        disposition_close,
                        None,
                        None,
                        &log_prefix,
                        &current,
                    );
                    // Only a connection that stayed up resets the backoff, so a
                    // runtime that accepts and drops at once is not redialled every
                    // second.
                    if connected_at.elapsed() >= tuning.stable_after {
                        backoff = 1;
                    }
                    match end {
                        SocketEnd::Cancelled => {
                            // A revoke sets `cancelled` and owns the state. A row that stopped being current without it
                            // (expiry, or a newer bind) is recorded here.
                            if !cancelled.load(Ordering::Acquire) {
                                retire_owner(owner.as_ref(), binding.as_ref());
                                set_ended(&registry, &grant_id, "owner no longer current");
                            } else {
                                eprintln!(
                                    "attach {session}: shutting down; stopping reconnect loop"
                                );
                            }
                            return;
                        }
                        SocketEnd::Stop(reason) => {
                            retire_owner(owner.as_ref(), binding.as_ref());
                            set_ended(&registry, &grant_id, &reason);
                            return;
                        }
                        SocketEnd::Redial => {
                            disconnect_reason = String::from("connection interrupted");
                        }
                    }
                }
                Err(DialError::Network(_)) => {
                    disconnect_reason = String::from("dial failed");
                }
                Err(DialError::Handshake(error)) => {
                    if let Some(status) = handshake_status(&error) {
                        match disposition_handshake(status) {
                            Disposition::Stop(reason) => {
                                retire_owner(owner.as_ref(), binding.as_ref());
                                set_ended(&registry, &grant_id, &reason);
                                return;
                            }
                            Disposition::Redial => {
                                disconnect_reason = format!("handshake HTTP {status}");
                            }
                        }
                    } else {
                        disconnect_reason = String::from("dial failed");
                    }
                }
            }
        } else {
            disconnect_reason = String::from("invalid attach request");
        }

        let prev_backoff = backoff;
        let Some(wait) =
            next_redial_wait(deadline_epoch_secs, &mut backoff, cap, cancelled.as_ref())
        else {
            break;
        };
        reconnect_attempts = reconnect_attempts.saturating_add(1);
        set_reconnecting(
            &registry,
            &grant_id,
            reconnect_attempts,
            wait.as_secs_f64().round() as u64,
        );
        eprintln!(
            "attach {session}: {disconnect_reason}; redial attempt #{reconnect_attempts} in {:.1}s (backoff {prev_backoff}s, max {cap}s)",
            wait.as_secs_f64()
        );
        if !sleep_wait(wait, deadline_epoch_secs, cancelled.as_ref()) {
            break;
        }
    }

    if cancelled.load(Ordering::Acquire) {
        eprintln!("attach {session}: shutting down; stopping reconnect loop");
    } else {
        retire_owner(owner.as_ref(), last_binding.as_ref());
        set_ended(&registry, &grant_id, "deadline");
    }
}

#[derive(Debug)]
pub(crate) enum DialError {
    Network(&'static str),
    Handshake(Box<Error>),
}

pub(crate) const MAX_DNS_INFLIGHT: usize = 8;
static DNS_INFLIGHT: AtomicUsize = AtomicUsize::new(0);

#[cfg(test)]
pub(crate) fn dns_inflight_count() -> usize {
    DNS_INFLIGHT.load(Ordering::Acquire)
}

struct DnsSlotGuard;

impl DnsSlotGuard {
    fn try_acquire() -> Option<Self> {
        let mut cur = DNS_INFLIGHT.load(Ordering::Acquire);
        loop {
            if cur >= MAX_DNS_INFLIGHT {
                return None;
            }
            match DNS_INFLIGHT.compare_exchange_weak(
                cur,
                cur + 1,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => return Some(Self),
                Err(actual) => cur = actual,
            }
        }
    }
}

impl Drop for DnsSlotGuard {
    fn drop(&mut self) {
        DNS_INFLIGHT.fetch_sub(1, Ordering::AcqRel);
    }
}

pub(crate) fn resolve_with_fn<F>(timeout: Duration, lookup: F) -> Result<Vec<SocketAddr>, DialError>
where
    F: FnOnce() -> std::io::Result<Vec<SocketAddr>> + Send + 'static,
{
    let Some(guard) = DnsSlotGuard::try_acquire() else {
        return Err(DialError::Network("DNS lookup capacity reached"));
    };
    let (tx, rx) = mpsc::channel();
    let spawn = thread::Builder::new()
        .name("ws-dns-lookup".into())
        .spawn(move || {
            let _guard = guard;
            let _ = tx.send(lookup());
        });
    if spawn.is_err() {
        return Err(DialError::Network("cannot start DNS lookup"));
    }
    match rx.recv_timeout(timeout) {
        Ok(Ok(addrs)) if !addrs.is_empty() => Ok(addrs),
        Ok(Ok(_)) | Ok(Err(_)) | Err(mpsc::RecvTimeoutError::Disconnected) => {
            Err(DialError::Network("DNS resolution failed"))
        }
        Err(mpsc::RecvTimeoutError::Timeout) => Err(DialError::Network("DNS resolution timed out")),
    }
}

fn resolve_with_timeout(
    host: &str,
    port: u16,
    timeout: Duration,
) -> Result<Vec<SocketAddr>, DialError> {
    let bare = host.trim_matches(['[', ']']);
    if let Ok(ip) = bare.parse::<IpAddr>() {
        return Ok(vec![SocketAddr::new(ip, port)]);
    }
    let host_owned = bare.to_string();
    resolve_with_fn(timeout, move || {
        (host_owned.as_str(), port)
            .to_socket_addrs()
            .map(Iterator::collect)
    })
}

pub(crate) fn dial_with_timeout(
    request: Request<()>,
    connect_timeout: Duration,
    handshake_timeout: Duration,
    max_frame_bytes: usize,
) -> Result<WebSocket<MaybeTlsStream<TcpStream>>, DialError> {
    dial_with_timeout_pinned(
        request,
        connect_timeout,
        handshake_timeout,
        max_frame_bytes,
        None,
    )
}

/// Dial `request`, bypassing DNS when `pinned_ips` is `Some` (verified tailnet peer).
/// TLS SNI and certificate verification still use the request's `*.ts.net` hostname, which
/// guards against pin staleness if a peer's CGNAT IP is reassigned during the grant lifetime.
pub(crate) fn dial_with_timeout_pinned(
    request: Request<()>,
    connect_timeout: Duration,
    handshake_timeout: Duration,
    max_frame_bytes: usize,
    pinned_ips: Option<&[IpAddr]>,
) -> Result<WebSocket<MaybeTlsStream<TcpStream>>, DialError> {
    dial_with_timeout_pinned_connector(
        request,
        connect_timeout,
        handshake_timeout,
        max_frame_bytes,
        pinned_ips,
        None,
    )
}

#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn dial_with_timeout_pinned_connector(
    request: Request<()>,
    connect_timeout: Duration,
    handshake_timeout: Duration,
    max_frame_bytes: usize,
    pinned_ips: Option<&[IpAddr]>,
    connector: Option<tungstenite::Connector>,
) -> Result<WebSocket<MaybeTlsStream<TcpStream>>, DialError> {
    let host = request
        .uri()
        .host()
        .ok_or(DialError::Network("missing host"))?;
    let port = request.uri().port_u16().unwrap_or_else(|| {
        if request.uri().scheme_str() == Some("wss") {
            443
        } else {
            80
        }
    });
    let deadline = Instant::now() + connect_timeout;
    // When pinned IPs are present (verified tailnet peer), connect directly to those IPs
    // instead of consulting DNS so DNS spoofing or rebinding cannot redirect the peer.
    let addresses: Vec<SocketAddr> = match pinned_ips {
        Some(ips) => ips.iter().map(|ip| SocketAddr::new(*ip, port)).collect(),
        None => resolve_with_timeout(host, port, connect_timeout)?,
    };
    let mut stream = None;
    let mut failure = "no usable address";
    for addr in addresses {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            failure = "TCP connect timed out";
            break;
        }
        // Divide attempts so an unreachable first address does not starve
        // the other addresses returned by DNS.
        match TcpStream::connect_timeout(&addr, left.min(Duration::from_secs(4))) {
            Ok(connected) => {
                if let Some(ips) = pinned_ips {
                    let Ok(peer) = connected.peer_addr() else {
                        failure = "peer address unavailable";
                        continue;
                    };
                    if !ips.contains(&peer.ip()) {
                        failure = "connected peer IP does not match pinned tailnet peer";
                        continue;
                    }
                }
                stream = Some(connected);
                break;
            }
            Err(error) => {
                failure = match error.kind() {
                    ErrorKind::TimedOut => "TCP connect timed out",
                    ErrorKind::ConnectionRefused => "TCP connection refused",
                    _ => "TCP connection failed",
                };
            }
        }
    }
    let stream = stream.ok_or(DialError::Network(failure))?;
    stream
        .set_read_timeout(Some(handshake_timeout))
        .and_then(|()| stream.set_write_timeout(Some(handshake_timeout)))
        .map_err(|_| DialError::Network("cannot set handshake timeouts"))?;
    // Per-operation timeouts alone don't bound a slowly trickling handshake.
    // Stop the underlying socket at a wall-clock deadline as well.
    let watchdog_stream = stream
        .try_clone()
        .map_err(|_| DialError::Network("cannot duplicate socket"))?;
    let (done, waiting) = mpsc::channel::<()>();
    let watchdog = thread::Builder::new()
        .name("ws-handshake-watchdog".into())
        .spawn(move || {
            if waiting
                .recv_timeout(handshake_timeout)
                .is_err_and(|e| e == mpsc::RecvTimeoutError::Timeout)
            {
                let _ = watchdog_stream.shutdown(Shutdown::Both);
                true
            } else {
                false
            }
        })
        .map_err(|_| DialError::Network("cannot start handshake watchdog"))?;
    let limits = WebSocketConfig {
        max_message_size: Some(max_frame_bytes),
        max_frame_size: Some(max_frame_bytes),
        ..WebSocketConfig::default()
    };
    let result = tungstenite::client_tls_with_config(request, stream, Some(limits), connector);
    let _ = done.send(());
    if watchdog.join().unwrap_or(true) {
        return Err(DialError::Network("handshake timed out"));
    }
    match result {
        Ok((socket, _)) => Ok(socket),
        Err(HandshakeError::Interrupted(_)) => Err(DialError::Network("handshake timed out")),
        Err(HandshakeError::Failure(Error::Io(error)))
            if matches!(error.kind(), ErrorKind::TimedOut | ErrorKind::WouldBlock) =>
        {
            Err(DialError::Network("handshake timed out"))
        }
        Err(HandshakeError::Failure(error)) => Err(DialError::Handshake(Box::new(error))),
    }
}

/// Drops the owner row when this dial ends for good, so a finished grant leaves no row
/// and no secret behind. A dial that a newer bind has superseded leaves the row to the newer one.
fn retire_owner(owner: Option<&OwnerDial>, binding: Option<&Binding>) {
    if let Some(o) = owner {
        o.table.retire(&o.id, binding);
    }
}

/// Whether this dial may attach now. An owner dial must still hold the newest live generation of its row, and a
/// missing binding fails closed. An observe dial has no row and always may.
fn attach_current(owner: Option<&OwnerDial>, binding: Option<&Binding>) -> bool {
    match owner {
        None => true,
        Some(o) => binding.is_some_and(|b| o.table.is_current(b, now_epoch_secs())),
    }
}

#[cfg(test)]
fn run_after_bind(owner: Option<&OwnerDial>) {
    if let Some(gate) = owner.and_then(|o| o.after_bind.clone()) {
        gate();
    }
}

/// How one attached socket ended.
pub(crate) enum SocketEnd {
    /// DELETE, or an owner row that stopped being current (revoke, expiry or a newer bind).
    Cancelled,
    /// A terminal close code (§9.2): end the grant with this reason.
    Stop(String),
    /// A retryable close (1000, 4006, 4011 liveness, …), a read or a send error.
    Redial,
}

/// Sets the flag when dropped: every exit from `serve_socket` cancels the calls
/// still running on that socket. The runtime has already failed them for the
/// caller, so nothing they return can be delivered, and a `bash` left running
/// would outlive the attach.
struct CancelOnDrop(Arc<AtomicBool>);

impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Release);
    }
}

/// Serve MCP on one attached socket until it ends.
///
/// The runtime pings every 20 s and closes an attach that stays silent for more
/// than three intervals (4011). So this loop never waits on a tool: each frame is
/// answered on its own thread, replies come back over a channel, and this loop,
/// the socket's only writer, sends them between reads. Reads keep going while a
/// tool runs, which answers the runtime's pings, and we also ping the runtime
/// every `tuning.keepalive`. A read blocks for `READ_POLL` while a call runs and
/// up to `IDLE_READ_POLL` (or the next keepalive) when none does, so an idle
/// attach wakes a few times a second rather than fifty.
///
/// `serve_socket` is the Switchboard entry point and has no owner binding to check. Grant dials call
/// `serve_socket_while` with the check that tells whether their owner row is still the current one.
pub(crate) fn serve_socket(
    socket: &mut WebSocket<MaybeTlsStream<TcpStream>>,
    profile: &str,
    cancelled: &AtomicBool,
    tuning: &DialTuning,
    close_disposition: fn(u16) -> Disposition,
    on_terminal: Option<fn()>,
    in_flight: Option<&Arc<AtomicUsize>>,
) -> SocketEnd {
    serve_socket_logged(
        socket,
        profile,
        cancelled,
        tuning,
        close_disposition,
        on_terminal,
        in_flight,
        "switchboard",
        &|| true,
    )
}

/// `serve_socket` for a dial that may stop being current: the socket is closed and served
/// no further as soon as `cancelled` is set or `current()` turns false, whether that shows up at the top of the
/// loop, before a reply is sent, or after a read that blocked past it.
#[cfg(test)]
#[allow(clippy::too_many_arguments)]
pub(crate) fn serve_socket_while(
    socket: &mut WebSocket<MaybeTlsStream<TcpStream>>,
    profile: &str,
    cancelled: &AtomicBool,
    tuning: &DialTuning,
    close_disposition: fn(u16) -> Disposition,
    on_terminal: Option<fn()>,
    in_flight: Option<&Arc<AtomicUsize>>,
    current: &dyn Fn() -> bool,
) -> SocketEnd {
    serve_socket_logged(
        socket,
        profile,
        cancelled,
        tuning,
        close_disposition,
        on_terminal,
        in_flight,
        "attach",
        current,
    )
}

#[allow(clippy::too_many_arguments)]
fn serve_socket_logged(
    socket: &mut WebSocket<MaybeTlsStream<TcpStream>>,
    profile: &str,
    cancelled: &AtomicBool,
    tuning: &DialTuning,
    close_disposition: fn(u16) -> Disposition,
    on_terminal: Option<fn()>,
    in_flight: Option<&Arc<AtomicUsize>>,
    log_prefix: &str,
    current: &dyn Fn() -> bool,
) -> SocketEnd {
    let (replies, outbox) = mpsc::channel::<String>();
    let calls_cancelled = Arc::new(AtomicBool::new(false));
    let _cancel_calls = CancelOnDrop(calls_cancelled.clone());
    let in_flight = in_flight.cloned().unwrap_or_default();
    let mut next_ping = tuning.keepalive.map(|every| Instant::now() + every);
    let mut read_timeout: Option<Duration> = None;
    let mut last_inbound = Instant::now();

    loop {
        if cancelled.load(Ordering::Acquire) || !current() {
            let _ = socket.close(None);
            let _ = socket.flush();
            drain_terminal_calls(on_terminal, &calls_cancelled, &in_flight, log_prefix);
            return SocketEnd::Cancelled;
        }
        if tuning
            .inbound_idle
            .is_some_and(|limit| last_inbound.elapsed() >= limit)
        {
            eprintln!("{log_prefix}: peer idle; redialing");
            return SocketEnd::Redial;
        }
        // Read before draining the outbox: a call sends its reply before it
        // stops counting, so a count of zero means its reply is already queued.
        let busy = in_flight.load(Ordering::Acquire) > 0;
        while let Ok(reply) = outbox.try_recv() {
            // A revoke that lands after the check at the top of this loop still stops the reply.
            if cancelled.load(Ordering::Acquire) || !current() {
                let _ = socket.close(None);
                let _ = socket.flush();
                drain_terminal_calls(on_terminal, &calls_cancelled, &in_flight, log_prefix);
                return SocketEnd::Cancelled;
            }
            if socket.send(Message::Text(reply)).is_err() {
                return SocketEnd::Redial;
            }
        }
        if let (Some(at), Some(every)) = (next_ping, tuning.keepalive) {
            if Instant::now() >= at {
                if socket.send(Message::Ping(Vec::new())).is_err() {
                    return SocketEnd::Redial;
                }
                next_ping = Some(Instant::now() + every);
            }
        }
        let wait = if busy {
            READ_POLL
        } else {
            next_ping
                .map(|at| at.saturating_duration_since(Instant::now()))
                .map_or(tuning.idle_read_poll, |left| {
                    left.min(tuning.idle_read_poll)
                })
                .max(Duration::from_millis(1))
        };
        let wait = tuning.inbound_idle.map_or(wait, |limit| {
            wait.min(limit.saturating_sub(last_inbound.elapsed()))
                .max(Duration::from_millis(1))
        });
        if read_timeout != Some(wait) {
            set_read_timeout(socket, wait);
            read_timeout = Some(wait);
        }
        let calls = Calls {
            profile,
            replies: &replies,
            cancel: &calls_cancelled,
            in_flight: &in_flight,
        };
        let message = socket.read();
        if message.is_ok() {
            last_inbound = Instant::now();
        }
        // The read may have blocked past a revoke, an expiry or a newer bind: a frame that arrives
        // now is dropped, not served.
        if matches!(message, Ok(Message::Text(_) | Message::Binary(_)))
            && (cancelled.load(Ordering::Acquire) || !current())
        {
            let _ = socket.close(None);
            let _ = socket.flush();
            drain_terminal_calls(on_terminal, &calls_cancelled, &in_flight, log_prefix);
            return SocketEnd::Cancelled;
        }
        match message {
            Ok(Message::Text(t)) => {
                if tuning
                    .max_calls
                    .is_some_and(|cap| in_flight.load(Ordering::Acquire) >= cap)
                {
                    if let Some(reply) = busy_reply(&t, "node busy") {
                        if socket.send(Message::Text(reply)).is_err() {
                            return SocketEnd::Redial;
                        }
                    }
                } else {
                    spawn_call(t, &calls);
                }
            }
            Ok(Message::Binary(_)) if tuning.max_calls.is_some() => {
                let _ = socket.close(Some(CloseFrame {
                    code: CloseCode::Unsupported,
                    reason: "expected text".into(),
                }));
                let _ = socket.flush();
                return SocketEnd::Redial;
            }
            Ok(Message::Binary(b)) => spawn_call(String::from_utf8_lossy(&b).into_owned(), &calls),
            Ok(Message::Ping(p)) => {
                let _ = socket.send(Message::Pong(p));
            }
            Ok(Message::Pong(_)) => {}
            Ok(Message::Close(frame)) => {
                let _ = socket.flush();
                let code = frame.as_ref().map(|f| u16::from(f.code)).unwrap_or(1000);
                return match close_disposition(code) {
                    Disposition::Stop(reason) => {
                        drain_terminal_calls(on_terminal, &calls_cancelled, &in_flight, log_prefix);
                        SocketEnd::Stop(reason)
                    }
                    Disposition::Redial => SocketEnd::Redial,
                };
            }
            Ok(Message::Frame(_)) => {}
            Err(tungstenite::Error::Io(ref error))
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::WouldBlock
                        | std::io::ErrorKind::TimedOut
                        // A tool's child can interrupt the socket read (SIGCHLD).
                        | std::io::ErrorKind::Interrupted
                ) => {}
            Err(_) => return SocketEnd::Redial,
        }
    }
}

/// A terminal switchboard close ends the daemon, not just this socket. Cancel
/// attached work, unblock managed browser calls, then allow running bash calls
/// to reap their children before the process exits. Grant sockets don't own
/// the daemon or its shared browser, so only their existing drop guard applies.
fn drain_terminal_calls(
    on_terminal: Option<impl FnOnce()>,
    cancel: &AtomicBool,
    in_flight: &AtomicUsize,
    log_prefix: &str,
) {
    let Some(stop_managed) = on_terminal else {
        return;
    };
    cancel.store(true, Ordering::Release);
    stop_managed();
    let deadline = Instant::now() + Duration::from_secs(2);
    while in_flight.load(Ordering::Acquire) > 0 && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(10));
    }
    if in_flight.load(Ordering::Acquire) > 0 {
        eprintln!("{log_prefix}: timed out waiting for tool calls to finish cancelling");
    }
}

/// What a call thread needs from its socket's loop.
struct Calls<'a> {
    profile: &'a str,
    replies: &'a Sender<String>,
    cancel: &'a Arc<AtomicBool>,
    in_flight: &'a Arc<AtomicUsize>,
}

/// Counts one call as running until dropped, also when the call panics or its
/// thread never starts.
struct InFlight(Arc<AtomicUsize>);

impl Drop for InFlight {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::Release);
    }
}

/// Answer one admitted frame on its own thread. Calls pipelined on one socket may finish out of
/// order; each reply carries its id. If the thread cannot start, a request gets
/// a JSON-RPC error at once instead of waiting out the runtime's timeout.
fn spawn_call(text: String, calls: &Calls) {
    spawn_call_on(text, calls, |call| {
        thread::Builder::new()
            .name("attach-call".into())
            .spawn(call)
            .map(drop)
    });
}

/// A call thread's body, handed to the thread starter.
type CallJob = Box<dyn FnOnce() + Send + 'static>;

/// `spawn_call` with the thread start passed in, so a test can make it fail.
/// `start` drops the job when it cannot run it, as `thread::Builder::spawn`
/// does.
fn spawn_call_on(text: String, calls: &Calls, start: impl FnOnce(CallJob) -> std::io::Result<()>) {
    let text: Arc<str> = text.into();
    let frame = text.clone();
    let profile = calls.profile.to_string();
    let replies = calls.replies.clone();
    let cancel = calls.cancel.clone();
    calls.in_flight.fetch_add(1, Ordering::AcqRel);
    let running = InFlight(calls.in_flight.clone());
    let spawned = start(Box::new(move || {
        let _running = running;
        if let Some(reply) = answer_attached(&text, &profile, &cancel) {
            // A cancelled call's socket is gone; its reply goes nowhere.
            if !cancel.load(Ordering::Acquire) {
                let _ = replies.send(reply);
            }
        }
    }));
    if let Err(e) = spawned {
        eprintln!("attach: could not start a call thread: {e}");
        if let Some(reply) = spawn_failed_reply(&frame) {
            let _ = calls.replies.send(reply);
        }
    }
}

/// The JSON-RPC reply for a frame whose call thread could not start, the same
/// as `answer` would give where `answer` needs no thread: the envelope error
/// for a frame that does not parse, `None` for a notification, and an internal
/// error carrying the id for a request.
fn spawn_failed_reply(text: &str) -> Option<String> {
    busy_reply(text, "node busy: could not start the call")
}

fn busy_reply(text: &str, reason: &str) -> Option<String> {
    let id = match parse_request(text) {
        Ok(req) => req.id?,
        Err((code, message)) => return Some(error_response(&Value::Null, code, &message)),
    };
    Some(error_response(&id, -32603, reason))
}

/// Bound how long one read on the attached socket blocks, on ws:// and wss://.
fn set_read_timeout(socket: &mut WebSocket<MaybeTlsStream<TcpStream>>, timeout: Duration) {
    let stream: &TcpStream = match socket.get_mut() {
        MaybeTlsStream::Plain(s) => s,
        MaybeTlsStream::Rustls(s) => &s.sock,
        _ => return,
    };
    let _ = stream.set_read_timeout(Some(timeout));
}

// Compute the next jittered redial wait (see `redial_delay`) and advance backoff.
// Returns `None` if the grant expires before the redial would land or on cancellation.
fn next_redial_wait(
    deadline_epoch_secs: u64,
    backoff: &mut u64,
    cap: u64,
    cancelled: &AtomicBool,
) -> Option<Duration> {
    let now = now_epoch_secs();
    if now >= deadline_epoch_secs || cancelled.load(Ordering::Acquire) {
        return None;
    }
    let wait = redial_delay(Duration::from_secs(*backoff), jitter_unit());
    *backoff = (*backoff * 2).min(cap);
    // The grant expires at a whole second, so compare in whole seconds.
    if wait >= Duration::from_secs(deadline_epoch_secs - now) {
        return None;
    }
    Some(wait)
}

fn sleep_wait(wait: Duration, deadline_epoch_secs: u64, cancelled: &AtomicBool) -> bool {
    let until = Instant::now() + wait;
    loop {
        if cancelled.load(Ordering::Acquire) {
            return false;
        }
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            break;
        }
        thread::sleep(left.min(Duration::from_millis(100)));
    }
    now_epoch_secs() < deadline_epoch_secs && !cancelled.load(Ordering::Acquire)
}

/// The redial wait for one backoff step: a point in [backoff / 2, backoff], so
/// clients that lost one runtime together do not redial in lockstep. `unit` is
/// in [0, 1].
fn redial_delay(backoff: Duration, unit: f64) -> Duration {
    backoff.mul_f64(0.5 + 0.5 * unit.clamp(0.0, 1.0))
}

/// A uniform draw in [0, 1]. Each `RandomState` is seeded at random, so this
/// needs no RNG crate.
fn jitter_unit() -> f64 {
    RandomState::new().build_hasher().finish() as f64 / u64::MAX as f64
}

fn canonicalize_ws_authority(authority: &str) -> String {
    if let Some(rest) = authority.strip_prefix('[') {
        if let Some((host, after)) = rest.split_once(']') {
            return format!("[{}]{}", host.to_ascii_lowercase(), after);
        }
    }
    match authority.rsplit_once(':') {
        Some((host, port)) => format!("{}:{port}", host.trim_end_matches('.').to_ascii_lowercase()),
        None => authority.trim_end_matches('.').to_ascii_lowercase(),
    }
}

pub(crate) fn build_ws_request(url: &str, secret: &str) -> Result<Request<()>, String> {
    use tungstenite::handshake::client::generate_key;

    // Canonicalize scheme (wss/ws) and DNS host (lowercase, no trailing dot) so any URL
    // accepted by owner verification (`WSS://HOST.TS.NET.`) dials cleanly and passes TLS SNI.
    let (scheme, rest) = url
        .split_once("://")
        .ok_or_else(|| "attach url missing ws scheme".to_string())?;
    let scheme = if scheme.eq_ignore_ascii_case("wss") {
        "wss"
    } else if scheme.eq_ignore_ascii_case("ws") {
        "ws"
    } else {
        return Err("attach url missing ws scheme".to_string());
    };
    let (raw_authority, path_and_query) = match rest.find('/') {
        Some(idx) => (&rest[..idx], &rest[idx..]),
        None => (rest, ""),
    };
    let authority = canonicalize_ws_authority(raw_authority);
    let canonical_url = format!("{scheme}://{authority}{path_and_query}");

    Request::builder()
        .method("GET")
        .uri(&canonical_url)
        .header("Host", &authority)
        .header("Connection", "Upgrade")
        .header("Upgrade", "websocket")
        .header("Sec-WebSocket-Version", "13")
        .header("Sec-WebSocket-Key", generate_key())
        .header("Authorization", format!("Bearer {secret}"))
        .body(())
        .map_err(|e| format!("failed to build request: {e}"))
}

// Extract an HTTP status code from a tungstenite handshake error, if present.
pub(crate) fn handshake_status(err: &tungstenite::Error) -> Option<u16> {
    match err {
        tungstenite::Error::Http(resp) => Some(resp.status().as_u16()),
        _ => None,
    }
}

#[cfg(test)]
#[path = "client_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "mint_tests.rs"]
mod mint_tests;

#[cfg(test)]
#[path = "liveness_tests.rs"]
mod liveness_tests;

#[cfg(test)]
#[path = "client_race_tests.rs"]
mod client_race_tests;

#[cfg(test)]
#[path = "redial_tests.rs"]
mod redial_tests;

#[cfg(test)]
#[path = "owner_dial_tests.rs"]
mod owner_dial_tests;

#[cfg(test)]
mod switchboard_cap_tests {
    use super::*;
    use std::sync::{Condvar, Mutex};

    #[test]
    fn spawn_call_on_tracks_in_flight_inc_dec_and_recovers_after_release() {
        let (tx, _rx) = mpsc::channel();
        let cancel = Arc::new(AtomicBool::new(false));
        let in_flight = Arc::new(AtomicUsize::new(0));
        let calls = Calls {
            profile: "observe",
            replies: &tx,
            cancel: &cancel,
            in_flight: &in_flight,
        };
        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let mut handles = Vec::new();
        for i in 0..16 {
            let g = Arc::clone(&gate);
            let req = format!(
                r#"{{"jsonrpc":"2.0","id":{i},"method":"tools/call","params":{{"name":"sys_info","arguments":{{}}}}}}"#
            );
            let mut spawned = None;
            spawn_call_on(req, &calls, |job| {
                spawned = Some(thread::spawn(move || {
                    let (lock, cv) = &*g;
                    let mut go = lock.lock().unwrap();
                    while !*go {
                        go = cv.wait(go).unwrap();
                    }
                    drop(job);
                }));
                Ok(())
            });
            handles.push(spawned.unwrap());
        }
        assert_eq!(in_flight.load(Ordering::Acquire), 16);
        assert!(busy_reply(
            r#"{"jsonrpc":"2.0","id":17,"method":"tools/call"}"#,
            "node busy"
        )
        .is_some());

        {
            let (lock, cv) = &*gate;
            *lock.lock().unwrap() = true;
            cv.notify_all();
        }
        for h in handles {
            h.join().unwrap();
        }
        assert_eq!(in_flight.load(Ordering::Acquire), 0);

        // After all 16 calls finish, a subsequent call increments and decrements cleanly.
        let mut h_after = None;
        spawn_call_on(
            r#"{"jsonrpc":"2.0","id":18,"method":"tools/call","params":{"name":"sys_info","arguments":{}}}"#.into(),
            &calls,
            |job| {
                h_after = Some(thread::spawn(move || drop(job)));
                Ok(())
            },
        );
        h_after.unwrap().join().unwrap();
        assert_eq!(in_flight.load(Ordering::Acquire), 0);
    }
}

// ---------------------------------------------------------------------------
