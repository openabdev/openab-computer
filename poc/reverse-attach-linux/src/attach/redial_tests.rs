//! Idle redial and jittered redial ( step 7, plan §5). The silence limit is the
//! `inbound_idle` of the merged `serve_socket` (the Switchboard mechanism of #255); these tests turn it on for a
//! grant dial. Real sockets to a fake runtime with millisecond timers: a silent peer is dropped
//! at the idle limit and redialled inside the jitter window, and a
//! runtime that pings during the redial after expiry gets no dial. The production
//! `dial_loop` is the client.

use std::collections::HashMap;
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tungstenite::{Message, WebSocket};

use super::*;

const GRANT: &str = "grant-redial-test";

/// What a fake runtime does with each accepted connection.
type Behaviour = fn(WebSocket<TcpStream>);

/// Completes the handshake, then says nothing and keeps the socket open.
fn silent(ws: WebSocket<TcpStream>) {
    let _held = ws;
    thread::sleep(Duration::from_secs(60));
}

/// Sends a ping, then closes with 1000 (a retryable close).
fn ping_then_close(mut ws: WebSocket<TcpStream>) {
    let _ = ws.send(Message::Ping(Vec::new()));
    let _ = ws.close(None);
    let _ = ws.flush();
    // Keep reading until the peer finishes the close handshake.
    let _ = ws.read();
}

/// Accepts connections until `stop` is set. Each accept time is recorded, and
/// each connection runs `behaviour` on its own thread.
fn runtime(behaviour: Behaviour) -> (u16, Arc<Mutex<Vec<SystemTime>>>, Arc<AtomicBool>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    listener.set_nonblocking(true).unwrap();
    let accepts = Arc::new(Mutex::new(Vec::new()));
    let stop = Arc::new(AtomicBool::new(false));
    let (seen, halt) = (accepts.clone(), stop.clone());
    thread::spawn(move || {
        while !halt.load(Ordering::Acquire) {
            match listener.accept() {
                Ok((stream, _)) => {
                    stream.set_nonblocking(false).unwrap();
                    let Ok(ws) = tungstenite::accept(stream) else {
                        continue;
                    };
                    seen.lock().unwrap().push(SystemTime::now());
                    thread::spawn(move || behaviour(ws));
                }
                Err(_) => thread::sleep(Duration::from_millis(10)),
            }
        }
    });
    (port, accepts, stop)
}

/// Starts `dial_loop` for one grant that expires at `deadline_epoch_secs`.
fn start(
    port: u16,
    deadline_epoch_secs: u64,
    tuning: DialTuning,
) -> (Registry, Arc<AtomicBool>, thread::JoinHandle<()>) {
    let runtime = format!("ws://127.0.0.1:{port}");
    let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
    let cancelled = Arc::new(AtomicBool::new(false));
    registry.lock().unwrap().insert(
        GRANT.to_string(),
        GrantInfo {
            id: GRANT.to_string(),
            runtime: runtime.clone(),
            session: "s1".to_string(),
            computer_id: Some("test-comp".to_string()),
            profile: "owner".to_string(),
            requested_profile: "owner".to_string(),
            warning: None,
            principal: "a@b".to_string(),
            state: "dialing".to_string(),
            ended: None,
            expires_at_epoch_secs: deadline_epoch_secs,
            cancelled: cancelled.clone(),
            reconnect_attempts: 0,
            last_connected_at: None,
            redial_in_secs: None,
            secret: "s".to_string(),
            capability_store: None,
        },
    );
    let grant = DialGrant {
        runtime,
        session: "s1".to_string(),
        computer_id: None,
        secret: "s".to_string(),
        profile: "owner".to_string(),
        deadline_epoch_secs,
        registry: registry.clone(),
        grant_id: GRANT.to_string(),
        cancelled: cancelled.clone(),
        tuning,
        owner: None,
    };
    let handle = thread::spawn(move || dial_loop(grant));
    (registry, cancelled, handle)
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

#[test]
fn redial_delay_is_between_half_and_all_of_the_backoff() {
    let one = Duration::from_secs(1);
    assert_eq!(redial_delay(one, 0.0), Duration::from_millis(500));
    assert_eq!(redial_delay(one, 0.5), Duration::from_millis(750));
    assert_eq!(redial_delay(one, 1.0), one);
    for _ in 0..1000 {
        let wait = redial_delay(Duration::from_secs(8), jitter_unit());
        assert!(
            wait >= Duration::from_secs(4) && wait <= Duration::from_secs(8),
            "{wait:?} outside [4 s, 8 s]"
        );
    }
}

/// A silent peer is dropped at the inbound-idle limit, and the redial lands
/// inside the jitter window after that. The first backoff is 1 s, so the redial
/// comes between 0.5 s and 1 s after the drop (plus the read poll that notices
/// the silence). Nothing dials before the deadline.
#[test]
fn a_silent_runtime_is_dropped_at_the_inbound_idle_limit_and_redialled_in_the_jitter_window() {
    let (port, accepts, stop) = runtime(silent);
    let tuning = DialTuning {
        keepalive: None,
        stable_after: Duration::from_secs(60),
        idle_read_poll: IDLE_READ_POLL,
        inbound_idle: Some(Duration::from_millis(300)),
        ..DialTuning::default()
    };
    let (_registry, cancelled, handle) = start(port, now_epoch_secs() + 30, tuning);
    let redialled = wait_until(Duration::from_secs(6), || {
        accepts.lock().unwrap().len() >= 2
    });
    assert!(redialled, "no redial after the peer went silent");
    let a = accepts.lock().unwrap().clone();
    let gap = a[1].duration_since(a[0]).unwrap();
    // 300 ms to the idle limit (the read timeout is capped at what is left of it), then 0.5-1 s of backoff.
    assert!(
        gap >= Duration::from_millis(750) && gap <= Duration::from_millis(1800),
        "redial gap {gap:?} outside the idle-limit + jitter window"
    );
    cancelled.store(true, Ordering::Release);
    stop.store(true, Ordering::Release);
    handle.join().unwrap();
}

/// The grant expires during the redial backoff. A runtime that pings and closes
/// on every connection still gets no dial at or after expiry, and the loop ends
/// with the grant's reason.
#[test]
fn no_redial_after_the_grant_expires_even_when_the_runtime_pings() {
    let (port, accepts, stop) = runtime(ping_then_close);
    let deadline_epoch_secs = now_epoch_secs() + 2;
    let (registry, _cancelled, handle) = start(port, deadline_epoch_secs, DialTuning::default());
    let ended = wait_until(Duration::from_secs(8), || handle.is_finished());
    assert!(ended, "the dial loop did not end at the grant deadline");
    handle.join().unwrap();
    stop.store(true, Ordering::Release);

    let expiry = UNIX_EPOCH + Duration::from_secs(deadline_epoch_secs);
    let dials = accepts.lock().unwrap().clone();
    assert!(
        !dials.is_empty(),
        "the first dial should have reached the runtime"
    );
    // Half a second of slack: a dial that starts just before expiry may be accepted just after it.
    let slack = Duration::from_millis(500);
    assert!(
        dials.iter().all(|t| *t < expiry + slack),
        "dialled after expiry: {dials:?} vs {expiry:?}"
    );
    let ended_reason = registry
        .lock()
        .unwrap()
        .get(GRANT)
        .and_then(|g| g.ended.clone());
    assert_eq!(ended_reason.as_deref(), Some("deadline"));
}

#[test]
fn network_outage_recovers_automatically_with_backoff_and_clean_shutdown() {
    use serde_json::json;
    use std::sync::atomic::AtomicBool;
    use tungstenite::Message;

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    listener.set_nonblocking(true).unwrap();

    let accepting = Arc::new(AtomicBool::new(true));
    let drop_active = Arc::new(AtomicBool::new(false));
    let stop_server = Arc::new(AtomicBool::new(false));
    let rejected = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let echo_replies = Arc::new(Mutex::new(Vec::<String>::new()));

    let srv_accepting = accepting.clone();
    let srv_drop = drop_active.clone();
    let srv_stop = stop_server.clone();
    let srv_rejected = rejected.clone();
    let srv_replies = echo_replies.clone();

    let srv_handle = thread::spawn(move || {
        let mut session_idx = 0usize;
        while !srv_stop.load(Ordering::Acquire) {
            match listener.accept() {
                Ok((stream, _)) => {
                    if !srv_accepting.load(Ordering::Acquire) {
                        srv_rejected.fetch_add(1, Ordering::AcqRel);
                        drop(stream);
                        continue;
                    }
                    stream.set_nonblocking(false).unwrap();
                    let Ok(mut ws) = tungstenite::accept(stream) else {
                        continue;
                    };
                    session_idx += 1;
                    let idx = session_idx;
                    let _ = ws.send(Message::Text(
                        json!({"jsonrpc":"2.0","id":idx,"method":"initialize","params":{}})
                            .to_string(),
                    ));
                    // Read the initialize reply for this session.
                    let _ = ws.get_ref();
                    let read_deadline = Instant::now() + Duration::from_secs(3);
                    while Instant::now() < read_deadline {
                        if let Ok(Message::Text(txt)) = ws.read() {
                            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&txt) {
                                if v["id"].as_u64() == Some(idx as u64)
                                    && v["result"]["protocolVersion"].is_string()
                                {
                                    srv_replies.lock().unwrap().push(format!("outage-s{idx}"));
                                    break;
                                }
                            }
                        }
                    }
                    // On session 1, wait until drop_active flips, then drop the socket abruptly.
                    if idx == 1 {
                        while !srv_drop.load(Ordering::Acquire) && !srv_stop.load(Ordering::Acquire)
                        {
                            thread::sleep(Duration::from_millis(20));
                        }
                    } else {
                        while !srv_stop.load(Ordering::Acquire) {
                            thread::sleep(Duration::from_millis(20));
                        }
                    }
                    drop(ws);
                }
                Err(_) => thread::sleep(Duration::from_millis(15)),
            }
        }
    });

    let (registry, cancelled, handle) = start(
        port,
        now_epoch_secs() + 60,
        DialTuning {
            keepalive: None,
            inbound_idle: None,
            ..DialTuning::default()
        },
    );

    assert!(wait_until(Duration::from_secs(4), || {
        echo_replies.lock().unwrap().as_slice() == ["outage-s1"]
    }));
    {
        let map = registry.lock().unwrap();
        let g = map.get(GRANT).unwrap();
        assert_eq!(g.state, "attached");
        assert_eq!(g.reconnect_attempts, 0);
        assert!(g.last_connected_at.is_some());
    }

    // Trigger simulated network outage: drop active socket and refuse new connections.
    accepting.store(false, Ordering::Release);
    drop_active.store(true, Ordering::Release);
    assert!(wait_until(Duration::from_secs(6), || {
        rejected.load(Ordering::Acquire) >= 1
    }));
    {
        let map = registry.lock().unwrap();
        let g = map.get(GRANT).unwrap();
        assert_eq!(g.state, "redialing");
        assert!(g.reconnect_attempts >= 1);
    }

    // Restore network and verify automatic recovery without human intervention.
    accepting.store(true, Ordering::Release);
    assert!(wait_until(Duration::from_secs(8), || {
        echo_replies
            .lock()
            .unwrap()
            .iter()
            .any(|s| s == "outage-s2")
    }));
    {
        let map = registry.lock().unwrap();
        let g = map.get(GRANT).unwrap();
        assert_eq!(g.state, "attached");
        assert_eq!(g.reconnect_attempts, 0);
    }

    // Normal shutdown must stop cleanly without spawning a reconnect loop.
    let count_before_stop = echo_replies.lock().unwrap().len();
    cancelled.store(true, Ordering::Release);
    assert!(wait_until(Duration::from_secs(4), || handle.is_finished()));
    handle.join().unwrap();
    thread::sleep(Duration::from_millis(250));
    assert_eq!(echo_replies.lock().unwrap().len(), count_before_stop);

    stop_server.store(true, Ordering::Release);
    srv_handle.join().unwrap();
}

#[test]
fn blackholed_half_open_socket_recovers_via_idle_redial() {
    use serde_json::json;
    use std::sync::atomic::AtomicBool;
    use tungstenite::Message;

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    listener.set_nonblocking(true).unwrap();

    let stop_server = Arc::new(AtomicBool::new(false));
    let echo_replies = Arc::new(Mutex::new(Vec::<String>::new()));

    let srv_stop = stop_server.clone();
    let srv_replies = echo_replies.clone();

    let srv_handle = thread::spawn(move || {
        let mut session_idx = 0usize;
        // Holds half-open session sockets without closing or sending FIN/RST until test teardown.
        let mut held_sockets = Vec::new();
        while !srv_stop.load(Ordering::Acquire) {
            match listener.accept() {
                Ok((stream, _)) => {
                    stream.set_nonblocking(false).unwrap();
                    let Ok(mut ws) = tungstenite::accept(stream) else {
                        continue;
                    };
                    session_idx += 1;
                    let idx = session_idx;
                    let _ = ws.send(Message::Text(
                        json!({"jsonrpc":"2.0","id":idx,"method":"initialize","params":{}})
                            .to_string(),
                    ));
                    let read_deadline = Instant::now() + Duration::from_secs(3);
                    while Instant::now() < read_deadline {
                        if let Ok(Message::Text(txt)) = ws.read() {
                            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&txt) {
                                if v["id"].as_u64() == Some(idx as u64)
                                    && v["result"]["protocolVersion"].is_string()
                                {
                                    srv_replies
                                        .lock()
                                        .unwrap()
                                        .push(format!("blackhole-s{idx}"));
                                    break;
                                }
                            }
                        }
                    }
                    // On session 1, silently blackhole the socket without closing or responding to pings.
                    held_sockets.push(ws);
                }
                Err(_) => thread::sleep(Duration::from_millis(15)),
            }
        }
    });

    let (registry, cancelled, handle) = start(
        port,
        now_epoch_secs() + 60,
        DialTuning {
            keepalive: Some(Duration::from_millis(80)),
            inbound_idle: Some(Duration::from_millis(350)),
            ..DialTuning::default()
        },
    );

    assert!(wait_until(Duration::from_secs(4), || {
        echo_replies.lock().unwrap().as_slice() == ["blackhole-s1"]
    }));
    // Never closes session 1's socket; client must detect silence via inbound_idle and redial.
    assert!(wait_until(Duration::from_secs(6), || {
        echo_replies
            .lock()
            .unwrap()
            .iter()
            .any(|s| s == "blackhole-s2")
    }));
    {
        let map = registry.lock().unwrap();
        let g = map.get(GRANT).unwrap();
        assert_eq!(g.state, "attached");
        assert_eq!(g.reconnect_attempts, 0);
        assert!(g.last_connected_at.is_some());
    }

    cancelled.store(true, Ordering::Release);
    assert!(wait_until(Duration::from_secs(4), || handle.is_finished()));
    handle.join().unwrap();

    stop_server.store(true, Ordering::Release);
    srv_handle.join().unwrap();
}
