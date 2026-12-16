//! `oab-computer owner create`: creates an owner grant on this node.
//!
//! Two secrets are read from the terminal with echo off, in this order:
//! 1. The owner passphrase, the second factor set by `oab-computer owner init-passphrase`. The daemon checks it
//!    against its stored hash (`owner_passphrase.rs`) and refuses the grant when it is missing or wrong.
//! 2. The attach secret, minted at the pod (`POST /admin/sessions/{s}/tools-attach` on the runtime). A value the
//!    runtime never issued is refused at the WebSocket upgrade. It becomes the grant's secret.
//!
//! Both are sent to the daemon's owner socket (`owner_socket.rs`), never to `/attach`. The CLI stores nothing.
//! `owner init-passphrase` generates the passphrase, stores only its hash, and prints the passphrase once.

use std::io::{Read, Write};
use std::os::fd::{AsFd, BorrowedFd};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::Duration;

use rustix::termios::{self, LocalModes, OptionalActions, Termios};
use serde_json::{json, Value};

use crate::attach::owner_auth::DEFAULT_PAIRING_CODE_TTL_SECS;
use crate::owner_passphrase;
use crate::owner_socket::{self, DEFAULT_TTL_SECS, PAIRING_CODE_ROUTE, ROUTE};

const USAGE: &str = "usage: oab-computer owner create --runtime wss://HOST[:PORT] --session NAME [--ttl-secs N]\n       oab-computer owner pairing-code create [--session NAME] [--ttl-secs N] [--code-ttl-secs N]\n       oab-computer owner init-passphrase";
const PASSPHRASE_PROMPT: &str = "Owner passphrase (typed without echo): ";
const PROMPT: &str = "Attach secret minted at the pod (typed without echo): ";
const MAX_PASSPHRASE: usize = 1024;
/// Ctrl-C. Signal generation (ISIG) is off, so the byte is read as data instead of killing the process.
/// Canonical mode stays on, so it arrives only after Enter and then cancels the creation.
const CTRL_C: u8 = 0x03;

/// Entry point for `oab-computer owner ...`. Returns the process exit code.
pub fn run(args: &[String]) -> i32 {
    if args == ["init-passphrase"] {
        return init_passphrase();
    }
    if args.first().map(String::as_str) == Some("pairing-code") {
        return run_pairing_code(&args[1..]);
    }
    if args.first().map(String::as_str) != Some("create") {
        eprintln!("{USAGE}");
        return 2;
    }
    let mut runtime = None;
    let mut session = None;
    let mut ttl_secs = DEFAULT_TTL_SECS;
    let mut rest = args[1..].iter();
    while let Some(flag) = rest.next() {
        match (flag.as_str(), rest.next()) {
            ("--runtime", Some(v)) => runtime = Some(v.clone()),
            ("--session", Some(v)) => session = Some(v.clone()),
            ("--ttl-secs", Some(v)) => match v.parse() {
                Ok(n) => ttl_secs = n,
                Err(_) => {
                    eprintln!("--ttl-secs must be a whole number of seconds");
                    return 2;
                }
            },
            _ => {
                eprintln!("{USAGE}");
                return 2;
            }
        }
    }
    let (Some(runtime), Some(session)) = (runtime, session) else {
        eprintln!("{USAGE}");
        return 2;
    };
    let Some(socket) = owner_socket::socket_path() else {
        eprintln!("owner: no home directory to find the owner socket in");
        return 1;
    };
    let stdin = std::io::stdin();
    match create(stdin.as_fd(), &socket, &runtime, &session, ttl_secs) {
        Ok(grant) => {
            println!(
                "owner grant created: id {} session {} runtime {} expires in {} s",
                grant["id"].as_str().unwrap_or(""),
                grant["session"].as_str().unwrap_or(""),
                grant["runtime"].as_str().unwrap_or(""),
                grant["expires_in_secs"].as_u64().unwrap_or(0),
            );
            0
        }
        Err(e) => {
            eprintln!("owner: {e}");
            1
        }
    }
}

/// Read the owner passphrase and the attach secret from `tty`, then ask the daemon at `socket` to create the
/// grant. Returns the daemon's answer. Nothing is sent when either value is empty.
pub(crate) fn create(
    tty: BorrowedFd<'_>,
    socket: &Path,
    runtime: &str,
    session: &str,
    ttl_secs: u64,
) -> Result<Value, String> {
    let passphrase = read_secret(tty, PASSPHRASE_PROMPT)?;
    if passphrase.is_empty() {
        return Err("owner passphrase must not be empty".into());
    }
    let secret = read_secret(tty, PROMPT)?;
    if secret.is_empty() {
        return Err("attach secret must not be empty".into());
    }
    let body = json!({
        "runtime": runtime,
        "session": session,
        "ttl_secs": ttl_secs,
        "secret": secret,
        "passphrase": passphrase,
    })
    .to_string();
    send_to(socket, ROUTE, &body)
}

fn run_pairing_code(args: &[String]) -> i32 {
    if args.first().map(String::as_str) != Some("create") {
        eprintln!("{USAGE}");
        return 2;
    }
    let mut session = None;
    let mut ttl_secs = DEFAULT_TTL_SECS;
    let mut code_ttl_secs = DEFAULT_PAIRING_CODE_TTL_SECS;
    let mut rest = args[1..].iter();
    while let Some(flag) = rest.next() {
        match (flag.as_str(), rest.next()) {
            ("--session", Some(v)) => session = Some(v.clone()),
            ("--ttl-secs", Some(v)) => match v.parse() {
                Ok(n) => ttl_secs = n,
                Err(_) => {
                    eprintln!("--ttl-secs must be a whole number of seconds");
                    return 2;
                }
            },
            ("--code-ttl-secs", Some(v)) => match v.parse() {
                Ok(n) => code_ttl_secs = n,
                Err(_) => {
                    eprintln!("--code-ttl-secs must be a whole number of seconds");
                    return 2;
                }
            },
            _ => {
                eprintln!("{USAGE}");
                return 2;
            }
        }
    }
    let Some(socket) = owner_socket::socket_path() else {
        eprintln!("owner: no home directory to find the owner socket in");
        return 1;
    };
    let stdin = std::io::stdin();
    match create_pairing_code(
        stdin.as_fd(),
        &socket,
        session.as_deref(),
        ttl_secs,
        code_ttl_secs,
    ) {
        Ok(answer) => {
            let code = answer["pairing_code"].as_str().unwrap_or("");
            let expires_in = answer["expires_in_secs"].as_u64().unwrap_or(0);
            let grant_ttl = answer["ttl_secs"].as_u64().unwrap_or(0);
            let session_suffix = answer["session"]
                .as_str()
                .map(|s| format!(" session {s}"))
                .unwrap_or_default();
            println!(
                "owner pairing code created (valid for {expires_in} s, grant ttl {grant_ttl} s{session_suffix}): {code}"
            );
            0
        }
        Err(e) => {
            eprintln!("owner: {e}");
            1
        }
    }
}

/// Read the owner passphrase from `tty`, then ask the daemon at `socket` to create a one-time
/// owner pairing code. Returns the daemon's answer. Nothing is sent when the passphrase is empty.
pub(crate) fn create_pairing_code(
    tty: BorrowedFd<'_>,
    socket: &Path,
    session: Option<&str>,
    ttl_secs: u64,
    code_ttl_secs: u64,
) -> Result<Value, String> {
    let passphrase = read_secret(tty, PASSPHRASE_PROMPT)?;
    if passphrase.is_empty() {
        return Err("owner passphrase must not be empty".into());
    }
    let mut payload = json!({
        "ttl_secs": ttl_secs,
        "code_ttl_secs": code_ttl_secs,
        "passphrase": passphrase,
    });
    if let Some(s) = session {
        payload["session"] = Value::String(s.to_string());
    }
    send_to(socket, PAIRING_CODE_ROUTE, &payload.to_string())
}

/// `owner init-passphrase`: store a new owner passphrase's hash and print the passphrase once.
fn init_passphrase() -> i32 {
    let Some(socket) = owner_socket::socket_path() else {
        eprintln!("owner: no home directory to find the owner passphrase in");
        return 1;
    };
    let Some(path) = owner_passphrase::verifier_path(&socket) else {
        eprintln!("owner: the owner socket path has no directory");
        return 1;
    };
    match owner_passphrase::init(&path) {
        Ok(passphrase) => {
            println!("owner passphrase (shown once, only its hash is stored): {passphrase}");
            0
        }
        Err(e) => {
            eprintln!("owner: {e}");
            1
        }
    }
}

/// Prompt on `tty` and read one line with echo off. The terminal settings are restored when the guard
/// drops, including on error. Refuses input that is not a terminal, so a secret cannot arrive by pipe.
fn read_secret(tty: BorrowedFd<'_>, prompt: &str) -> Result<String, String> {
    if !termios::isatty(tty) {
        return Err("the owner passphrase and attach secret are typed at a terminal; run this from a terminal".into());
    }
    let saved = termios::tcgetattr(tty).map_err(|e| format!("terminal settings: {e}"))?;
    let mut quiet = saved.clone();
    quiet
        .local_modes
        .remove(LocalModes::ECHO | LocalModes::ECHONL | LocalModes::ISIG);
    termios::tcsetattr(tty, OptionalActions::Now, &quiet)
        .map_err(|e| format!("turning echo off: {e}"))?;
    let _restore = Restore { tty, saved };

    write_all(tty, prompt.as_bytes())?;
    let line = read_line(tty)?;
    // Echo was off, so the Enter key did not move the cursor. Do it here.
    write_all(tty, b"\n")?;
    Ok(line)
}

/// Puts the terminal settings back when dropped.
struct Restore<'a> {
    tty: BorrowedFd<'a>,
    saved: Termios,
}

impl Drop for Restore<'_> {
    fn drop(&mut self) {
        let _ = termios::tcsetattr(self.tty, OptionalActions::Now, &self.saved);
    }
}

fn read_line(tty: BorrowedFd<'_>) -> Result<String, String> {
    let mut line = Vec::new();
    let mut byte = [0u8; 1];
    loop {
        let n =
            rustix::io::read(tty, &mut byte).map_err(|e| format!("reading attach secret: {e}"))?;
        if n == 0 || byte[0] == b'\n' {
            break;
        }
        if byte[0] == CTRL_C {
            return Err("cancelled".into());
        }
        if line.len() >= MAX_PASSPHRASE {
            return Err("attach secret is too long".into());
        }
        line.push(byte[0]);
    }
    if line.last() == Some(&b'\r') {
        line.pop();
    }
    String::from_utf8(line).map_err(|_| "attach secret must be UTF-8".into())
}

fn write_all(tty: BorrowedFd<'_>, mut bytes: &[u8]) -> Result<(), String> {
    while !bytes.is_empty() {
        let n = rustix::io::write(tty, bytes).map_err(|e| format!("writing the terminal: {e}"))?;
        bytes = &bytes[n..];
    }
    Ok(())
}

/// POST the body to the owner socket. A 201 returns the grant. Any other answer returns the daemon's
/// error text. The body (which holds the attach secret) is never printed.
fn send_to(socket: &Path, route: &str, body: &str) -> Result<Value, String> {
    let mut conn = UnixStream::connect(socket).map_err(|e| {
        format!(
            "no owner socket at {} ({e}); is the daemon running?",
            socket.display()
        )
    })?;
    conn.set_read_timeout(Some(Duration::from_secs(10)))
        .map_err(|e| format!("socket: {e}"))?;
    let request = format!(
        "POST {route} HTTP/1.1\r\nHost: owner-socket\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    conn.write_all(request.as_bytes())
        .map_err(|e| format!("sending to the daemon: {e}"))?;
    let mut raw = Vec::new();
    conn.read_to_end(&mut raw)
        .map_err(|e| format!("reading the daemon's answer: {e}"))?;
    let text = String::from_utf8_lossy(&raw);
    let status: u16 = text
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    let answer: Value = text
        .split_once("\r\n\r\n")
        .and_then(|(_, b)| serde_json::from_str(b).ok())
        .unwrap_or(Value::Null);
    if status == 201 {
        Ok(answer)
    } else {
        Err(answer["error"]
            .as_str()
            .map(str::to_string)
            .unwrap_or_else(|| format!("the daemon answered {status}")))
    }
}
