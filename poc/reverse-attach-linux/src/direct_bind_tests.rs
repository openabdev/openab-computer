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
use crate::direct_bind::{CliFn, Holder, SlotQueue, WhoIs};
use crate::http::{accept_direct, DirectServer, McpSessions, DIRECT_CONN_CAP};

const TOKEN: &str = "test-token-direct-bind";
const WHOIS: &str =
    r#"{"Node":{"Name":"box.example.ts.net."},"UserProfile":{"LoginName":"User@Example.com"}}"#;
const INITIALIZE: &str =
    r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#;

struct Server {
    addr: std::net::SocketAddr,
    cert_der: Vec<u8>,
    audit: PathBuf,
    conns: Arc<SlotQueue>,
}

/// Starts the accept loop with `policy` on 127.0.0.1:0 and a fake WhoIs runner.
fn start(policy: AuthPolicy, name: &str) -> Server {
    start_with_cap(policy, name, DIRECT_CONN_CAP)
}

/// As `start`, with `conn_cap` concurrent connections allowed.
fn start_with_cap(policy: AuthPolicy, name: &str, conn_cap: usize) -> Server {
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
    let fake: Arc<CliFn> = Arc::new(|args: &[&str], _: Duration| -> Result<String, String> {
        assert_eq!(args[0], "whois");
        Ok(WHOIS.to_string())
    });
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let registry: Registry = Arc::new(Mutex::new(Default::default()));
    let policy = Arc::new(policy);
    let sessions = Arc::new(McpSessions::default());
    let whois = Arc::new(WhoIs::new(fake));
    let audit_path = Some(audit.clone());
    let conns = SlotQueue::new(conn_cap);
    let server = DirectServer {
        holder,
        registry,
        policy,
        sessions,
        whois,
        audit_path,
        conns: conns.clone(),
    };
    thread::spawn(move || {
        accept_direct(
            listener,
            server,
            Arc::new(std::sync::atomic::AtomicBool::new(false)),
        );
    });
    Server {
        addr,
        cert_der,
        audit,
        conns,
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
    assert_eq!(recs[0]["auth"], "allow");
    assert_eq!(recs[0]["enforced"], false);
    assert_eq!(recs[1]["auth"], "deny");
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
    assert_eq!(recs[0]["auth"], "deny");
    println!("ok allow list + bearer on direct: 401, would=allow matched");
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
    assert_eq!(recs[0]["auth"], "deny");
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
    assert_eq!(recs[0]["auth"], "deny");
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
    // principal, so the audit records the request as allowed with WhoIs identity, not the forged one.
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
    assert_eq!(recs[0]["auth"], "allow");
    println!("ok bearer + forged login, token only: 200, audit user is the WhoIs identity");
    let _ = std::fs::remove_file(&s.audit);
}

#[test]
fn audit_auth_label_is_the_policy_result() {
    // `auth` is the policy result, one record per request. It is `allow` for any request that passed auth,
    // including an unknown route (404), an invalid attach body (400) and a valid request; `deny` for a 401;
    // and `not-found` for a request that passed auth but named an MCP session this daemon does not hold (404).
    // Requests run one at a time, and each audit line is written off the response path, so the test waits
    // for each line before it sends the next request.
    let s = start(
        AuthPolicy::new(Some(TOKEN.to_string()), vec![], false).unwrap(),
        "label",
    );
    let (status, body) = request(&s, "GET", "/nope", Some(TOKEN), "");
    assert_eq!(status, 404, "{body}");
    let recs = audit_records(&s.audit, 1);
    assert_eq!(recs[0]["auth"], "allow", "{recs:?}");

    let (status, body) = request(&s, "POST", "/mcp", None, INITIALIZE);
    assert_eq!(status, 401, "{body}");
    let recs = audit_records(&s.audit, 2);
    assert_eq!(recs[1]["auth"], "deny", "{recs:?}");

    let (status, body) = request(&s, "POST", "/mcp", Some(TOKEN), INITIALIZE);
    assert_eq!(status, 200, "{body}");
    let recs = audit_records(&s.audit, 3);
    assert_eq!(recs[2]["auth"], "allow", "{recs:?}");

    let (status, body) = request(&s, "POST", "/attach", Some(TOKEN), "not json");
    assert_eq!(status, 400, "{body}");
    let recs = audit_records(&s.audit, 4);
    assert_eq!(
        recs[3]["auth"], "allow",
        "an invalid attach body passed auth: {recs:?}"
    );

    let headers = [
        ("Authorization", format!("Bearer {TOKEN}")),
        ("Mcp-Session-Id", "no-such-session".to_string()),
    ];
    let (status, body) = request_headers(
        &s,
        "POST",
        "/mcp",
        &headers,
        r#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
    );
    assert_eq!(status, 404, "{body}");
    let recs = audit_records(&s.audit, 5);
    assert_eq!(recs[4]["auth"], "not-found", "{recs:?}");
    println!("ok audit auth label: allow for a 404 route and a 400 body, deny for a 401, not-found for an unknown session");
    let _ = std::fs::remove_file(&s.audit);
}

#[test]
fn connections_over_the_cap_are_closed_and_the_slot_frees_on_close() {
    use std::io::Read;
    let s = start_with_cap(
        AuthPolicy::new(Some(TOKEN.to_string()), vec![], false).unwrap(),
        "cap",
        2,
    );
    let open = || {
        let tcp = std::net::TcpStream::connect(s.addr).unwrap();
        tcp.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        tcp
    };
    // Two connections take the two slots. They send nothing, so each handler waits for a request.
    let first = open();
    let second = open();
    wait_for(|| s.conns.running() == 2);
    assert_eq!(s.conns.running(), 2);

    // The third is closed by the server before any TLS, so reading it returns end of stream.
    let mut third = open();
    let mut buf = Vec::new();
    third
        .read_to_end(&mut buf)
        .expect("a refused connection is closed, not held");
    assert!(buf.is_empty(), "a refused connection got bytes");
    assert_eq!(s.conns.dropped(), 1);

    // Closing one connection frees its slot, and a new request then gets an answer.
    drop(first);
    wait_for(|| s.conns.running() == 1);
    let (status, body) = request(&s, "GET", "/healthz", None, "");
    assert_eq!(status, 200, "{body}");
    println!("ok connection cap 2: third refused, slot reused after close, healthz 200");
    drop(second);
    let _ = std::fs::remove_file(&s.audit);
}

#[test]
fn accept_loop_stops_when_its_flag_is_set() {
    use std::sync::atomic::{AtomicBool, Ordering};
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let server = DirectServer {
        holder: Arc::new(RwLock::new(None)),
        registry: Arc::new(Mutex::new(Default::default())),
        policy: Arc::new(AuthPolicy::new(None, vec![], true).unwrap()),
        sessions: Arc::new(McpSessions::default()),
        whois: Arc::new(WhoIs::new(Arc::new(|_: &[&str], _: Duration| {
            Err("unused".to_string())
        }))),
        audit_path: None,
        conns: SlotQueue::new(DIRECT_CONN_CAP),
    };
    let stop = Arc::new(AtomicBool::new(false));
    let (done_tx, done_rx) = std::sync::mpsc::channel();
    let flag = stop.clone();
    thread::spawn(move || {
        accept_direct(listener, server, flag);
        let _ = done_tx.send(());
    });
    thread::sleep(Duration::from_millis(100));
    stop.store(true, Ordering::SeqCst);
    assert!(
        done_rx.recv_timeout(Duration::from_secs(2)).is_ok(),
        "the accept loop kept running after its stop flag was set"
    );
}

/// Polls `cond` for up to five seconds.
fn wait_for(cond: impl Fn() -> bool) {
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    while !cond() && std::time::Instant::now() < deadline {
        thread::sleep(Duration::from_millis(10));
    }
}
