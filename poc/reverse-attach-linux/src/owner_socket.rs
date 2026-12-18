//! The owner-only route.
//!
//! The daemon serves `POST /owner/grant` on a local Unix socket, `$XDG_STATE_HOME/oab-computer/owner.sock`
//! (else `~/.local/state/oab-computer/owner.sock`). The directory is created with mode 0700 when it does not
//! exist (an existing directory keeps its mode) and the socket is chmod 0600 after it is bound. The route is on this socket only, never on the TCP listener, so `/attach` cannot reach it.
//! The node CLI (`owner_cli.rs`) is the intended caller, but the socket accepts any caller running as the
//! same uid; it does not check that a person is present.
//!
//! The `secret` in the body is an attach secret already minted at the pod; it becomes the grant's bearer and
//! is not checked here, so a value the runtime never issued fails at the upgrade. Nothing is stored: there is no verifier and no
//! KDF, and the owner row lives in the in-memory `OwnerTable` only.

use std::fs;
use std::io::{self, Read, Write};
use std::os::unix::fs::{DirBuilderExt, FileTypeExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use serde_json::{json, Value};

use crate::attach::owner_auth::{
    self, PairingCodeTable, DEFAULT_PAIRING_CODE_TTL_SECS, OWNER_GRANT_MAX_SECONDS,
};
use crate::attach::owner_table::{OwnerRow, OwnerTable};
use crate::attach::Registry;
use crate::attach::{new_grant_id, now_epoch_secs, valid_session};
use crate::auth::SessionTokenStore;
use crate::owner_passphrase;

/// The owner grant creation route on the owner socket.
pub(crate) const ROUTE: &str = "/owner/grant";

/// The one-time owner pairing code creation route on the owner socket (#429).
pub(crate) const PAIRING_CODE_ROUTE: &str = "/owner/pairing-code";

/// Lifetime when the request names none. Same default as `/attach`.
pub(crate) const DEFAULT_TTL_SECS: u64 = 3600;

/// Recorded as the principal in the audit line. The socket has no request header to claim a principal from.
const LOCAL_PRINCIPAL: &str = "local owner socket";

const MAX_HEAD: usize = 8 * 1024;
const MAX_BODY: usize = 8 * 1024;

/// `$XDG_STATE_HOME/oab-computer/owner.sock`, else `~/.local/state/oab-computer/owner.sock`. The same
/// base as the audit and grants files. `None` when neither variable gives a base.
pub(crate) fn socket_path() -> Option<PathBuf> {
    let base = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/state")))?;
    Some(base.join("oab-computer/owner.sock"))
}

/// Bind the owner socket at `path` and serve it on a background thread. A live socket there belongs to
/// another daemon and is refused. A stale socket file from a dead daemon is removed first. A path that is
/// not a socket is refused and left alone.
#[cfg(test)]
pub(crate) fn serve_at(path: &Path, table: Arc<OwnerTable>) -> io::Result<()> {
    serve_at_dialing(
        path,
        table,
        Arc::new(PairingCodeTable::default()),
        None,
        Arc::new(SessionTokenStore::default()),
    )
}

#[cfg(test)]
pub(crate) fn serve_at_with_pairing(
    path: &Path,
    table: Arc<OwnerTable>,
    pairing_codes: Arc<PairingCodeTable>,
) -> io::Result<()> {
    serve_at_dialing(
        path,
        table,
        pairing_codes,
        None,
        Arc::new(SessionTokenStore::default()),
    )
}

/// `serve_at`, and with a registry every created owner row is also registered and dialled through the
/// same table, so it is listed by `GET /attach` and revocable by `DELETE /attach/{id}`.
pub(crate) fn serve_at_dialing(
    path: &Path,
    table: Arc<OwnerTable>,
    pairing_codes: Arc<PairingCodeTable>,
    registry: Option<Registry>,
    session_store: Arc<SessionTokenStore>,
) -> io::Result<()> {
    if let Some(dir) = path.parent() {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)?;
    }
    if let Ok(meta) = fs::symlink_metadata(path) {
        if !meta.file_type().is_socket() {
            return Err(io::Error::new(
                io::ErrorKind::AlreadyExists,
                "the owner socket path holds something that is not a socket",
            ));
        }
        if UnixStream::connect(path).is_ok() {
            return Err(io::Error::new(
                io::ErrorKind::AddrInUse,
                "another daemon is serving the owner socket",
            ));
        }
        fs::remove_file(path)?;
    }
    let verifier = owner_passphrase::verifier_path(path).ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "the owner socket path has no directory",
        )
    })?;
    let listener = UnixListener::bind(path)?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
    thread::spawn(move || {
        for conn in listener.incoming().flatten() {
            let table = table.clone();
            let pairing_codes = pairing_codes.clone();
            let registry = registry.clone();
            let session_store = session_store.clone();
            let verifier = verifier.clone();
            thread::spawn(move || {
                let _ = handle(
                    conn,
                    &table,
                    &pairing_codes,
                    registry.as_ref(),
                    &session_store,
                    &verifier,
                );
            });
        }
    });
    Ok(())
}

/// Whether a peer may use the owner socket: its uid must equal the daemon's. An unknown peer uid
/// (`None`, credentials unreadable) is refused. Same-uid code still passes: this is not a presence check.
pub(crate) fn peer_uid_allowed(peer_uid: Option<u32>, daemon_uid: u32) -> bool {
    peer_uid == Some(daemon_uid)
}

fn verify_socket_passphrase(verifier: &Path, body: &[u8]) -> Result<(), &'static str> {
    let typed = serde_json::from_slice::<Value>(body)
        .ok()
        .and_then(|v| v["passphrase"].as_str().map(str::to_string))
        .unwrap_or_default();
    owner_passphrase::verify(verifier, &typed)
}

fn handle(
    mut conn: UnixStream,
    table: &Arc<OwnerTable>,
    pairing_codes: &Arc<PairingCodeTable>,
    registry: Option<&Registry>,
    session_store: &Arc<SessionTokenStore>,
    verifier: &Path,
) -> io::Result<()> {
    conn.set_read_timeout(Some(Duration::from_secs(10)))?;
    // Peer-credential check: the kernel reports the connecting process's uid.
    // Only the daemon's own uid is served. A peer whose credentials cannot be read is refused too.
    let daemon_uid = rustix::process::geteuid().as_raw();
    let peer_uid = rustix::net::sockopt::socket_peercred(&conn)
        .ok()
        .map(|cred| cred.uid.as_raw());
    if !peer_uid_allowed(peer_uid, daemon_uid) {
        let body = json!({ "error": "peer uid is not the daemon uid" }).to_string();
        return write_response(&mut conn, 403, "Forbidden", &body);
    }
    let (status, reason, body) = match read_request(&mut conn) {
        Ok((method, path, body)) if method == "POST" && path == ROUTE => {
            // The second factor comes before anything else: a missing, unreadable or wrong passphrase creates no grant.
            if let Err(reason) = verify_socket_passphrase(verifier, &body) {
                let body = json!({ "error": reason }).to_string();
                return write_response(&mut conn, 403, "Forbidden", &body);
            }
            let now = now_epoch_secs();
            let (status, reason, answer) = create_grant(table, &body, now);
            if let (201, Some(registry)) = (status, registry) {
                if let Err(e) =
                    crate::http::start_owner_dial(registry, table, session_store, &answer, now)
                {
                    let body = json!({ "error": format!("owner grant not started: {e}") });
                    return write_response(
                        &mut conn,
                        500,
                        "Internal Server Error",
                        &body.to_string(),
                    );
                }
            }
            (status, reason, answer.to_string())
        }
        Ok((method, path, body)) if method == "POST" && path == PAIRING_CODE_ROUTE => {
            if let Err(reason) = verify_socket_passphrase(verifier, &body) {
                let body = json!({ "error": reason }).to_string();
                return write_response(&mut conn, 403, "Forbidden", &body);
            }
            let now = now_epoch_secs();
            let (status, reason, answer) = create_pairing_code(pairing_codes, &body, now);
            (status, reason, answer.to_string())
        }
        Ok(_) => (
            404,
            "Not Found",
            json!({ "error": "not found" }).to_string(),
        ),
        Err(e) => (400, "Bad Request", json!({ "error": e }).to_string()),
    };
    write_response(&mut conn, status, reason, &body)
}

/// Create a memory-only, single-use pairing code after passphrase verification (#429).
pub(crate) fn create_pairing_code(
    pairing_codes: &PairingCodeTable,
    body: &[u8],
    now: u64,
) -> (u16, &'static str, Value) {
    let refuse = |message: String| (400, "Bad Request", json!({ "error": message }));
    let parsed: Value = match serde_json::from_slice(body) {
        Ok(v) => v,
        Err(e) => return refuse(format!("invalid JSON: {e}")),
    };
    let ttl_secs = match parsed.get("ttl_secs") {
        None | Some(Value::Null) => DEFAULT_TTL_SECS,
        Some(v) => match v.as_u64() {
            Some(n) => n,
            None => return refuse("ttl_secs must be a positive whole number".into()),
        },
    };
    let code_ttl_secs = match parsed.get("code_ttl_secs") {
        None | Some(Value::Null) => DEFAULT_PAIRING_CODE_TTL_SECS,
        Some(v) => match v.as_u64() {
            Some(n) => n,
            None => return refuse("code_ttl_secs must be a positive whole number".into()),
        },
    };
    let session = match parsed.get("session") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.as_str()),
        Some(_) => return refuse("session must be a string".into()),
    };
    match pairing_codes.create(ttl_secs, session, code_ttl_secs, now) {
        Ok(entry) => {
            let mut answer = json!({
                "pairing_code": entry.code,
                "ttl_secs": entry.ttl_secs,
                "expires_in_secs": code_ttl_secs,
            });
            if let Some(s) = entry.session_hint {
                answer["session"] = Value::String(s);
            }
            (201, "Created", answer)
        }
        Err(e) => refuse(e),
    }
}

/// The owner grant the route creates. Pure apart from the table insert, tailnet peer verification,
/// and the audit line, so the checks can be exercised without a socket. Refusals are checked in the
/// same order the CLI reports them.
pub(crate) fn create_grant(
    table: &OwnerTable,
    body: &[u8],
    now: u64,
) -> (u16, &'static str, Value) {
    create_grant_with_status(table, body, now, owner_auth::default_tailscale_status)
}

pub(crate) fn create_grant_with_status<F>(
    table: &OwnerTable,
    body: &[u8],
    now: u64,
    status_json: F,
) -> (u16, &'static str, Value)
where
    F: FnOnce() -> Option<String>,
{
    let refuse = |message: String| (400, "Bad Request", json!({ "error": message }));
    let parsed: Value = match serde_json::from_slice(body) {
        Ok(v) => v,
        Err(e) => return refuse(format!("invalid JSON: {e}")),
    };
    let text = |key: &str| parsed.get(key).and_then(Value::as_str).unwrap_or("");
    let (runtime, session, secret) = (text("runtime"), text("session"), text("secret"));
    let ttl_secs = parsed
        .get("ttl_secs")
        .and_then(Value::as_u64)
        .unwrap_or(DEFAULT_TTL_SECS);

    if secret.is_empty() {
        return refuse("attach secret must not be empty".into());
    }
    if !valid_session(session) {
        return refuse("session must match ^[a-z0-9-]{1,32}$".into());
    }
    if !owner_auth::owner_ttl_allowed(ttl_secs) {
        return refuse(format!("ttl_secs must be in 1..={OWNER_GRANT_MAX_SECONDS}"));
    }
    // Verify tailnet peer and pin CGNAT IPs once at grant creation; redials reuse `target`
    // and rely on `*.ts.net` TLS SNI/certificate verification if the peer IP is later reassigned.
    let Some(target) = owner_auth::verify_owner_runtime_with(runtime, status_json) else {
        return refuse(owner_auth::RUNTIME_REFUSED.into());
    };

    let id = new_grant_id();
    let row = OwnerRow {
        id: id.clone(),
        session: session.to_string(),
        secret: secret.to_string(),
        expires_at_epoch_secs: now.saturating_add(ttl_secs),
        target,
    };
    if !table.insert(row) {
        return (
            500,
            "Internal Server Error",
            json!({ "error": "grant id already in use" }),
        );
    }
    owner_auth::notify("created", &id, session, runtime, LOCAL_PRINCIPAL);
    (
        201,
        "Created",
        json!({
            "id": id,
            "profile": "owner",
            "session": session,
            "runtime": runtime,
            "computer_id": crate::attach::computer_id::current(),
            "expires_in_secs": ttl_secs,
        }),
    )
}

/// One HTTP/1.1 request: method, path and the body, read to `Content-Length`. Chunked bodies are not
/// accepted. The head and the body are both capped.
fn read_request<R: Read>(reader: &mut R) -> Result<(String, String, Vec<u8>), String> {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 1024];
    let head_end = loop {
        if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break i;
        }
        if buf.len() > MAX_HEAD {
            return Err("request head too large".into());
        }
        let n = reader.read(&mut chunk).map_err(|e| format!("read: {e}"))?;
        if n == 0 {
            return Err("connection closed before the request head ended".into());
        }
        buf.extend_from_slice(&chunk[..n]);
    };
    let head = std::str::from_utf8(&buf[..head_end]).map_err(|_| "request head is not UTF-8")?;
    let mut lines = head.split("\r\n");
    let mut request_line = lines.next().unwrap_or("").split(' ');
    let method = request_line.next().unwrap_or("").to_string();
    let path = request_line.next().unwrap_or("").to_string();
    let mut length = 0usize;
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            if name.trim().eq_ignore_ascii_case("content-length") {
                length = value
                    .trim()
                    .parse()
                    .map_err(|_| "Content-Length is not a number")?;
            }
        }
    }
    if length > MAX_BODY {
        return Err("request body too large".into());
    }
    let mut body = buf[head_end + 4..].to_vec();
    while body.len() < length {
        let n = reader.read(&mut chunk).map_err(|e| format!("read: {e}"))?;
        if n == 0 {
            return Err("connection closed before the body ended".into());
        }
        body.extend_from_slice(&chunk[..n]);
    }
    body.truncate(length);
    Ok((method, path, body))
}

fn write_response(conn: &mut UnixStream, status: u16, reason: &str, body: &str) -> io::Result<()> {
    let head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    conn.write_all(head.as_bytes())?;
    conn.write_all(body.as_bytes())
}

#[cfg(test)]
mod peer_tests {
    use super::*;

    #[test]
    fn peer_uid_allowed_accepts_only_the_daemon_uid() {
        assert!(peer_uid_allowed(Some(1000), 1000));
        assert!(!peer_uid_allowed(Some(1001), 1000));
        assert!(!peer_uid_allowed(Some(0), 1000));
        assert!(!peer_uid_allowed(None, 1000));
    }

    #[test]
    fn owner_socket_serves_a_same_uid_peer_and_reads_its_credentials() {
        let dir = std::env::temp_dir().join(format!("oab-owner-peer-{}", std::process::id()));
        let path = dir.join("owner.sock");
        let table = Arc::new(OwnerTable::default());
        let pass = owner_passphrase::init(&dir.join("owner.passphrase")).unwrap();
        serve_at(&path, table.clone()).unwrap();
        let mut conn = UnixStream::connect(&path).unwrap();
        // The kernel's view of our own end of the connection is our uid.
        let cred = rustix::net::sockopt::socket_peercred(&conn).unwrap();
        assert_eq!(cred.uid, rustix::process::geteuid());
        let body = json!({"runtime":"wss://127.0.0.1:8090","session":"s1","secret":"fake-attach","ttl_secs":60,"passphrase":pass}).to_string();
        let body = body.as_bytes();
        let req = format!(
            "POST {ROUTE} HTTP/1.1\r\nContent-Length: {}\r\n\r\n",
            body.len()
        );
        conn.write_all(req.as_bytes()).unwrap();
        conn.write_all(body).unwrap();
        let mut answer = String::new();
        conn.read_to_string(&mut answer).unwrap();
        assert!(answer.starts_with("HTTP/1.1 201"), "got: {answer}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn create_grant_saturates_the_expiry_when_the_clock_reads_u64_max() {
        // `now_epoch_secs` returns u64::MAX for a pre-epoch clock; `now + ttl` must not overflow.
        let table = OwnerTable::default();
        let body = br#"{"runtime":"wss://127.0.0.1:8090","session":"s1","secret":"fake-pass","ttl_secs":60}"#;
        let (status, _, answer) = create_grant(&table, body, u64::MAX);
        assert_eq!(status, 201, "got: {answer}");
        let id = answer["id"].as_str().unwrap();
        let row = table.lookup(id, u64::MAX - 1).unwrap();
        assert_eq!(row.expires_at_epoch_secs, u64::MAX);
        // At u64::MAX itself the row reads as expired, which is the fail-closed outcome.
        assert!(table.lookup(id, u64::MAX).is_none());
    }

    #[test]
    fn create_grant_accepts_verified_tailnet_peer_and_pins_ip_in_owner_row() {
        let table = OwnerTable::default();
        let body = br#"{"runtime":"wss://peer.tail1234.ts.net","session":"mac","secret":"fake-pass","ttl_secs":3600}"#;
        let fake_status = r#"{
            "Self": {"DNSName": "local.tail1234.ts.net.", "TailscaleIPs": ["100.64.0.1"]},
            "Peer": {
                "k1": {"DNSName": "peer.tail1234.ts.net.", "TailscaleIPs": ["100.64.0.2", "fd7a:115c:a1e0::1"]}
            }
        }"#;
        let (status, _, answer) =
            create_grant_with_status(&table, body, 1000, || Some(fake_status.to_string()));
        assert_eq!(status, 201, "got: {answer}");
        let id = answer["id"].as_str().unwrap();
        let row = table.lookup(id, 1000).unwrap();
        assert_eq!(
            row.target,
            owner_auth::OwnerRuntimeTarget::VerifiedTailnetPeer {
                pinned_ips: vec![std::net::IpAddr::V4(std::net::Ipv4Addr::new(100, 64, 0, 2))]
            }
        );
    }

    #[test]
    fn create_grant_rejects_unverified_ts_net_with_runtime_refused() {
        let table = OwnerTable::default();
        let body = br#"{"runtime":"wss://evil.tail1234.ts.net","session":"mac","secret":"fake-pass","ttl_secs":3600}"#;
        let fake_status = r#"{"Self": {"DNSName": "local.tail1234.ts.net.", "TailscaleIPs": ["100.64.0.1"]}, "Peer": {}}"#;
        let (status, _, answer) =
            create_grant_with_status(&table, body, 1000, || Some(fake_status.to_string()));
        assert_eq!(status, 400, "got: {answer}");
        assert_eq!(answer["error"], owner_auth::RUNTIME_REFUSED);
        assert!(table.sweep(u64::MAX).is_empty());
    }

    #[test]
    fn create_grant_rejects_bad_session_and_ttl_before_consulting_tailscale_status() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        let table = OwnerTable::default();
        for body in [
            br#"{"runtime":"wss://peer.tail1234.ts.net","session":"BAD!!","secret":"fake-pass","ttl_secs":3600}"#.as_slice(),
            br#"{"runtime":"wss://peer.tail1234.ts.net","session":"mac","secret":"fake-pass","ttl_secs":0}"#.as_slice(),
        ] {
            let calls = AtomicUsize::new(0);
            let (status, _, _) = create_grant_with_status(&table, body, 1000, || {
                calls.fetch_add(1, Ordering::SeqCst);
                None
            });
            assert_eq!(status, 400);
            assert_eq!(
                calls.load(Ordering::SeqCst),
                0,
                "pure validation must reject before running tailscale status"
            );
        }
    }

    #[test]
    fn pairing_code_socket_requires_passphrase_and_creates_memory_only_code() {
        let dir = std::env::temp_dir().join(format!("oab-pairing-sock-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let sock = dir.join("oab-computer/owner.sock");
        fs::create_dir_all(sock.parent().unwrap()).unwrap();
        let pass = owner_passphrase::init(&dir.join("oab-computer/owner.passphrase")).unwrap();
        let table = Arc::new(OwnerTable::default());
        let pairing = Arc::new(PairingCodeTable::default());
        serve_at_with_pairing(&sock, table, pairing.clone()).unwrap();

        let post = |body: Value| -> (u16, Value) {
            let mut conn = UnixStream::connect(&sock).unwrap();
            let raw = body.to_string();
            let req = format!(
                "POST {PAIRING_CODE_ROUTE} HTTP/1.1\r\nContent-Length: {}\r\n\r\n{raw}",
                raw.len()
            );
            conn.write_all(req.as_bytes()).unwrap();
            let mut answer = String::new();
            conn.read_to_string(&mut answer).unwrap();
            let status: u16 = answer
                .split_whitespace()
                .nth(1)
                .and_then(|s| s.parse().ok())
                .unwrap_or(0);
            let (_, b) = answer.split_once("\r\n\r\n").unwrap();
            (status, serde_json::from_str(b).unwrap())
        };

        // Wrong passphrase is refused with 403 and creates no code.
        let (status, v) = post(json!({"ttl_secs": 3600, "session": "s1", "passphrase": "wrong"}));
        assert_eq!(status, 403, "{v}");

        // Valid passphrase creates an oabp_... code with default 600s expiry and session hint.
        let (status, v) = post(json!({"ttl_secs": 3600, "session": "s1", "passphrase": pass}));
        assert_eq!(status, 201, "{v}");
        let code = v["pairing_code"].as_str().unwrap();
        assert!(code.starts_with("oabp_"), "got {code}");
        assert_eq!(v["expires_in_secs"], DEFAULT_PAIRING_CODE_TTL_SECS);
        assert_eq!(v["ttl_secs"], 3600);
        assert_eq!(v["session"], "s1");

        // Redeemable in the shared PairingCodeTable for matching session, rejected for wrong session.
        let now = now_epoch_secs();
        assert!(matches!(
            pairing.begin_redeem(code, "other", now),
            Err(owner_auth::RedeemError::SessionMismatch)
        ));
        let guard = pairing.begin_redeem(code, "s1", now).unwrap();
        guard.consume();
        let _ = fs::remove_dir_all(&dir);
    }
}
