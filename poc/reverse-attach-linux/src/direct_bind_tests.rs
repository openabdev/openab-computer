//! Direct-bind over real TLS on loopback (openab-computer#257). The accept loop runs on
//! `127.0.0.1:0` (the tailnet address is not needed), a self-signed certificate for 127.0.0.1 is
//! the only trusted root, and the WhoIs runner is a fake. Nothing here reads the host's tailscale
//! state or certificate directory.

use std::io::BufRead;
use std::net::{IpAddr, Ipv4Addr, TcpListener};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, RwLock};
use std::thread;
use std::time::Duration;

use rcgen::{CertificateParams, KeyPair, SanType};
use rustls::pki_types::{PrivateKeyDer, PrivatePkcs8KeyDer};
use rustls::ServerConfig;
use serde_json::Value;

use crate::attach::Registry;
use crate::auth::AuthPolicy;
use crate::direct_bind::{CliFn, Holder, WhoIs};
use crate::http::{accept_direct, McpSessions};

const TOKEN: &str = "test-token-direct-bind";
const WHOIS: &str =
    r#"{"Node":{"Name":"box.example.ts.net."},"UserProfile":{"LoginName":"User@Example.com"}}"#;
const INITIALIZE: &str =
    r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#;

struct Server {
    addr: std::net::SocketAddr,
    cert_der: Vec<u8>,
    audit: PathBuf,
}

/// Starts the accept loop with `policy` on 127.0.0.1:0 and a fake WhoIs runner.
fn start(policy: AuthPolicy, name: &str) -> Server {
    let fake: Arc<CliFn> = Arc::new(|args: &[&str], _: Duration| -> Result<String, String> {
        assert_eq!(args[0], "whois");
        Ok(WHOIS.to_string())
    });
    start_with(policy, name, fake, false)
}

fn start_with(policy: AuthPolicy, name: &str, fake: Arc<CliFn>, enforce: bool) -> Server {
    crate::install_crypto_provider();
    let mut params = CertificateParams::new(Vec::<String>::new()).unwrap();
    params.subject_alt_names = vec![SanType::IpAddress(IpAddr::V4(Ipv4Addr::LOCALHOST))];
    let key = KeyPair::generate().unwrap();
    let cert = params.self_signed(&key).unwrap();
    let cert_der = cert.der().to_vec();
    let key_der = PrivateKeyDer::from(PrivatePkcs8KeyDer::from(key.serialize_der()));
    let config = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(vec![cert.der().clone()], key_der)
        .unwrap();
    let holder: Holder = Arc::new(RwLock::new(Some(Arc::new(config))));

    let audit =
        std::env::temp_dir().join(format!("direct-bind-{name}-{}.jsonl", std::process::id()));
    let _ = std::fs::remove_file(&audit);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let registry: Registry = Arc::new(Mutex::new(Default::default()));
    let policy = Arc::new(policy);
    let sessions = Arc::new(McpSessions::default());
    let whois = Arc::new(WhoIs::new(fake));
    let audit_path = Some(audit.clone());
    thread::spawn(move || {
        crate::http::accept_direct_with_enforce(
            listener, holder, registry, policy, sessions, whois, audit_path, enforce,
        );
    });
    Server {
        addr,
        cert_der,
        audit,
    }
}

/// One request over TLS with an optional bearer. Returns (status, body).
fn request(
    s: &Server,
    method: &str,
    path: &str,
    bearer: Option<&str>,
    body: &str,
) -> (u16, String) {
    let mut headers: Vec<(&str, String)> = Vec::new();
    if let Some(t) = bearer {
        headers.push(("Authorization", format!("Bearer {t}")));
    }
    request_headers(s, method, path, &headers, body)
}

/// One request over TLS with the given headers. Returns (status, body).
fn request_headers(
    s: &Server,
    method: &str,
    path: &str,
    headers: &[(&str, String)],
    body: &str,
) -> (u16, String) {
    let tls = ureq::tls::TlsConfig::builder()
        .root_certs(ureq::tls::RootCerts::from([
            ureq::tls::Certificate::from_der(&s.cert_der).to_owned(),
        ]))
        .build();
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .proxy(None)
        .https_only(true)
        .http_status_as_error(false)
        .tls_config(tls)
        .timeout_global(Some(Duration::from_secs(20)))
        .build()
        .into();
    let url = format!("https://127.0.0.1:{}{}", s.addr.port(), path);
    let mut resp = if method == "GET" {
        let mut req = agent.get(&url);
        for (k, v) in headers {
            req = req.header(*k, v.as_str());
        }
        req.call().expect("TLS request")
    } else {
        let mut req = agent.post(&url).header("Content-Type", "application/json");
        for (k, v) in headers {
            req = req.header(*k, v.as_str());
        }
        req.send(body).expect("TLS request")
    };
    let status = resp.status().as_u16();
    let text = resp.body_mut().read_to_string().unwrap_or_default();
    (status, text)
}

/// The `direct_bind_whois` records in the audit file. The audit runs off the response path, so this
/// waits up to five seconds for `expected` records before it reads the file.
fn audit_records(path: &PathBuf, expected: usize) -> Vec<Value> {
    let read = || -> Vec<Value> {
        let Ok(f) = std::fs::File::open(path) else {
            return vec![];
        };
        std::io::BufReader::new(f)
            .lines()
            .map_while(Result::ok)
            .map(|l| serde_json::from_str(&l).unwrap())
            .filter(|v: &Value| v["event"] == "direct_bind_whois")
            .collect()
    };
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    loop {
        let recs = read();
        if recs.len() >= expected || std::time::Instant::now() >= deadline {
            return recs;
        }
        thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn direct_tls_serves_health_mcp_and_audits_whois() {
    let s = start(
        AuthPolicy::new(Some(TOKEN.to_string()), vec![], false).unwrap(),
        "bearer",
    );

    let (status, body) = request(&s, "GET", "/healthz", None, "");
    assert_eq!(status, 200, "healthz over TLS");
    assert_eq!(body, "ok");
    println!("ok healthz over TLS: 200");

    let (status, body) = request(&s, "POST", "/mcp", Some(TOKEN), INITIALIZE);
    assert_eq!(status, 200, "mcp initialize: {body}");
    let v: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(v["result"]["protocolVersion"], "2025-06-18");
    println!("ok POST /mcp initialize with bearer over TLS: 200");

    let (status, body) = request(&s, "POST", "/mcp", None, INITIALIZE);
    assert_eq!(status, 401, "no bearer must be refused: {body}");
    println!("ok POST /mcp without bearer over TLS: 401");

    // Audit: one record per non-health request (initialize and the refused one), both with the
    // WhoIs identity, and the decision the existing policy gave to each.
    let recs = audit_records(&s.audit, 2);
    assert_eq!(recs.len(), 2, "{recs:?}");
    assert_eq!(recs[0]["node"], "box");
    assert_eq!(recs[0]["user"], "user@example.com");
    assert!(recs[0]["tags"].as_array().unwrap().is_empty());
    assert_eq!(recs[0]["would"], "allow");
    assert_eq!(recs[0]["reason"], "identity-not-required");
    assert_eq!(recs[0]["served"], "allow");
    assert_eq!(recs[0]["enforced"], false);
    assert_eq!(recs[1]["served"], "deny");
    assert_eq!(recs[1]["would"], "allow");
    println!(
        "ok audit: 2 direct_bind_whois records (node=box user=user@example.com, enforced=false)"
    );
    let _ = std::fs::remove_file(&s.audit);
}

#[test]
fn an_allow_list_refuses_direct_callers_until_enforcement_exists() {
    // The listener drops any Tailscale-User-Login the caller sends (see the forged-header test), so
    // the existing AuthPolicy sees no login and refuses a bearer-authorized caller when a login
    // allow list is set. The audit shows the login WhoIs resolved and the decision the allow list
    // would give; nothing changes the response.
    let s = start(
        AuthPolicy::new(
            Some(TOKEN.to_string()),
            vec!["user@example.com".into()],
            false,
        )
        .unwrap(),
        "allow-list",
    );
    let (status, body) = request(&s, "POST", "/mcp", Some(TOKEN), INITIALIZE);
    assert_eq!(status, 401, "{body}");
    let recs = audit_records(&s.audit, 1);
    assert_eq!(recs.len(), 1, "{recs:?}");
    assert_eq!(recs[0]["would"], "allow");
    assert_eq!(recs[0]["reason"], "matched");
    assert_eq!(recs[0]["served"], "deny");
    println!("ok allow list + bearer on direct: served 401, would=allow matched");
    let _ = std::fs::remove_file(&s.audit);
}

#[test]
fn direct_requests_are_never_treated_as_loopback() {
    // With only the insecure-local switch, a loopback peer would be allowed. The direct listener
    // reports its peer as not loopback, so the same request must be refused.
    let s = start(AuthPolicy::new(None, vec![], true).unwrap(), "insecure");
    let (status, body) = request(&s, "POST", "/mcp", None, INITIALIZE);
    assert_eq!(status, 401, "direct peer must not be local: {body}");
    let recs = audit_records(&s.audit, 1);
    assert_eq!(recs.len(), 1, "{recs:?}");
    assert_eq!(recs[0]["served"], "deny");
    println!("ok direct request without bearer is not treated as loopback: 401");
    let _ = std::fs::remove_file(&s.audit);
}

#[test]
fn plain_http_to_the_tls_listener_gets_no_answer() {
    use std::io::{Read, Write};
    let s = start(
        AuthPolicy::new(Some(TOKEN.to_string()), vec![], false).unwrap(),
        "plain",
    );
    let mut tcp = std::net::TcpStream::connect(s.addr).unwrap();
    tcp.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    tcp.write_all(b"GET /healthz HTTP/1.1\r\nHost: x\r\n\r\n")
        .unwrap();
    let mut out = Vec::new();
    let _ = tcp.read_to_end(&mut out);
    assert!(
        !String::from_utf8_lossy(&out).contains("200 OK"),
        "plain HTTP must not reach the handler"
    );
    println!("ok plain HTTP to the TLS listener: no 200");
    let _ = std::fs::remove_file(&s.audit);
}

#[test]
fn forged_identity_headers_are_dropped_on_the_direct_listener() {
    // A tailnet peer can send any Tailscale-User-Login or X-Forwarded-For. On the direct listener that
    // claim must not reach AuthPolicy, so no forged login can pass the allow list or the loopback rule.
    let forged = |login: &str| {
        vec![
            ("Tailscale-User-Login", login.to_string()),
            ("X-Forwarded-For", "127.0.0.1".to_string()),
        ]
    };
    let headers = |bearer: Option<&str>, login: &str| {
        let mut h = forged(login);
        if let Some(t) = bearer {
            h.push(("Authorization", format!("Bearer {t}")));
        }
        h
    };

    // Allow list only, no bearer: the forged allowed login is ignored, so 401.
    let s = start(
        AuthPolicy::new(None, vec!["user@example.com".into()], false).unwrap(),
        "forged-allow",
    );
    let (status, body) = request_headers(
        &s,
        "POST",
        "/mcp",
        &headers(None, "user@example.com"),
        INITIALIZE,
    );
    assert_eq!(
        status, 401,
        "forged allow-list login must be refused: {body}"
    );
    let recs = audit_records(&s.audit, 1);
    assert_eq!(recs[0]["served"], "deny");
    println!("ok forged Tailscale-User-Login with allow list and no bearer: 401");
    let _ = std::fs::remove_file(&s.audit);

    // Insecure-local only: a forged login and forwarded header must not make the peer local.
    let s = start(AuthPolicy::new(None, vec![], true).unwrap(), "forged-local");
    let (status, body) = request_headers(
        &s,
        "POST",
        "/mcp",
        &headers(None, "user@example.com"),
        INITIALIZE,
    );
    assert_eq!(
        status, 401,
        "forged login must not grant local access: {body}"
    );
    println!("ok forged identity headers with insecure-local: 401");
    let _ = std::fs::remove_file(&s.audit);

    // Token and allow list: a valid bearer with a forged allowed login is refused, because the
    // login is dropped and the allow list then has no login to match.
    let s = start(
        AuthPolicy::new(
            Some(TOKEN.to_string()),
            vec!["user@example.com".into()],
            false,
        )
        .unwrap(),
        "forged-token-allow",
    );
    let (status, body) = request_headers(
        &s,
        "POST",
        "/mcp",
        &headers(Some(TOKEN), "user@example.com"),
        INITIALIZE,
    );
    assert_eq!(
        status, 401,
        "forged login must not defeat the allow list: {body}"
    );
    println!("ok bearer + forged allowed login with allow list: 401");
    let _ = std::fs::remove_file(&s.audit);

    // Token only: the bearer still authorizes the request, and the forged login does not become the
    // principal, so the audit records the request as served with WhoIs identity, not the forged one.
    let s = start(
        AuthPolicy::new(Some(TOKEN.to_string()), vec![], false).unwrap(),
        "forged-token",
    );
    let (status, body) = request_headers(
        &s,
        "POST",
        "/mcp",
        &headers(Some(TOKEN), "someone@example.org"),
        INITIALIZE,
    );
    assert_eq!(status, 200, "bearer still authorizes: {body}");
    let recs = audit_records(&s.audit, 1);
    assert_eq!(recs.len(), 1, "{recs:?}");
    assert_eq!(recs[0]["user"], "user@example.com");
    assert_eq!(recs[0]["served"], "allow");
    println!("ok bearer + forged login, token only: 200, audit user is the WhoIs identity");
    let _ = std::fs::remove_file(&s.audit);
}

#[test]
fn direct_bind_enforce_returns_403_on_mismatch_and_401_on_bad_token() {
    let call_count = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let cc = call_count.clone();
    let cli: Arc<CliFn> = Arc::new(move |_args, _t| {
        let n = cc.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        if n == 0 {
            Ok(r#"{"Node":{"Name":"ok.example.ts.net."},"UserProfile":{"LoginName":"user@example.com"}}"#.into())
        } else {
            Ok(r#"{"Node":{"Name":"bad.example.ts.net."},"UserProfile":{"LoginName":"evil@example.com"}}"#.into())
        }
    });
    let srv = start_with(
        AuthPolicy::new(
            Some(TOKEN.to_string()),
            vec!["user@example.com".into()],
            false,
        )
        .unwrap(),
        "direct-enforce",
        cli,
        true,
    );

    // 1) Missing bearer -> 401
    let (st1, _) = request(&srv, "POST", "/mcp", None, INITIALIZE);
    assert_eq!(st1, 401);
    // 2) Valid bearer + matching WhoIs -> 200
    let (st2, _) = request(&srv, "POST", "/mcp", Some(TOKEN), INITIALIZE);
    assert_eq!(st2, 200);
    // 3) Valid bearer + mismatched WhoIs -> 403
    let (st3, _) = request(&srv, "POST", "/mcp", Some(TOKEN), INITIALIZE);
    assert_eq!(st3, 403);

    let recs = audit_records(&srv.audit, 2);
    assert_eq!(recs[0]["enforced"], true);
    assert_eq!(recs[0]["would"], "allow");
    assert_eq!(recs[1]["enforced"], true);
    assert_eq!(recs[1]["would"], "deny");
    let _ = std::fs::remove_file(&srv.audit);
}
