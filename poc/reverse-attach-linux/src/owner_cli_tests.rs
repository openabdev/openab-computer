//! `oab-computer owner create` against the owner socket it calls.
//!
//! The terminal is a real pty pair. A pipe-driven pty helper writes each secret only after its prompt
//! has appeared, and echo is checked against what the terminal actually sent back.
use std::fs;
use std::os::fd::{AsFd, OwnedFd};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use rustix::fs::{Mode, OFlags};
use rustix::pty::{grantpt, openpt, ptsname, unlockpt, OpenptFlags};
use serde_json::Value;

use crate::attach::now_epoch_secs;
use crate::attach::owner_auth::RUNTIME_REFUSED;
use crate::attach::owner_table::OwnerTable;
use crate::owner_cli;
use crate::owner_passphrase;
use crate::owner_socket::serve_at;

const RUNTIME: &str = "wss://127.0.0.1:9443";
const ATTACH_SECRET: &str = "attach secret from the pod";
const PASSPHRASE_PROMPT: &str = "Owner passphrase (typed without echo)";
const ATTACH_PROMPT: &str = "Attach secret minted at the pod";

/// A fresh directory for one test, so each socket path is its own.
fn scratch(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("oab-owner-{}-{tag}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    dir
}

fn socket_in(dir: &Path) -> PathBuf {
    dir.join("oab-computer/owner.sock")
}

/// Store a passphrase verifier beside the socket and return the passphrase. The value is only used by the test.
fn passphrase_in(dir: &Path) -> String {
    owner_passphrase::init(&dir.join("oab-computer/owner.passphrase")).unwrap()
}

/// A pty pair: the master is driven by the test, the slave is the terminal the CLI reads.
fn pty() -> (OwnedFd, OwnedFd) {
    let master = openpt(OpenptFlags::RDWR | OpenptFlags::NOCTTY).unwrap();
    grantpt(&master).unwrap();
    unlockpt(&master).unwrap();
    let name = ptsname(&master, Vec::new()).unwrap();
    let slave = rustix::fs::open(
        name.to_str().unwrap(),
        OFlags::RDWR | OFlags::NOCTTY,
        Mode::empty(),
    )
    .unwrap();
    (master, slave)
}

/// Wait until `needle` has appeared in what the terminal sent back, or until the CLI has finished
/// (it may refuse before asking the next question).
fn wait_for(output: &Mutex<Vec<u8>>, finished: &AtomicBool, needle: &str) {
    let deadline = Instant::now() + Duration::from_secs(10);
    while !String::from_utf8_lossy(&output.lock().unwrap()).contains(needle)
        && !finished.load(Ordering::SeqCst)
    {
        assert!(
            Instant::now() < deadline,
            "no {needle:?} prompt on the terminal"
        );
        thread::sleep(Duration::from_millis(10));
    }
}

fn type_line(master: &OwnedFd, text: &str) {
    let line = format!("{text}\n");
    let mut bytes = line.as_bytes();
    while !bytes.is_empty() {
        let n = rustix::io::write(master, bytes).unwrap();
        bytes = &bytes[n..];
    }
}

/// Run `owner_cli::create` with the slave as its terminal. The pty helper answers the owner passphrase
/// prompt with `owner_pass`, then the attach secret prompt with `attach`. Returns the CLI's result and
/// everything the terminal sent back.
fn drive(
    socket: &Path,
    runtime: &str,
    owner_pass: &str,
    attach: &str,
    ttl_secs: u64,
) -> (Result<Value, String>, String) {
    let (master, slave) = pty();
    let output = Arc::new(Mutex::new(Vec::<u8>::new()));

    // Reads what the terminal sends back until the slave is closed (EIO).
    let reader_fd = master.try_clone().unwrap();
    let sink = output.clone();
    let reader = thread::spawn(move || {
        let mut chunk = [0u8; 256];
        while let Ok(n) = rustix::io::read(&reader_fd, &mut chunk) {
            if n == 0 {
                break;
            }
            sink.lock().unwrap().extend_from_slice(&chunk[..n]);
        }
    });

    let socket = socket.to_path_buf();
    let runtime = runtime.to_string();
    let finished = Arc::new(AtomicBool::new(false));
    let done = finished.clone();
    let cli = thread::spawn(move || {
        let result = owner_cli::create(slave.as_fd(), &socket, &runtime, "s1", ttl_secs);
        done.store(true, Ordering::SeqCst);
        result
        // `slave` is dropped here, which lets the reader see EIO.
    });

    wait_for(&output, &finished, PASSPHRASE_PROMPT);
    type_line(&master, owner_pass);
    wait_for(&output, &finished, ATTACH_PROMPT);
    if !finished.load(Ordering::SeqCst) {
        type_line(&master, attach);
    }

    let result = cli.join().unwrap();
    reader.join().unwrap();
    let echoed = String::from_utf8_lossy(&output.lock().unwrap()).into_owned();
    (result, echoed)
}

fn table_is_empty(table: &OwnerTable) -> bool {
    table.sweep(u64::MAX).is_empty()
}

#[test]
fn owner_cli_creates_a_grant_after_the_owner_passphrase_and_attach_secret() {
    let dir = scratch("create");
    let pass = passphrase_in(&dir);
    let table = Arc::new(OwnerTable::default());
    serve_at(&socket_in(&dir), table.clone()).unwrap();

    let before = now_epoch_secs();
    let (result, echoed) = drive(&socket_in(&dir), RUNTIME, &pass, ATTACH_SECRET, 3600);

    let grant = result.expect("the correct flow creates a grant");
    let id = grant["id"].as_str().unwrap().to_string();
    assert_eq!(grant["profile"], "owner");
    assert_eq!(grant["session"], "s1");
    assert!(grant.get("secret").is_none(), "the answer carried a secret");

    // The attach secret is the grant's secret, and the row is live for the requested lifetime.
    let row = table
        .lookup(&id, before)
        .expect("the owner row is in the table");
    assert_eq!(row.secret, ATTACH_SECRET);
    assert!(row.expires_at_epoch_secs >= before + 3600);
    assert!(row.expires_at_epoch_secs <= before + 3600 + 5);

    // Echo was off for both prompts: neither typed value was sent back.
    assert!(echoed.contains(PASSPHRASE_PROMPT), "{echoed:?}");
    assert!(echoed.contains(ATTACH_PROMPT), "{echoed:?}");
    assert!(
        !echoed.contains(&pass),
        "the terminal echoed the owner passphrase"
    );
    assert!(
        !echoed.contains(ATTACH_SECRET),
        "the terminal echoed the attach secret"
    );
}

#[test]
fn owner_cli_refuses_a_wrong_owner_passphrase_and_creates_no_row() {
    let dir = scratch("wrong");
    let _pass = passphrase_in(&dir);
    let table = Arc::new(OwnerTable::default());
    serve_at(&socket_in(&dir), table.clone()).unwrap();

    let (result, _) = drive(
        &socket_in(&dir),
        RUNTIME,
        "not the passphrase",
        ATTACH_SECRET,
        3600,
    );

    let err = result.expect_err("a wrong owner passphrase was accepted");
    assert_eq!(err, owner_passphrase::WRONG);
    assert!(table_is_empty(&table), "a wrong passphrase created a row");
}

#[test]
fn owner_cli_refuses_when_no_owner_passphrase_is_set() {
    let dir = scratch("unset");
    let table = Arc::new(OwnerTable::default());
    serve_at(&socket_in(&dir), table.clone()).unwrap();

    let (result, _) = drive(&socket_in(&dir), RUNTIME, "anything", ATTACH_SECRET, 3600);

    let err = result.expect_err("a grant was created with no passphrase set");
    assert_eq!(err, owner_passphrase::NOT_SET);
    assert!(table_is_empty(&table), "an unset passphrase created a row");
}

#[test]
fn owner_cli_refuses_an_empty_owner_passphrase() {
    let dir = scratch("empty-pass");
    let _pass = passphrase_in(&dir);
    let table = Arc::new(OwnerTable::default());
    serve_at(&socket_in(&dir), table.clone()).unwrap();

    let (result, _) = drive(&socket_in(&dir), RUNTIME, "", ATTACH_SECRET, 3600);

    let err = result.expect_err("an empty owner passphrase was accepted");
    assert!(err.contains("owner passphrase must not be empty"), "{err}");
    assert!(table_is_empty(&table), "an empty passphrase created a row");
}

#[test]
fn owner_cli_refuses_an_empty_attach_secret() {
    let dir = scratch("empty");
    let pass = passphrase_in(&dir);
    let table = Arc::new(OwnerTable::default());
    serve_at(&socket_in(&dir), table.clone()).unwrap();

    let (result, _) = drive(&socket_in(&dir), RUNTIME, &pass, "", 3600);

    let err = result.expect_err("an empty attach secret was accepted");
    assert!(err.contains("must not be empty"), "{err}");
    assert!(
        table_is_empty(&table),
        "an empty attach secret created a row"
    );
}

#[test]
fn owner_socket_is_mode_0600_in_a_0700_directory() {
    let dir = scratch("mode");
    serve_at(&socket_in(&dir), Arc::new(OwnerTable::default())).unwrap();

    let sock = fs::metadata(socket_in(&dir)).unwrap();
    assert!(
        std::os::unix::fs::FileTypeExt::is_socket(&sock.file_type()),
        "owner.sock is not a socket"
    );
    assert_eq!(sock.permissions().mode() & 0o777, 0o600);
    let parent = fs::metadata(socket_in(&dir).parent().unwrap()).unwrap();
    assert_eq!(parent.permissions().mode() & 0o777, 0o700);
}

#[test]
fn owner_cli_refuses_a_plain_ws_runtime() {
    let dir = scratch("ws");
    let pass = passphrase_in(&dir);
    let table = Arc::new(OwnerTable::default());
    serve_at(&socket_in(&dir), table.clone()).unwrap();

    // The route checks the runtime after the passphrase arrives, so the refusal comes through the same flow.
    let (result, _) = drive(
        &socket_in(&dir),
        "ws://127.0.0.1:9443",
        &pass,
        ATTACH_SECRET,
        3600,
    );

    let err = result.expect_err("a ws:// owner runtime was accepted");
    assert_eq!(err, RUNTIME_REFUSED);
    assert!(table_is_empty(&table), "a refused runtime created a row");
}

#[test]
fn owner_cli_pairing_code_create_prompts_without_echo_and_creates_code() {
    let dir = scratch("pairing-cli");
    let pass = passphrase_in(&dir);
    let table = Arc::new(OwnerTable::default());
    let pairing = Arc::new(crate::attach::owner_auth::PairingCodeTable::default());
    crate::owner_socket::serve_at_with_pairing(&socket_in(&dir), table, pairing.clone()).unwrap();

    let (master, slave) = pty();
    let output = Arc::new(Mutex::new(Vec::<u8>::new()));
    let reader_fd = master.try_clone().unwrap();
    let sink = output.clone();
    let reader = thread::spawn(move || {
        let mut chunk = [0u8; 256];
        while let Ok(n) = rustix::io::read(&reader_fd, &mut chunk) {
            if n == 0 {
                break;
            }
            sink.lock().unwrap().extend_from_slice(&chunk[..n]);
        }
    });

    let socket = socket_in(&dir);
    let finished = Arc::new(AtomicBool::new(false));
    let done = finished.clone();
    let cli = thread::spawn(move || {
        let result =
            owner_cli::create_pairing_code(slave.as_fd(), &socket, Some("b5-agy"), 7200, 600);
        done.store(true, Ordering::SeqCst);
        result
    });

    wait_for(&output, &finished, PASSPHRASE_PROMPT);
    type_line(&master, &pass);
    let answer = cli.join().unwrap().unwrap();
    let _ = reader.join();

    let terminal_text = String::from_utf8_lossy(&output.lock().unwrap()).to_string();
    assert!(
        !terminal_text.contains(&pass),
        "passphrase echoed on terminal: {terminal_text}"
    );
    let code = answer["pairing_code"].as_str().unwrap();
    assert!(code.starts_with("oabp_"), "got {code}");
    assert_eq!(answer["ttl_secs"], 7200);
    assert_eq!(answer["expires_in_secs"], 600);
    assert_eq!(answer["session"], "b5-agy");

    let guard = pairing
        .begin_redeem(code, "b5-agy", now_epoch_secs())
        .unwrap();
    guard.consume();
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn owner_cli_pairing_code_rejects_bad_flags_with_exit_2() {
    let args = |items: &[&str]| items.iter().map(|s| (*s).to_string()).collect::<Vec<_>>();
    assert_eq!(owner_cli::run(&args(&["pairing-code"])), 2);
    assert_eq!(owner_cli::run(&args(&["pairing-code", "unknown"])), 2);
    assert_eq!(
        owner_cli::run(&args(&["pairing-code", "create", "--ttl-secs", "nope"])),
        2
    );
    assert_eq!(
        owner_cli::run(&args(&[
            "pairing-code",
            "create",
            "--code-ttl-secs",
            "nope"
        ])),
        2
    );
    assert_eq!(
        owner_cli::run(&args(&["pairing-code", "create", "--bogus", "1"])),
        2
    );
}
