//! A call in flight when its grant is revoked. The call's job is taken from
//! `spawn_call_on` by the test instead of running on its own thread, so the test decides when the job runs
//! relative to the revoke. Nothing sleeps.

use super::*;
use serde_json::json;
use std::sync::mpsc;
use std::sync::Mutex;

fn sys_info_call(id: i64) -> String {
    json!({"jsonrpc": "2.0", "id": id, "method": "tools/call",
           "params": {"name": "sys_info", "arguments": {}}})
    .to_string()
}

/// Start one call with its job held by the test. The job runs when the test calls it.
fn held_call(calls: &Calls) -> Mutex<Vec<CallJob>> {
    let held: Mutex<Vec<CallJob>> = Mutex::new(Vec::new());
    spawn_call_on(sys_info_call(2), calls, |job| {
        held.lock().unwrap().push(job);
        Ok(())
    });
    held
}

/// The revoke reaches the socket's calls (CancelOnDrop does this when serve_socket exits). The call that was in
/// flight then finishes: its reply is computed, but it must not be queued for the socket.
#[test]
fn a_reply_computed_after_the_revoke_is_not_sent() {
    let (replies, outbox) = mpsc::channel::<String>();
    let cancel = Arc::new(AtomicBool::new(false));
    let in_flight = Arc::new(AtomicUsize::new(0));
    let calls = Calls {
        profile: "owner",
        replies: &replies,
        cancel: &cancel,
        in_flight: &in_flight,
    };
    let held = held_call(&calls);
    assert_eq!(
        in_flight.load(Ordering::Acquire),
        1,
        "the call is in flight"
    );

    cancel.store(true, Ordering::Release);
    let job = held.lock().unwrap().pop().expect("the call's job");
    job();

    assert!(
        outbox.try_recv().is_err(),
        "a reply computed after the revoke was queued for the socket"
    );
    assert_eq!(
        in_flight.load(Ordering::Acquire),
        0,
        "the call stopped counting"
    );
}

/// The control: the same call with no revoke queues its reply.
#[test]
fn a_reply_computed_before_the_revoke_is_sent() {
    let (replies, outbox) = mpsc::channel::<String>();
    let cancel = Arc::new(AtomicBool::new(false));
    let in_flight = Arc::new(AtomicUsize::new(0));
    let calls = Calls {
        profile: "owner",
        replies: &replies,
        cancel: &cancel,
        in_flight: &in_flight,
    };
    let held = held_call(&calls);

    let job = held.lock().unwrap().pop().expect("the call's job");
    job();

    let reply = outbox.try_recv().expect("the reply was queued");
    assert!(reply.contains("\"id\":2"), "{reply}");
    assert_eq!(in_flight.load(Ordering::Acquire), 0);
}
