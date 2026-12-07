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
const WHOIS: &str = r#"{"Node":{"Name":"box.example.ts.net.","Tags":["tag:example"]},"UserProfile":{"LoginName":"User@Example.com"}}"#;
const INITIALIZE: &str =
    r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#;

struct Server {
    addr: std::net::SocketAddr,
    cert_der: Vec<u8>,
    audit: PathBuf,
}

/// Starts the accept loop with `policy` on 127.0.0.1:0 and a fake WhoIs runner.
fn start(policy: AuthPolicy, name: &str) -> Server {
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
    thread::spawn(move || {
        accept_direct(
            listener, holder, registry, policy, sessions, whois, audit_path,
        );
    });
    Server {
        addr,
        cert_der,
        audit,
    }
}

/// One request over TLS. Returns (status, body).
fn request(
    s: &Server,
    method: &str,
    path: &str,
    bearer: Option<&str>,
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
        if let Some(t) = bearer {
            req = req.header("Authorization", &format!("Bearer {t}"));
        }
        req.call().expect("TLS request")
    } else {
        let mut req = agent.post(&url).header("Content-Type", "application/json");
        if let Some(t) = bearer {
            req = req.header("Authorization", &format!("Bearer {t}"));
        }
        req.send(body).expect("TLS request")
    };
    let status = resp.status().as_u16();
    let text = resp.body_mut().read_to_string().unwrap_or_default();
    (status, text)
}

fn audit_records(path: &PathBuf) -> Vec<Value> {
    let Ok(f) = std::fs::File::open(path) else {
        return vec![];
    };
    std::io::BufReader::new(f)
        .lines()
        .map_while(Result::ok)
        .map(|l| serde_json::from_str(&l).unwrap())
        .filter(|v: &Value| v["event"] == "direct_bind_whois")
        .collect()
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
    let recs = audit_records(&s.audit);
    assert_eq!(recs.len(), 2, "{recs:?}");
    assert_eq!(recs[0]["node"], "box");
    assert_eq!(recs[0]["user"], "user@example.com");
    assert_eq!(recs[0]["tags"][0], "tag:example");
    assert_eq!(recs[0]["would"], "deny");
    assert_eq!(recs[0]["reason"], "allow-list-empty");
    assert_eq!(recs[0]["served"], "allow");
    assert_eq!(recs[0]["enforced"], false);
    assert_eq!(recs[1]["served"], "deny");
    assert_eq!(recs[1]["would"], "deny");
    println!(
        "ok audit: 2 direct_bind_whois records (node=box user=user@example.com, enforced=false)"
    );
    let _ = std::fs::remove_file(&s.audit);
}

#[test]
fn an_allow_list_refuses_direct_callers_until_enforcement_exists() {
    // Direct requests carry no Tailscale-User-Login, so the existing AuthPolicy refuses a
    // bearer-authorized caller when a login allow list is set. The audit shows the login that
    // WhoIs resolved and the decision the allow list would give; nothing changes the response.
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
    let recs = audit_records(&s.audit);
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
    let recs = audit_records(&s.audit);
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
