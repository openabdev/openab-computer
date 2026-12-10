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
            profile: "owner".to_string(),
            requested_profile: "owner".to_string(),
            warning: None,
            principal: "a@b".to_string(),
            state: "dialing".to_string(),
            ended: None,
            expires_at_epoch_secs: deadline_epoch_secs,
            cancelled: cancelled.clone(),
            secret: "s".to_string(),
        },
    );
    let grant = DialGrant {
        runtime,
        session: "s1".to_string(),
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
