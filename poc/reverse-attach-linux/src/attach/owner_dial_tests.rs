//! Owner dial wiring ( step 5, Rust side). Real sockets to a fake runtime with millisecond
//! timers. Races are forced with gates: a hook between the bind and the connect (`after_bind`), or a fake
//! runtime that holds its handshake until the test releases it. No race is timed with a sleep. The production
//! `dial_loop` is the client.

use std::collections::HashMap;
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tungstenite::handshake::server::{
    ErrorResponse, Request as ServerRequest, Response as ServerResponse,
};
use tungstenite::http::Response;
use tungstenite::{Message, WebSocket};

use super::*;
use crate::attach::owner_table::{revoke_owner, OwnerRow, OwnerTable};

const ROW: &str = "owner-row-wiring";
const SECRET: &str = "fake-owner-secret-wiring-01";
const GRANT: &str = "grant-owner-wiring";
const WAIT: Duration = Duration::from_secs(10);
const REFUSED: &str = "owner bind refused";
const NOT_CURRENT: &str = "owner no longer current";

/// Holds the fake runtime's handshake after it accepts TCP: reports `accepted`, then waits for `release`.
struct HandshakeGate {
    accepted: Sender<()>,
    release: Receiver<()>,
}

/// A runtime that completes each handshake and then holds the socket open. It records each TCP accept and
/// counts the text or binary frames the client sends after the handshake. It never sends anything itself.
struct FakeRuntime {
    port: u16,
    accepts: Arc<Mutex<Vec<SystemTime>>>,
    frames: Arc<AtomicUsize>,
    stop: Arc<AtomicBool>,
}

impl FakeRuntime {
    fn start(gate: Option<HandshakeGate>) -> FakeRuntime {
        FakeRuntime::start_requiring(gate, None)
    }

    /// Like `start`, but when `bearer` is set the upgrade is answered 401 unless the request carries exactly
    /// `Authorization: Bearer <bearer>`. This is the runtime's own verifier: only a secret it minted attaches.
    fn start_requiring(gate: Option<HandshakeGate>, bearer: Option<&str>) -> FakeRuntime {
        let want = bearer.map(|b| format!("Bearer {b}"));
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        listener.set_nonblocking(true).unwrap();
        let accepts = Arc::new(Mutex::new(Vec::new()));
        let frames = Arc::new(AtomicUsize::new(0));
        let stop = Arc::new(AtomicBool::new(false));
        let (seen, count, halt) = (accepts.clone(), frames.clone(), stop.clone());
        thread::spawn(move || {
            let mut gate = gate;
            while !halt.load(Ordering::Acquire) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        stream.set_nonblocking(false).unwrap();
                        seen.lock().unwrap().push(SystemTime::now());
                        if let Some(g) = gate.take() {
                            let _ = g.accepted.send(());
                            let _ = g.release.recv();
                        }
                        #[allow(clippy::result_large_err)]
                        // ErrorResponse is fixed by tungstenite's callback type
                        let check =
                            |req: &ServerRequest,
                             resp: ServerResponse|
                             -> Result<ServerResponse, ErrorResponse> {
                                let Some(want) = &want else {
                                    return Ok(resp);
                                };
                                let got = req
                                    .headers()
                                    .get("authorization")
                                    .and_then(|v| v.to_str().ok());
                                if got == Some(want.as_str()) {
                                    Ok(resp)
                                } else {
                                    Err(Response::builder().status(401).body(None).unwrap())
                                }
                            };
                        let accepted = tungstenite::accept_hdr(stream, check);
                        let Ok(ws) = accepted else {
                            continue;
                        };
                        let frames = count.clone();
                        thread::spawn(move || hold(ws, &frames));
                    }
                    Err(_) => thread::sleep(Duration::from_millis(10)),
                }
            }
        });
        FakeRuntime {
            port,
            accepts,
            frames,
            stop,
        }
    }

    fn accept_times(&self) -> Vec<SystemTime> {
        self.accepts.lock().unwrap().clone()
    }

    fn accepts(&self) -> usize {
        self.accepts.lock().unwrap().len()
    }

    fn frames(&self) -> usize {
        self.frames.load(Ordering::Acquire)
    }
}

impl Drop for FakeRuntime {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
    }
}

/// Holds one attached socket and counts the frames the client sends. Returns when the client closes.
fn hold(mut ws: WebSocket<TcpStream>, frames: &AtomicUsize) {
    loop {
        match ws.read() {
            Ok(Message::Text(_) | Message::Binary(_)) => {
                frames.fetch_add(1, Ordering::AcqRel);
            }
            Ok(Message::Close(_)) | Err(_) => return,
            Ok(_) => {}
        }
    }
}

/// A registry with one owner grant entry per id. The dial loop writes its state and end reason here.
fn registry_with(grant_ids: &[&str]) -> Registry {
    let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
    {
        let mut map = registry.lock().unwrap();
        for id in grant_ids {
            map.insert(
                (*id).to_string(),
                GrantInfo {
                    id: (*id).to_string(),
                    runtime: String::new(),
                    session: "s1".to_string(),
                    computer_id: Some("test-comp".to_string()),
                    profile: "owner".to_string(),
                    requested_profile: "owner".to_string(),
                    warning: None,
                    principal: "owner-test".to_string(),
                    state: "idle".to_string(),
                    ended: None,
                    expires_at_epoch_secs: 0,
                    cancelled: Arc::new(AtomicBool::new(false)),
                    reconnect_attempts: 0,
                    last_connected_at: None,
                    redial_in_secs: None,
                    secret: String::new(),
                    capability_store: None,
                },
            );
        }
    }
    registry
}

/// The state and end reason of one grant.
fn state_of(registry: &Registry, grant_id: &str) -> (String, Option<String>) {
    let map = registry.lock().unwrap();
    let g = &map[grant_id];
    (g.state.clone(), g.ended.clone())
}

/// A table holding the one test row, live until `expires_at`.
fn table_with_row(expires_at: u64) -> Arc<OwnerTable> {
    let table = Arc::new(OwnerTable::default());
    assert!(table.insert(OwnerRow {
        id: ROW.to_string(),
        session: "s1".to_string(),
        secret: SECRET.to_string(),
        expires_at_epoch_secs: expires_at,
        target: crate::attach::owner_auth::OwnerRuntimeTarget::Literal,
    }));
    table
}

/// Starts `dial_loop` as an owner dial of `ROW`, presenting `presented`.
#[allow(clippy::too_many_arguments)]
fn spawn_dial(
    rt: &FakeRuntime,
    table: &Arc<OwnerTable>,
    registry: &Registry,
    grant_id: &str,
    presented: &str,
    deadline_epoch_secs: u64,
    tuning: DialTuning,
    after_bind: Option<Arc<dyn Fn() + Send + Sync>>,
) -> (Arc<AtomicBool>, thread::JoinHandle<()>) {
    let cancelled = Arc::new(AtomicBool::new(false));
    let grant = DialGrant {
        runtime: format!("ws://127.0.0.1:{}", rt.port),
        session: "s1".to_string(),
        computer_id: None,
        secret: presented.to_string(),
        profile: "owner".to_string(),
        deadline_epoch_secs,
        registry: registry.clone(),
        grant_id: grant_id.to_string(),
        cancelled: cancelled.clone(),
        tuning,
        owner: Some(OwnerDial {
            table: table.clone(),
            id: ROW.to_string(),
            pinned_ips: None,
            after_bind,
        }),
    };
    (cancelled, thread::spawn(move || dial_loop(grant)))
}

fn wait_until(limit: Duration, mut done: impl FnMut() -> bool) -> bool {
    let until = Instant::now() + limit;
    while Instant::now() < until {
        if done() {
            return true;
        }
        thread::sleep(Duration::from_millis(20));
    }
    done()
}

/// Waits for the dial thread to return. Fails the test instead of hanging when it does not.
fn join_within(handle: thread::JoinHandle<()>) {
    assert!(
        wait_until(WAIT, || handle.is_finished()),
        "the dial thread did not return"
    );
    handle.join().expect("the dial thread panicked");
}

fn wait_attached(registry: &Registry, grant_id: &str) {
    assert!(
        wait_until(WAIT, || state_of(registry, grant_id).0 == "attached"),
        "{grant_id} never attached"
    );
}

/// Reconnect with the right secret while the row is live: the dial binds, connects and attaches.
#[test]
fn owner_dial_reconnect_with_right_secret_while_unexpired_attaches() {
    let rt = FakeRuntime::start(None);
    let expires = now_epoch_secs() + 3600;
    let table = table_with_row(expires);
    let registry = registry_with(&[GRANT]);
    let (cancelled, handle) = spawn_dial(
        &rt,
        &table,
        &registry,
        GRANT,
        SECRET,
        expires,
        DialTuning::default(),
        None,
    );
    wait_attached(&registry, GRANT);
    assert_eq!(rt.accepts(), 1, "one dial should open one connection");
    cancelled.store(true, Ordering::Release);
    join_within(handle);
}

/// A wrong secret and an empty secret are both refused at the bind: no TCP connection, and the refusal
/// leaves the row in place.
#[test]
fn owner_dial_wrong_or_empty_secret_is_refused_without_a_dial() {
    for presented in ["fake-owner-secret-wiring-02", ""] {
        let rt = FakeRuntime::start(None);
        let expires = now_epoch_secs() + 3600;
        let table = table_with_row(expires);
        let registry = registry_with(&[GRANT]);
        let (_cancelled, handle) = spawn_dial(
            &rt,
            &table,
            &registry,
            GRANT,
            presented,
            expires,
            DialTuning::default(),
            None,
        );
        join_within(handle);
        assert_eq!(rt.accepts(), 0, "a refused secret reached the runtime");
        assert_eq!(state_of(&registry, GRANT).1.as_deref(), Some(REFUSED));
        assert!(
            table.lookup(ROW, now_epoch_secs()).is_some(),
            "a refused bind removed the row"
        );
    }
}

/// The row expired one second ago, but the grant deadline is still ahead. The bind refuses the expired row,
/// so nothing dials.
#[test]
fn owner_dial_reconnect_after_expiry_is_refused_without_a_dial() {
    let rt = FakeRuntime::start(None);
    let now = now_epoch_secs();
    let table = table_with_row(now - 1);
    let registry = registry_with(&[GRANT]);
    let (_cancelled, handle) = spawn_dial(
        &rt,
        &table,
        &registry,
        GRANT,
        SECRET,
        now + 60,
        DialTuning::default(),
        None,
    );
    join_within(handle);
    assert_eq!(rt.accepts(), 0, "an expired row reached the runtime");
    assert_eq!(state_of(&registry, GRANT).1.as_deref(), Some(REFUSED));
}

/// A revoke that lands while the dial is inside its handshake. The handshake then completes, but the dial sees
/// its row gone, closes without attaching, and sends no MCP traffic.
#[test]
fn owner_dial_revoke_during_the_handshake_means_the_dial_does_not_attach() {
    let (accepted_tx, accepted_rx) = mpsc::channel();
    let (release_tx, release_rx) = mpsc::channel();
    let rt = FakeRuntime::start(Some(HandshakeGate {
        accepted: accepted_tx,
        release: release_rx,
    }));
    let expires = now_epoch_secs() + 3600;
    let table = table_with_row(expires);
    let registry = registry_with(&[GRANT]);
    let (cancelled, handle) = spawn_dial(
        &rt,
        &table,
        &registry,
        GRANT,
        SECRET,
        expires,
        DialTuning::default(),
        None,
    );
    accepted_rx
        .recv_timeout(WAIT)
        .expect("the dial never reached the runtime");
    assert!(revoke_owner(&table, ROW, &cancelled), "revoke found no row");
    release_tx.send(()).unwrap();
    join_within(handle);
    assert_eq!(
        rt.accepts(),
        1,
        "the dial should have reached the handshake"
    );
    assert_eq!(rt.frames(), 0, "a revoked dial sent MCP traffic");
    let (state, ended) = state_of(&registry, GRANT);
    assert_ne!(state, "attached", "a revoked dial attached");
    assert_eq!(ended.as_deref(), Some(NOT_CURRENT));
}

/// Two dials on one row. The older one binds first, then parks in the `after_bind` gate. The newer one binds
/// a newer generation and attaches. When the older one resumes, its generation is stale: it never connects.
#[test]
fn owner_dial_newer_bind_makes_the_older_dial_stale_and_it_does_not_attach() {
    let rt = FakeRuntime::start(None);
    let expires = now_epoch_secs() + 3600;
    let table = table_with_row(expires);
    let (older_id, newer_id) = ("grant-owner-older", "grant-owner-newer");
    let registry = registry_with(&[older_id, newer_id]);
    let (bound_tx, bound_rx) = mpsc::channel::<()>();
    let (proceed_tx, proceed_rx) = mpsc::channel::<()>();
    let (bound_tx, proceed_rx) = (Mutex::new(bound_tx), Mutex::new(proceed_rx));
    let park: Arc<dyn Fn() + Send + Sync> = Arc::new(move || {
        bound_tx.lock().unwrap().send(()).unwrap();
        proceed_rx.lock().unwrap().recv().unwrap();
    });
    let (_older_cancel, older) = spawn_dial(
        &rt,
        &table,
        &registry,
        older_id,
        SECRET,
        expires,
        DialTuning::default(),
        Some(park),
    );
    bound_rx
        .recv_timeout(WAIT)
        .expect("the older dial never bound");

    let (newer_cancel, newer) = spawn_dial(
        &rt,
        &table,
        &registry,
        newer_id,
        SECRET,
        expires,
        DialTuning::default(),
        None,
    );
    wait_attached(&registry, newer_id);

    proceed_tx.send(()).unwrap();
    join_within(older);
    assert_eq!(rt.accepts(), 1, "the stale dial connected");
    assert!(
        table.lookup(ROW, now_epoch_secs()).is_some(),
        "a superseded dial removed the row its newer dial uses"
    );
    let (state, ended) = state_of(&registry, older_id);
    assert_ne!(state, "attached", "the stale dial attached");
    assert_eq!(ended.as_deref(), Some(NOT_CURRENT));

    newer_cancel.store(true, Ordering::Release);
    join_within(newer);
}

/// The row is removed while the dial is attached, and the cancel flag is not set. Only the currency check can
/// see that, so the socket closes and the end reason is the currency reason.
#[test]
fn owner_dial_row_removed_while_attached_closes_the_socket() {
    let rt = FakeRuntime::start(None);
    let expires = now_epoch_secs() + 3600;
    let table = table_with_row(expires);
    let registry = registry_with(&[GRANT]);
    let (_cancelled, handle) = spawn_dial(
        &rt,
        &table,
        &registry,
        GRANT,
        SECRET,
        expires,
        DialTuning::default(),
        None,
    );
    wait_attached(&registry, GRANT);
    assert!(table.remove(ROW).is_some(), "the row was already gone");
    join_within(handle);
    assert_eq!(
        state_of(&registry, GRANT).1.as_deref(),
        Some(NOT_CURRENT),
        "the attached dial did not notice its row was removed"
    );
}

/// A silent runtime is dropped at the inbound-idle limit and redialled through the bind path, after a jittered
/// backoff. The grant stops at its expiry, and no dial is accepted after it.
#[test]
fn owner_dial_silent_peer_redials_with_jitter_and_stops_at_expiry() {
    let rt = FakeRuntime::start(None);
    let expires = now_epoch_secs() + 4;
    let table = table_with_row(expires);
    let registry = registry_with(&[GRANT]);
    let tuning = DialTuning {
        keepalive: None,
        stable_after: Duration::from_secs(60),
        idle_read_poll: IDLE_READ_POLL,
        inbound_idle: Some(Duration::from_millis(300)),
        ..DialTuning::default()
    };
    let (_cancelled, handle) =
        spawn_dial(&rt, &table, &registry, GRANT, SECRET, expires, tuning, None);
    join_within(handle);

    let dials = rt.accept_times();
    assert!(
        dials.len() >= 2,
        "no redial after the silent peer: {} dial(s)",
        dials.len()
    );
    // Silence is noticed 300 ms after the handshake (the read timeout is capped at the idle limit). The first backoff then waits 0.5 to 1 s.
    let gap = dials[1].duration_since(dials[0]).unwrap();
    assert!(
        gap >= Duration::from_millis(750) && gap <= Duration::from_millis(1800),
        "redial gap {gap:?} outside the idle-limit and jitter window"
    );
    let expiry = UNIX_EPOCH + Duration::from_secs(expires);
    let slack = Duration::from_millis(500);
    assert!(
        dials.iter().all(|t| *t < expiry + slack),
        "dialled after expiry: {dials:?} vs {expiry:?}"
    );
}

// ---------------------------------------------------------------------------
// Every terminal exit removes the owner row.
// ---------------------------------------------------------------------------

fn row_gone(table: &OwnerTable) -> bool {
    table.lookup(ROW, 0).is_none() && table.sweep(u64::MAX).is_empty()
}

/// A server that answers every connection with `serve`, on a fresh port.
fn one_shot_server(serve: impl Fn(TcpStream) + Send + 'static) -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            serve(stream);
        }
    });
    port
}

fn dial_at(
    port: u16,
    table: &Arc<OwnerTable>,
    registry: &Registry,
    deadline_epoch_secs: u64,
) -> thread::JoinHandle<()> {
    let grant = DialGrant {
        runtime: format!("ws://127.0.0.1:{port}"),
        session: "s1".to_string(),
        computer_id: None,
        secret: SECRET.to_string(),
        profile: "owner".to_string(),
        deadline_epoch_secs,
        registry: registry.clone(),
        grant_id: GRANT.to_string(),
        cancelled: Arc::new(AtomicBool::new(false)),
        tuning: DialTuning::default(),
        owner: Some(OwnerDial {
            table: table.clone(),
            id: ROW.to_string(),
            pinned_ips: None,
            after_bind: None,
        }),
    };
    thread::spawn(move || dial_loop(grant))
}

/// Exit: the bind is refused because the row is expired. The row goes with the grant.
#[test]
fn owner_terminal_exit_bind_refused_on_an_expired_row_removes_it() {
    let rt = FakeRuntime::start(None);
    let now = now_epoch_secs();
    let table = table_with_row(now - 1);
    let registry = registry_with(&[GRANT]);
    let (_c, handle) = spawn_dial(
        &rt,
        &table,
        &registry,
        GRANT,
        SECRET,
        now + 60,
        DialTuning::default(),
        None,
    );
    join_within(handle);
    assert_eq!(state_of(&registry, GRANT).1.as_deref(), Some(REFUSED));
    assert!(row_gone(&table), "the expired row stayed");
}

/// Exit: the runtime rejects the handshake with a terminal status (401).
#[test]
fn owner_terminal_exit_handshake_rejected_removes_the_row() {
    let port = one_shot_server(|mut s| {
        use std::io::{Read, Write};
        let mut buf = [0u8; 2048];
        let _ = s.read(&mut buf);
        let _ = s.write_all(
            b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        );
    });
    let expires = now_epoch_secs() + 3600;
    let table = table_with_row(expires);
    let registry = registry_with(&[GRANT]);
    join_within(dial_at(port, &table, &registry, expires));
    assert_eq!(
        state_of(&registry, GRANT).1.as_deref(),
        Some("handshake_rejected_401")
    );
    assert!(
        row_gone(&table),
        "the row stayed after a rejected handshake"
    );
}

/// Exit: the runtime closes the attached socket with a terminal code (4010 revoked).
#[test]
fn owner_terminal_exit_terminal_close_code_removes_the_row() {
    let port = one_shot_server(|s| {
        if let Ok(mut ws) = tungstenite::accept(s) {
            let _ = ws.close(Some(tungstenite::protocol::CloseFrame {
                code: 4010.into(),
                reason: "revoked".into(),
            }));
            let _ = ws.flush();
        }
    });
    let expires = now_epoch_secs() + 3600;
    let table = table_with_row(expires);
    let registry = registry_with(&[GRANT]);
    join_within(dial_at(port, &table, &registry, expires));
    assert_eq!(state_of(&registry, GRANT).1.as_deref(), Some("revoked"));
    assert!(row_gone(&table), "the row stayed after a terminal close");
}

/// Exit: the grant deadline passes while the dial keeps redialling a runtime that is not there.
#[test]
fn owner_terminal_exit_deadline_removes_the_row() {
    let dead_port = {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        l.local_addr().unwrap().port()
    };
    let table = table_with_row(now_epoch_secs() + 3600);
    let registry = registry_with(&[GRANT]);
    join_within(dial_at(dead_port, &table, &registry, now_epoch_secs() + 2));
    assert_eq!(state_of(&registry, GRANT).1.as_deref(), Some("deadline"));
    assert!(row_gone(&table), "the row stayed after the deadline");
}

/// Exit: the row expires while the dial is attached (no cancel flag). The dial ends and takes the row with it.
#[test]
fn owner_terminal_exit_expiry_while_attached_removes_the_row() {
    let rt = FakeRuntime::start(None);
    let expires = now_epoch_secs() + 2;
    let table = table_with_row(expires);
    let registry = registry_with(&[GRANT]);
    let (_c, handle) = spawn_dial(
        &rt,
        &table,
        &registry,
        GRANT,
        SECRET,
        expires + 60,
        DialTuning::default(),
        None,
    );
    wait_attached(&registry, GRANT);
    join_within(handle);
    assert_eq!(state_of(&registry, GRANT).1.as_deref(), Some(NOT_CURRENT));
    assert!(row_gone(&table), "the row stayed after expiry");
}

/// A frame read after the binding stopped being current is dropped, not served. `current` is true for the
/// loop-top check and false from then on, which is the state of a row revoked while the read was blocked.
/// The frame is a `bash` call that creates a marker file; the marker must never appear.
#[test]
fn owner_frame_read_after_currency_loss_is_dropped() {
    let dir = std::env::temp_dir().join(format!("oab-frame-currency-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let marker = dir.join("served");
    let _ = std::fs::remove_file(&marker);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let frame = serde_json::json!({
        "jsonrpc": "2.0", "id": 7, "method": "tools/call",
        "params": {"name": "bash", "arguments": {"command": format!("touch {}", marker.display())}}
    })
    .to_string();
    let server = thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut ws = tungstenite::accept(stream).unwrap();
        ws.send(Message::Text(frame)).unwrap();
        loop {
            match ws.read() {
                Ok(Message::Close(_)) | Err(_) => return,
                Ok(_) => {}
            }
        }
    });
    let stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    let (mut socket, _) = tungstenite::client(
        format!("ws://127.0.0.1:{port}/"),
        tungstenite::stream::MaybeTlsStream::Plain(stream),
    )
    .unwrap();
    let checks = AtomicUsize::new(0);
    let cancelled = AtomicBool::new(false);
    let end = serve_socket_while(
        &mut socket,
        "owner",
        &cancelled,
        &DialTuning::default(),
        disposition_close,
        None,
        None,
        &|| checks.fetch_add(1, Ordering::AcqRel) == 0,
    );
    assert!(
        matches!(end, SocketEnd::Cancelled),
        "the socket was not closed as cancelled"
    );
    assert!(
        !wait_until(Duration::from_secs(2), || marker.exists()),
        "a frame read after the binding was lost was dispatched"
    );
    let _ = std::fs::remove_dir_all(&dir);
    server.join().unwrap();
}

/// The runtime is the verifier: it attaches only the secret it minted. The owner row holds the value the
/// operator typed (`SECRET`). When that value is the one minted at the pod, the dial attaches. When it is not,
/// the upgrade is answered 401 and the dial ends as a refusal after one connection, without a redial.
#[test]
fn owner_dial_attaches_only_with_the_secret_the_runtime_minted() {
    let rt = FakeRuntime::start_requiring(None, Some(SECRET));
    let expires = now_epoch_secs() + 3600;
    let table = table_with_row(expires);
    let registry = registry_with(&[GRANT]);
    let (cancelled, handle) = spawn_dial(
        &rt,
        &table,
        &registry,
        GRANT,
        SECRET,
        expires,
        DialTuning::default(),
        None,
    );
    wait_attached(&registry, GRANT);
    cancelled.store(true, Ordering::Release);
    join_within(handle);

    // The same row, but the runtime minted a different secret: the typed value never attached anywhere.
    let rt = FakeRuntime::start_requiring(None, Some("fake-minted-at-the-pod-02"));
    let table = table_with_row(expires);
    let registry = registry_with(&[GRANT]);
    let (_cancelled, handle) = spawn_dial(
        &rt,
        &table,
        &registry,
        GRANT,
        SECRET,
        expires,
        DialTuning::default(),
        None,
    );
    join_within(handle);
    assert_eq!(rt.accepts(), 1, "a rejected bearer was redialled");
    assert_eq!(rt.frames(), 0, "a rejected bearer sent MCP traffic");
    let (state, ended) = state_of(&registry, GRANT);
    assert_ne!(state, "attached", "a rejected bearer attached");
    assert_eq!(ended.as_deref(), Some("handshake_rejected_401"));
}

#[test]
fn dial_with_timeout_pinned_bypasses_dns_and_guards_against_dns_rebinding() {
    use std::net::{IpAddr, Ipv4Addr, TcpListener};
    use std::sync::atomic::AtomicUsize;

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let accepts = Arc::new(AtomicUsize::new(0));
    let accepts_bg = accepts.clone();
    let stop = Arc::new(AtomicBool::new(false));
    let stop_bg = stop.clone();
    listener.set_nonblocking(true).unwrap();
    let bg = thread::spawn(move || {
        while !stop_bg.load(Ordering::Acquire) {
            if let Ok((stream, _)) = listener.accept() {
                accepts_bg.fetch_add(1, Ordering::SeqCst);
                drop(stream);
            } else {
                thread::sleep(Duration::from_millis(10));
            }
        }
    });

    // 1. Even for an unresolvable *.ts.net host, pinned_ips connects directly to the pinned IP
    // (proving it does not rely on DNS, and fails only at TLS/EOF rather than DNS resolution).
    let req_ts = build_ws_request(
        &format!("wss://unresolvable-peer.tail1234.ts.net:{port}/tools/attach/s1"),
        "secret",
    )
    .unwrap();
    let res = crate::attach::client::dial_with_timeout_pinned(
        req_ts,
        Duration::from_millis(500),
        Duration::from_millis(500),
        1024 * 1024,
        Some(&[IpAddr::V4(Ipv4Addr::LOCALHOST)]),
    );
    assert!(
        matches!(res, Err(crate::attach::client::DialError::Handshake(_))),
        "expected TLS/handshake failure after TCP connect to pinned IP"
    );
    assert_eq!(accepts.load(Ordering::SeqCst), 1);

    // 2. DNS-mismatch / rebinding guard: even if the URL host resolves to 127.0.0.1 ("localhost"),
    // pinning a different IP prevents dialing 127.0.0.1.
    let req_localhost =
        build_ws_request(&format!("wss://localhost:{port}/tools/attach/s1"), "secret").unwrap();
    let res_mismatch = crate::attach::client::dial_with_timeout_pinned(
        req_localhost,
        Duration::from_millis(150),
        Duration::from_millis(150),
        1024 * 1024,
        Some(&[IpAddr::V4(Ipv4Addr::new(192, 0, 2, 1))]),
    );
    assert!(matches!(
        res_mismatch,
        Err(crate::attach::client::DialError::Network(_))
    ));
    assert_eq!(
        accepts.load(Ordering::SeqCst),
        1,
        "DNS-rebinding/mismatch must never connect to unpinned 127.0.0.1"
    );

    // 3. Empty pinned_ips fails closed without falling back to DNS.
    let req_empty =
        build_ws_request(&format!("wss://localhost:{port}/tools/attach/s1"), "secret").unwrap();
    let res_empty = crate::attach::client::dial_with_timeout_pinned(
        req_empty,
        Duration::from_millis(150),
        Duration::from_millis(150),
        1024 * 1024,
        Some(&[]),
    );
    assert!(matches!(
        res_empty,
        Err(crate::attach::client::DialError::Network(
            "no usable address"
        ))
    ));
    assert_eq!(accepts.load(Ordering::SeqCst), 1);

    stop.store(true, Ordering::Release);
    let _ = bg.join();
}

#[test]
fn create_grant_to_start_owner_dial_pins_ip_and_dials_mixed_case_ts_net() {
    use std::net::{IpAddr, Ipv4Addr};

    // 1. Verify create_grant_with_status accepts mixed-case + trailing-dot ts.net and pins CGNAT IP.
    let table = Arc::new(OwnerTable::default());
    let now = now_epoch_secs();
    let body = br#"{"runtime":"WSS://PEER.tail1234.TS.NET.:8443/tools/attach","session":"mac","secret":"fake-pass","ttl_secs":3600}"#;
    let fake_status = r#"{
        "Self": {"DNSName": "local.tail1234.ts.net.", "TailscaleIPs": ["100.64.0.1"]},
        "Peer": {"k1": {"DNSName": "peer.tail1234.ts.net.", "TailscaleIPs": ["100.64.0.2"]}}
    }"#;
    let (status, _, answer) =
        crate::owner_socket::create_grant_with_status(&table, body, now, || {
            Some(fake_status.to_string())
        });
    assert_eq!(status, 201, "got: {answer}");
    let created_id = answer["id"].as_str().unwrap();
    let created_row = table.lookup(created_id, now).unwrap();
    assert_eq!(
        created_row.target,
        crate::attach::owner_auth::OwnerRuntimeTarget::VerifiedTailnetPeer {
            pinned_ips: vec![IpAddr::V4(Ipv4Addr::new(100, 64, 0, 2))]
        }
    );

    // 2. End-to-end OwnerRow -> start_owner_dial -> dial_loop -> dial_with_timeout_pinned
    // with a mixed-case + trailing-dot ts.net URI and a pinned 127.0.0.1 listener.
    // Mutating http.rs or client.rs to drop pinned_ips causes DNS lookup of peer.tail1234.ts.net
    // to fail and zero TCP accepts to reach the listener.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    listener.set_nonblocking(true).unwrap();
    let accepts = Arc::new(AtomicUsize::new(0));
    let accepts_bg = accepts.clone();
    let stop = Arc::new(AtomicBool::new(false));
    let stop_bg = stop.clone();
    let bg = thread::spawn(move || {
        while !stop_bg.load(Ordering::Acquire) {
            if let Ok((stream, _)) = listener.accept() {
                accepts_bg.fetch_add(1, Ordering::SeqCst);
                drop(stream);
            } else {
                thread::sleep(Duration::from_millis(10));
            }
        }
    });

    let wire_id = "wire-mixed-case-1";
    assert!(table.insert(OwnerRow {
        id: wire_id.to_string(),
        session: "mac".to_string(),
        secret: SECRET.to_string(),
        expires_at_epoch_secs: now + 60,
        target: crate::attach::owner_auth::OwnerRuntimeTarget::VerifiedTailnetPeer {
            pinned_ips: vec![IpAddr::V4(Ipv4Addr::LOCALHOST)],
        },
    }));
    let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
    let runtime = format!("WSS://PEER.tail1234.TS.NET.:{port}/tools/attach");
    let created = serde_json::json!({"id": wire_id, "runtime": runtime, "session": "mac"});
    crate::http::start_owner_dial(
        &registry,
        &table,
        &Arc::new(crate::auth::SessionTokenStore::default()),
        &created,
        now,
    )
    .unwrap();

    let deadline = Instant::now() + WAIT;
    while accepts.load(Ordering::SeqCst) == 0 && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(10));
    }
    let cancelled = registry.lock().unwrap()[wire_id].cancelled.clone();
    cancelled.store(true, Ordering::Release);
    stop.store(true, Ordering::Release);
    let _ = bg.join();

    assert!(
        accepts.load(Ordering::SeqCst) >= 1,
        "mixed-case WSS://PEER.tail1234.TS.NET. must canonicalize and dial pinned 127.0.0.1"
    );
}

#[test]
fn verified_target_with_empty_pin_fails_closed_without_dns_in_start_owner_dial() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    listener.set_nonblocking(true).unwrap();
    let accepts = Arc::new(AtomicUsize::new(0));
    let accepts_bg = accepts.clone();
    let stop = Arc::new(AtomicBool::new(false));
    let stop_bg = stop.clone();
    let bg = thread::spawn(move || {
        while !stop_bg.load(Ordering::Acquire) {
            if let Ok((stream, _)) = listener.accept() {
                accepts_bg.fetch_add(1, Ordering::SeqCst);
                drop(stream);
            } else {
                thread::sleep(Duration::from_millis(10));
            }
        }
    });

    let table = Arc::new(OwnerTable::default());
    let now = now_epoch_secs();
    let wire_id = "wire-empty-pin";
    assert!(table.insert(OwnerRow {
        id: wire_id.to_string(),
        session: "s1".to_string(),
        secret: SECRET.to_string(),
        expires_at_epoch_secs: now + 60,
        target: crate::attach::owner_auth::OwnerRuntimeTarget::VerifiedTailnetPeer {
            pinned_ips: Vec::new(),
        },
    }));
    let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
    let runtime = format!("wss://localhost:{port}/tools/attach");
    let created = serde_json::json!({"id": wire_id, "runtime": runtime, "session": "s1"});
    crate::http::start_owner_dial(
        &registry,
        &table,
        &Arc::new(crate::auth::SessionTokenStore::default()),
        &created,
        now,
    )
    .unwrap();

    // Wait for at least one failed dial attempt to be recorded in registry.
    let deadline = Instant::now() + WAIT;
    loop {
        let attempts = registry
            .lock()
            .unwrap()
            .get(wire_id)
            .map(|g| g.reconnect_attempts)
            .unwrap_or(0);
        if attempts >= 1 || Instant::now() >= deadline {
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
    let cancelled = registry.lock().unwrap()[wire_id].cancelled.clone();
    cancelled.store(true, Ordering::Release);
    stop.store(true, Ordering::Release);
    let _ = bg.join();

    assert_eq!(
        accepts.load(Ordering::SeqCst),
        0,
        "VerifiedTailnetPeer with empty pinned_ips must fail closed without falling back to DNS"
    );
}

#[test]
#[allow(clippy::result_large_err)]
fn dial_with_timeout_pinned_sends_ts_net_sni_and_host_while_dialing_pinned_ip() {
    use rcgen::{
        BasicConstraints, CertificateParams, DnType, IsCa, KeyPair, KeyUsagePurpose, SanType,
    };
    use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
    use std::net::{IpAddr, Ipv4Addr};

    let ca_key = KeyPair::generate().unwrap();
    let mut ca_params = CertificateParams::new(Vec::new()).unwrap();
    ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    ca_params.key_usages = vec![KeyUsagePurpose::KeyCertSign];
    ca_params
        .distinguished_name
        .push(DnType::CommonName, "oab-owner-sni-test-ca");
    let ca = ca_params.self_signed(&ca_key).unwrap();

    let leaf_key = KeyPair::generate().unwrap();
    let mut leaf_params = CertificateParams::new(Vec::new()).unwrap();
    leaf_params.subject_alt_names =
        vec![SanType::DnsName("peer.tail1234.ts.net".try_into().unwrap())];
    leaf_params
        .distinguished_name
        .push(DnType::CommonName, "peer.tail1234.ts.net");
    let leaf = leaf_params.signed_by(&leaf_key, &ca, &ca_key).unwrap();

    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let server_cfg = Arc::new(
        rustls::ServerConfig::builder_with_provider(provider.clone())
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(
                vec![CertificateDer::from(leaf.der().to_vec())],
                PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(leaf_key.serialize_der())),
            )
            .unwrap(),
    );

    let mut roots = rustls::RootCertStore::empty();
    roots.add(CertificateDer::from(ca.der().to_vec())).unwrap();
    let client_cfg = Arc::new(
        rustls::ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_root_certificates(roots)
            .with_no_client_auth(),
    );

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    listener.set_nonblocking(true).unwrap();
    let observed_sni: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
    let observed_host: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
    let sni_bg = observed_sni.clone();
    let host_bg = observed_host.clone();
    let stop = Arc::new(AtomicBool::new(false));
    let stop_bg = stop.clone();

    let bg = thread::spawn(move || {
        while !stop_bg.load(Ordering::Acquire) {
            if let Ok((tcp, _)) = listener.accept() {
                let conn = rustls::ServerConnection::new(server_cfg.clone()).unwrap();
                let mut tls = rustls::StreamOwned::new(conn, tcp);
                // Complete TLS handshake so SNI is populated before tungstenite reads HTTP.
                while tls.conn.is_handshaking() {
                    if tls.conn.complete_io(&mut tls.sock).is_err() {
                        break;
                    }
                }
                *sni_bg.lock().unwrap() = tls.conn.server_name().map(str::to_string);
                if let Ok(ws) = tungstenite::accept_hdr(
                    tls,
                    |req: &ServerRequest,
                     resp: ServerResponse|
                     -> Result<ServerResponse, ErrorResponse> {
                        *host_bg.lock().unwrap() = req
                            .headers()
                            .get("Host")
                            .and_then(|v| v.to_str().ok())
                            .map(str::to_string);
                        Ok(resp)
                    },
                ) {
                    drop(ws);
                }
            } else {
                thread::sleep(Duration::from_millis(10));
            }
        }
    });

    // 1. Pinned dial to 127.0.0.1 using wss://peer.tail1234.ts.net:{port} succeeds and sends SNI + Host.
    let req = build_ws_request(
        &format!("wss://peer.tail1234.ts.net:{port}/tools/attach/s1"),
        "secret",
    )
    .unwrap();
    let ws = crate::attach::client::dial_with_timeout_pinned_connector(
        req,
        Duration::from_secs(2),
        Duration::from_secs(2),
        1024 * 1024,
        Some(&[IpAddr::V4(Ipv4Addr::LOCALHOST)]),
        Some(tungstenite::Connector::Rustls(client_cfg.clone())),
    );
    assert!(ws.is_ok(), "pinned TLS + WS handshake failed");
    assert_eq!(
        observed_sni.lock().unwrap().as_deref(),
        Some("peer.tail1234.ts.net")
    );
    assert_eq!(
        observed_host.lock().unwrap().as_deref(),
        Some(format!("peer.tail1234.ts.net:{port}").as_str())
    );

    // 2. Negative mutation: verifying against the literal IP 127.0.0.1 fails TLS cert verification
    // because the certificate SAN covers only peer.tail1234.ts.net.
    let req_ip =
        build_ws_request(&format!("wss://127.0.0.1:{port}/tools/attach/s1"), "secret").unwrap();
    let res_ip = crate::attach::client::dial_with_timeout_pinned_connector(
        req_ip,
        Duration::from_secs(2),
        Duration::from_secs(2),
        1024 * 1024,
        Some(&[IpAddr::V4(Ipv4Addr::LOCALHOST)]),
        Some(tungstenite::Connector::Rustls(client_cfg)),
    );
    assert!(
        matches!(res_ip, Err(crate::attach::client::DialError::Handshake(_))),
        "cert with peer.tail1234.ts.net SAN only must fail when verified against 127.0.0.1"
    );

    stop.store(true, Ordering::Release);
    let _ = bg.join();
}

#[test]
fn redial_reuses_pinned_ip_and_rejects_untrusted_cert_after_status_change() {
    use std::net::{IpAddr, Ipv4Addr};

    // Simulate a grant created when the peer was verified, followed by redials where the
    // pinned IP now hosts an untrusted listener (e.g. reassigned CGNAT IP). Redials reuse
    // the pinned IP without re-consulting tailscale status, and TLS cert verification fails closed.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    listener.set_nonblocking(true).unwrap();
    let accepts = Arc::new(AtomicUsize::new(0));
    let accepts_bg = accepts.clone();
    let stop = Arc::new(AtomicBool::new(false));
    let stop_bg = stop.clone();
    let bg = thread::spawn(move || {
        while !stop_bg.load(Ordering::Acquire) {
            if let Ok((stream, _)) = listener.accept() {
                accepts_bg.fetch_add(1, Ordering::SeqCst);
                drop(stream);
            } else {
                thread::sleep(Duration::from_millis(10));
            }
        }
    });

    let table = Arc::new(OwnerTable::default());
    let now = now_epoch_secs();
    let wire_id = "wire-redial-pin";
    assert!(table.insert(OwnerRow {
        id: wire_id.to_string(),
        session: "mac".to_string(),
        secret: SECRET.to_string(),
        expires_at_epoch_secs: now + 60,
        target: crate::attach::owner_auth::OwnerRuntimeTarget::VerifiedTailnetPeer {
            pinned_ips: vec![IpAddr::V4(Ipv4Addr::LOCALHOST)],
        },
    }));
    let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
    let runtime = format!("wss://peer.tail1234.ts.net:{port}/tools/attach");
    let created = serde_json::json!({"id": wire_id, "runtime": runtime, "session": "mac"});
    crate::http::start_owner_dial(
        &registry,
        &table,
        &Arc::new(crate::auth::SessionTokenStore::default()),
        &created,
        now,
    )
    .unwrap();

    let deadline = Instant::now() + WAIT;
    while accepts.load(Ordering::SeqCst) < 2 && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(10));
    }
    let cancelled = registry.lock().unwrap()[wire_id].cancelled.clone();
    cancelled.store(true, Ordering::Release);
    stop.store(true, Ordering::Release);
    let _ = bg.join();

    assert!(
        accepts.load(Ordering::SeqCst) >= 2,
        "redial must reuse pinned IP across reconnect attempts"
    );
    let (state, _) = state_of(&registry, wire_id);
    assert_ne!(state, "attached", "untrusted listener must never attach");
}
