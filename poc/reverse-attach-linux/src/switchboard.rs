//! Outbound-only switchboard mode. Unlike a reverse-attach grant, this is an
//! operator-configured connection for the life of the process. There is no
//! local HTTP control plane or per-session credential mint.

use std::ffi::OsString;
use std::fs::File;
use std::io::Read;
use std::net::IpAddr;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tungstenite::http::Uri;
use tungstenite::Error;

use crate::attach::client::{
    build_ws_request, dial_with_timeout, handshake_status, serve_socket, DialError, DialTuning,
    SocketEnd,
};
use crate::attach::Disposition;
use crate::mcp::{resolve_requested_profile, DEFAULT_PROFILE, PROFILE_REJECTION, UPSTREAMS};

const MAX_SECRET_BYTES: usize = 4096;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(8);
#[derive(Clone, Copy)]
struct RetryPolicy {
    auth_delay: Duration,
    stable_after: Duration,
}

impl Default for RetryPolicy {
    fn default() -> Self {
        Self {
            auth_delay: Duration::from_secs(300),
            stable_after: Duration::from_secs(60),
        }
    }
}

impl RetryPolicy {
    fn auth_delay_for(self, status: u16) -> Option<Duration> {
        matches!(status, 401 | 403).then_some(self.auth_delay)
    }

    fn after_attachment(self, backoff: u64, uptime: Duration) -> u64 {
        if uptime >= self.stable_after {
            1
        } else {
            backoff
        }
    }
}

pub(crate) const TERMINAL_EXIT: i32 = 78;

pub(crate) struct Config {
    url: String,
    secret_file: PathBuf,
    profile: &'static str,
}

impl Config {
    pub(crate) fn parse(args: &[OsString]) -> Result<Option<Self>, &'static str> {
        // The Linux daemon historically starts with no arguments. Reject
        // unexpected arguments rather than running HTTP on a misspelled flag.
        if args.is_empty() {
            return Ok(None);
        }
        let mut url = None;
        let mut secret_file = None;
        let mut profile = None;
        let mut args = args.iter();
        while let Some(arg) = args.next() {
            match arg.to_str() {
                Some("--switchboard") if url.is_none() => {
                    let value = args
                        .next()
                        .and_then(|a| a.to_str())
                        .ok_or("--switchboard needs a URL")?;
                    url = Some(validate_url(value)?);
                }
                Some("--switchboard-secret-file") if secret_file.is_none() => {
                    let path = args
                        .next()
                        .filter(|a| !a.is_empty() && !a.to_string_lossy().starts_with("--"))
                        .ok_or("--switchboard-secret-file needs a path")?;
                    secret_file = Some(PathBuf::from(path));
                }
                Some("--switchboard-profile") if profile.is_none() => {
                    let value = args
                        .next()
                        .and_then(|a| a.to_str())
                        .ok_or(PROFILE_REJECTION)?;
                    profile = Some(resolve_requested_profile(value).ok_or(PROFILE_REJECTION)?);
                }
                _ => return Err("unknown or repeated switchboard option"),
            }
        }
        let url = url.ok_or("--switchboard is required with switchboard options")?;
        let secret_file = secret_file.ok_or("--switchboard requires --switchboard-secret-file")?;
        // Missing secret file (or dangling symlink) at startup is retried at runtime;
        // any other open/permission/format error fails fast with exit 2.
        match read_secret(&secret_file) {
            Ok(_) | Err(SecretReadError::NotFound(_)) => {}
            Err(SecretReadError::Invalid(msg)) => return Err(msg),
        }
        let profile = profile.map_or(DEFAULT_PROFILE, |resolved| {
            if let Some(warning) = resolved.warning {
                eprintln!("switchboard: {warning}");
            }
            resolved.profile
        });
        Ok(Some(Self {
            url,
            secret_file,
            profile,
        }))
    }
}

fn validate_url(value: &str) -> Result<String, &'static str> {
    const INVALID: &str = "--switchboard needs a ws:// or wss:// URL ending in /vm/attach (no user info, query or fragment)";
    if value.contains(['#', '?']) {
        return Err(INVALID);
    }
    let uri: Uri = value.parse().map_err(|_| INVALID)?;
    let host = uri.host().ok_or(INVALID)?;
    let authority = uri.authority().ok_or(INVALID)?;
    if authority.as_str().contains('@') || !uri.path().ends_with("/vm/attach") {
        return Err(INVALID);
    }
    let scheme = uri.scheme_str().ok_or(INVALID)?;
    if scheme.eq_ignore_ascii_case("wss") {
        Ok(format!("wss://{}{}", authority.as_str(), uri.path()))
    } else if scheme.eq_ignore_ascii_case("ws") {
        // Do not resolve a plaintext hostname: even localhost must stay loopback.
        if host.eq_ignore_ascii_case("localhost") {
            let port = uri
                .port()
                .map_or_else(String::new, |p| format!(":{}", p.as_u16()));
            Ok(format!("ws://127.0.0.1{port}{}", uri.path()))
        } else if host
            .trim_matches(['[', ']'])
            .parse::<IpAddr>()
            .is_ok_and(|ip| ip.is_loopback())
        {
            Ok(format!("ws://{}{}", authority.as_str(), uri.path()))
        } else {
            Err("--switchboard: ws:// is only allowed on loopback; use wss://")
        }
    } else {
        Err(INVALID)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SecretReadError {
    NotFound(&'static str),
    Invalid(&'static str),
}

impl SecretReadError {
    fn message(self) -> &'static str {
        match self {
            Self::NotFound(m) | Self::Invalid(m) => m,
        }
    }
}

fn read_secret(path: &Path) -> Result<String, SecretReadError> {
    // Inspect the same descriptor we read. Nonblocking open prevents a
    // misconfigured FIFO from hanging startup before we can reject it.
    use std::os::unix::fs::OpenOptionsExt;
    let file: File = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(rustix::fs::OFlags::NONBLOCK.bits() as i32)
        .open(path)
        .map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                SecretReadError::NotFound("switchboard: secret file not found")
            } else {
                SecretReadError::Invalid("switchboard: cannot open secret file")
            }
        })?;
    let meta = file
        .metadata()
        .map_err(|_| SecretReadError::Invalid("switchboard: cannot inspect secret file"))?;
    if !meta.is_file() || meta.permissions().mode() & 0o077 != 0 {
        return Err(SecretReadError::Invalid(
            "switchboard: secret file must be a regular private file (chmod 600)",
        ));
    }
    let mut text = String::new();
    file.take((MAX_SECRET_BYTES + 1) as u64)
        .read_to_string(&mut text)
        .map_err(|_| SecretReadError::Invalid("switchboard: cannot read secret file"))?;
    let secret = text.trim();
    if text.len() > MAX_SECRET_BYTES
        || secret.is_empty()
        || !secret.bytes().all(|b| b.is_ascii_graphic())
    {
        return Err(SecretReadError::Invalid(
            "switchboard: invalid secret file contents",
        ));
    }
    Ok(secret.to_string())
}

fn switchboard_close(code: u16) -> Disposition {
    match code {
        4002 => Disposition::Stop("replaced by another daemon".into()),
        4003 => Disposition::Stop("secret revoked or rotated".into()),
        _ => Disposition::Redial,
    }
}

fn next_retry_wait(backoff: &mut u64) -> Duration {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .subsec_nanos();
    let (delay, next) = next_delay(*backoff, nanos % 401);
    *backoff = next;
    delay
}

fn next_delay(seconds: u64, jitter: u32) -> (Duration, u64) {
    (
        Duration::from_millis(seconds * (800 + u64::from(jitter))),
        (seconds * 2).min(60),
    )
}

fn terminal_cleanup() {
    // The watchdog uses the same non-restarting status even if teardown stalls.
    crate::sigstop::start_exit_watchdog(TERMINAL_EXIT);
    crate::jobs::stop_all();
    crate::sigstop::stop_all();
}

pub(crate) fn run(config: Config) -> i32 {
    run_with_retry_policy(config, RetryPolicy::default())
}

fn run_with_retry_policy(config: Config, retry: RetryPolicy) -> i32 {
    if config.profile == "owner" {
        crate::platform::linux::seat::warm_up(crate::platform::linux::wlroots::seat_command);
        let ups = crate::backend::build_for_daemon(&crate::backend::EnvIn::from_env());
        if let Ok(mut store) = UPSTREAMS.lock() {
            *store = ups;
        }
    }
    let never_cancelled = AtomicBool::new(false);
    let tuning = DialTuning {
        inbound_idle: Some(Duration::from_secs(75)),
        max_calls: Some(16),
        ..DialTuning::default()
    };
    // Calls that are still unwinding after a redial count against the limit too.
    let in_flight = Arc::new(AtomicUsize::new(0));
    let mut backoff = 1;
    let mut reconnect_attempts: u32 = 0;
    eprintln!(
        "switchboard: outbound-only; serving profile {}",
        config.profile
    );
    loop {
        let secret = match read_secret(&config.secret_file) {
            Ok(secret) => secret,
            Err(error) => {
                reconnect_attempts = reconnect_attempts.saturating_add(1);
                let prev_backoff = backoff;
                let delay = next_retry_wait(&mut backoff);
                if reconnect_attempts >= 10 && reconnect_attempts.is_multiple_of(10) {
                    eprintln!(
                        "switchboard: FATAL: {reconnect_attempts} consecutive secret-read failures ({}); still retrying",
                        error.message()
                    );
                }
                eprintln!(
                    "{}; retrying (attempt #{reconnect_attempts} in {:.1}s, backoff {prev_backoff}s, max 60s)",
                    error.message(),
                    delay.as_secs_f64()
                );
                thread::sleep(delay);
                continue;
            }
        };
        let request = match build_ws_request(&config.url, &secret) {
            Ok(request) => request,
            Err(_) => {
                eprintln!("switchboard: invalid WebSocket configuration");
                return 2;
            }
        };
        let failure_reason: String;
        match dial_with_timeout(request, CONNECT_TIMEOUT, HANDSHAKE_TIMEOUT, 2 * 1024 * 1024) {
            Ok(mut socket) => {
                let connected_at = Instant::now();
                if reconnect_attempts > 0 {
                    let stamp = crate::attach::format_iso8601_utc(crate::attach::now_epoch_secs());
                    eprintln!(
                        "switchboard: reconnected after {reconnect_attempts} attempt(s) at {stamp}"
                    );
                } else {
                    eprintln!("switchboard: attached");
                }
                reconnect_attempts = 0;
                let end = serve_socket(
                    &mut socket,
                    config.profile,
                    &never_cancelled,
                    &tuning,
                    switchboard_close,
                    Some(terminal_cleanup),
                    Some(&in_flight),
                );
                backoff = retry.after_attachment(backoff, connected_at.elapsed());
                match end {
                    SocketEnd::Cancelled => {
                        eprintln!("switchboard: stopped (cancelled)");
                        return TERMINAL_EXIT;
                    }
                    SocketEnd::Stop(reason) => {
                        eprintln!("switchboard: stopped ({reason})");
                        return TERMINAL_EXIT;
                    }
                    SocketEnd::Redial => failure_reason = String::from("disconnected"),
                }
            }
            Err(DialError::Network(class)) => failure_reason = String::from(class),
            Err(DialError::Handshake(error)) => match handshake_status(&error) {
                Some(status) if retry.auth_delay_for(status).is_some() => {
                    let delay = retry.auth_delay_for(status).expect("401 or 403");
                    reconnect_attempts = reconnect_attempts.saturating_add(1);
                    // If the secret file changed (e.g. truncated read replaced atomically), retry promptly.
                    if matches!(read_secret(&config.secret_file), Ok(ref updated) if updated != &secret)
                    {
                        eprintln!(
                            "switchboard: credential refused (HTTP {status}); secret file updated, retrying promptly (attempt #{reconnect_attempts})"
                        );
                        thread::sleep(Duration::from_millis(50));
                        continue;
                    }
                    eprintln!(
                        "switchboard: credential refused (HTTP {status}); redial attempt #{reconnect_attempts} in {} seconds",
                        delay.as_secs()
                    );
                    thread::sleep(delay);
                    continue;
                }
                Some(status) => failure_reason = format!("attach HTTP {status}"),
                None => {
                    let class = match *error {
                        Error::Tls(_) => "TLS verification or negotiation failed",
                        Error::Io(ref error)
                            if error
                                .get_ref()
                                .is_some_and(|source| source.is::<rustls::Error>()) =>
                        {
                            "TLS verification or negotiation failed"
                        }
                        Error::Io(_) => "handshake I/O failed",
                        _ => "WebSocket handshake rejected",
                    };
                    failure_reason = String::from(class);
                }
            },
        }
        reconnect_attempts = reconnect_attempts.saturating_add(1);
        if reconnect_attempts >= 10 && reconnect_attempts.is_multiple_of(10) {
            eprintln!(
                "switchboard: FATAL: {reconnect_attempts} consecutive failures ({failure_reason}); still retrying"
            );
        }
        let prev_backoff = backoff;
        let delay = next_retry_wait(&mut backoff);
        eprintln!(
            "switchboard: {failure_reason}; retrying (attempt #{reconnect_attempts} in {:.1}s, backoff {prev_backoff}s, max 60s)",
            delay.as_secs_f64()
        );
        thread::sleep(delay);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use crate::state::tests::TempDir;
    use std::fs;

    #[test]
    fn only_empty_arguments_select_http() {
        assert!(matches!(Config::parse(&[]), Ok(None)));
        for args in [
            &["--help"][..],
            &["--version"][..],
            &["--switchbord", "wss://sb.example/vm/attach"][..],
            &["--switchboard"][..],
            &["--switchboard-profile", "owner"][..],
            &["--switchboard", "wss://sb.example/vm/attach"][..],
            &["--switchboard-profile", "invalid"][..],
            &[
                "--switchboard-profile",
                "owner",
                "--switchboard-profile",
                "observe",
            ][..],
        ] {
            let args: Vec<OsString> = args.iter().map(OsString::from).collect();
            assert!(Config::parse(&args).is_err(), "{args:?}");
        }
        let scratch = TempDir::new();
        let path = scratch.path.join("secret");
        fs::write(&path, "synthetic-test").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        let args = [
            OsString::from("--switchboard"),
            OsString::from("wss://sb.example/vm/attach"),
            OsString::from("--switchboard-secret-file"),
            path.into_os_string(),
        ];
        assert_eq!(Config::parse(&args).unwrap().unwrap().profile, "observe");
    }

    #[test]
    fn secret_accepts_only_bounded_private_regular_files() {
        let scratch = TempDir::new();
        let path = scratch.path.join("secret");
        fs::write(&path, "synthetic-test\n").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(read_secret(&path).is_err());
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        assert_eq!(read_secret(&path).unwrap(), "synthetic-test");
        for bytes in [
            b"".as_slice(),
            b"two words",
            b"line\r\nInjected: yes",
            b"control\x00char",
            &[b'x'; MAX_SECRET_BYTES + 1],
        ] {
            fs::write(&path, bytes).unwrap();
            assert!(read_secret(&path).is_err());
        }
        assert!(read_secret(&scratch.path).is_err());
        let fifo = scratch.path.join("fifo");
        rustix::fs::mkfifoat(rustix::fs::CWD, &fifo, rustix::fs::Mode::RUSR).unwrap();
        assert!(read_secret(&fifo).is_err());
    }

    #[test]
    fn urls_require_tls_except_on_literal_loopback() {
        assert!(validate_url("wss://sb.example/vm/attach").is_ok());
        assert!(validate_url("WSS://sb.example/vm/attach").is_ok());
        assert_eq!(
            validate_url("WsS://sb.example:8443/prefix/vm/attach"),
            Ok("wss://sb.example:8443/prefix/vm/attach".into())
        );
        assert!(validate_url("ws://[::1]:1234/vm/attach").is_ok());
        assert_eq!(
            validate_url("WS://localhost:1234/vm/attach"),
            Ok("ws://127.0.0.1:1234/vm/attach".into())
        );
        assert_eq!(
            validate_url("ws://localhost:1234/vm/attach"),
            Ok("ws://127.0.0.1:1234/vm/attach".into())
        );
        for bad in [
            "ws://127.attacker.example/vm/attach",
            "ws://localhost.evil.example/vm/attach",
            "ws://127.0.0.1@example.invalid/vm/attach",
            "ws://[::ffff:127.0.0.1]/vm/attach",
            "ws://0.0.0.0/vm/attach",
            "ws://192.0.2.1/vm/attach",
            "https://sb.example/vm/attach",
            "wss://sb.example/wrong-path",
            "wss://name@example.invalid/vm/attach",
            "wss://sb.example/vm/attach?secret=value",
            "wss://sb.example/vm/attach#secret",
        ] {
            assert!(validate_url(bad).is_err(), "accepted {bad}");
        }
    }

    #[test]
    fn stop_reasons_are_switchboard_specific() {
        assert!(matches!(switchboard_close(4002), Disposition::Stop(_)));
        assert!(matches!(switchboard_close(4003), Disposition::Stop(_)));
        assert!(matches!(switchboard_close(4005), Disposition::Redial));
        assert!(matches!(switchboard_close(1001), Disposition::Redial));
    }
    #[test]
    fn retries_follow_the_switchboard_schedule() {
        let mut base = 1;
        for expected in [1, 2, 4, 8, 16, 32, 60, 60] {
            assert_eq!(base, expected);
            let (min, next) = next_delay(base, 0);
            let (max, _) = next_delay(base, 400);
            assert_eq!(min, Duration::from_millis(expected * 800));
            assert_eq!(max, Duration::from_millis(expected * 1200));
            base = next;
        }
        let policy = RetryPolicy::default();
        assert_eq!(
            policy.after_attachment(32, Duration::from_millis(59_999)),
            32
        );
        assert_eq!(policy.after_attachment(32, Duration::from_secs(60)), 1);
        for status in [401, 403] {
            assert_eq!(
                policy.auth_delay_for(status),
                Some(Duration::from_secs(300))
            );
        }
        assert_eq!(policy.auth_delay_for(503), None);
    }

    #[test]
    fn upgrade_wait_is_bounded_and_a_later_dial_can_attach() {
        use std::net::TcpListener;
        crate::install_crypto_provider();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("ws://{}/vm/attach", listener.local_addr().unwrap());
        let stalled = dial_with_timeout(
            build_ws_request(&url, "synthetic-test").unwrap(),
            CONNECT_TIMEOUT,
            Duration::from_millis(100),
            2 * 1024 * 1024,
        );
        assert!(matches!(
            stalled,
            Err(DialError::Network("handshake timed out"))
        ));
        let (first, _) = listener.accept().unwrap();
        drop(first);
        let peer = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            tungstenite::accept(stream).unwrap()
        });
        assert!(dial_with_timeout(
            build_ws_request(&url, "synthetic-test").unwrap(),
            CONNECT_TIMEOUT,
            Duration::from_secs(3),
            2 * 1024 * 1024,
        )
        .is_ok());
        drop(peer.join().unwrap());
    }

    #[test]
    fn silent_attached_socket_is_closed_for_redial() {
        use std::net::TcpListener;
        crate::install_crypto_provider();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("ws://{}/vm/attach", listener.local_addr().unwrap());
        let peer = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            tungstenite::accept(stream).unwrap()
        });
        let request = build_ws_request(&url, "synthetic-test").unwrap();
        let Ok(mut socket) = dial_with_timeout(
            request,
            CONNECT_TIMEOUT,
            Duration::from_secs(3),
            2 * 1024 * 1024,
        ) else {
            panic!("fixture could not attach");
        };
        let _silent_peer = peer.join().unwrap();
        let tuning = DialTuning {
            inbound_idle: Some(Duration::from_millis(120)),
            keepalive: None,
            ..DialTuning::default()
        };
        let start = Instant::now();
        let end = serve_socket(
            &mut socket,
            "observe",
            &AtomicBool::new(false),
            &tuning,
            switchboard_close,
            None,
            None,
        );
        assert!(matches!(end, SocketEnd::Redial));
        assert!(start.elapsed() >= Duration::from_millis(120));
        assert!(start.elapsed() < Duration::from_secs(3));
    }

    #[test]
    fn switchboard_outage_reconnects_and_stops_on_terminal_close() {
        use std::net::TcpListener;
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
        use tungstenite::protocol::{frame::coding::CloseCode, CloseFrame};
        crate::install_crypto_provider();
        let scratch = TempDir::new();
        let path = scratch.path.join("secret");
        fs::write(&path, "synthetic-test\n").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        listener.set_nonblocking(true).unwrap();

        let accepting = Arc::new(AtomicBool::new(true));
        let stop_session2 = Arc::new(AtomicBool::new(false));
        let stop_server = Arc::new(AtomicBool::new(false));
        let accepted = Arc::new(AtomicUsize::new(0));
        let rejected = Arc::new(AtomicUsize::new(0));

        let srv_accept = accepting.clone();
        let srv_stop2 = stop_session2.clone();
        let srv_stop = stop_server.clone();
        let srv_acc_count = accepted.clone();
        let srv_rej_count = rejected.clone();
        let srv = thread::spawn(move || {
            while !srv_stop.load(Ordering::Acquire) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        if !srv_accept.load(Ordering::Acquire) {
                            srv_rej_count.fetch_add(1, Ordering::AcqRel);
                            drop(stream);
                            continue;
                        }
                        stream.set_nonblocking(false).unwrap();
                        let Ok(mut ws) = tungstenite::accept(stream) else {
                            continue;
                        };
                        let n = srv_acc_count.fetch_add(1, Ordering::AcqRel) + 1;
                        if n == 1 {
                            // Drop first session after a brief moment to simulate network drop.
                            thread::sleep(Duration::from_millis(60));
                            drop(ws);
                        } else {
                            while !srv_stop2.load(Ordering::Acquire)
                                && !srv_stop.load(Ordering::Acquire)
                            {
                                thread::sleep(Duration::from_millis(20));
                            }
                            let _ = ws.close(Some(CloseFrame {
                                code: CloseCode::from(4002),
                                reason: "replaced".into(),
                            }));
                            let _ = ws.flush();
                            let _ = ws.read();
                        }
                    }
                    Err(_) => thread::sleep(Duration::from_millis(15)),
                }
            }
        });

        let config = Config {
            url: format!("ws://127.0.0.1:{port}/vm/attach"),
            secret_file: path,
            profile: "observe",
        };
        let handle = thread::spawn(move || run_with_retry_policy(config, RetryPolicy::default()));

        fn wait(limit: Duration, mut pred: impl FnMut() -> bool) -> bool {
            let until = Instant::now() + limit;
            while Instant::now() < until {
                if pred() {
                    return true;
                }
                thread::sleep(Duration::from_millis(20));
            }
            pred()
        }

        assert!(wait(Duration::from_secs(4), || accepted
            .load(Ordering::Acquire)
            >= 1));
        accepting.store(false, Ordering::Release);
        assert!(wait(Duration::from_secs(6), || rejected
            .load(Ordering::Acquire)
            >= 1));
        accepting.store(true, Ordering::Release);
        assert!(wait(Duration::from_secs(6), || accepted
            .load(Ordering::Acquire)
            >= 2));

        // Terminal close (4002) ends the loop with TERMINAL_EXIT without further reconnects.
        stop_session2.store(true, Ordering::Release);
        assert!(wait(Duration::from_secs(3), || handle.is_finished()));
        assert_eq!(handle.join().unwrap(), TERMINAL_EXIT);
        let before = accepted.load(Ordering::Acquire);
        thread::sleep(Duration::from_millis(200));
        assert_eq!(accepted.load(Ordering::Acquire), before);

        stop_server.store(true, Ordering::Release);
        srv.join().unwrap();
    }

    #[test]
    fn dns_lookup_timeout_is_bounded() {
        use std::sync::{Condvar, Mutex};

        let gate = Arc::new((Mutex::new(false), Condvar::new()));
        let mut cap_hits = 0usize;
        let mut timeouts = 0usize;
        for _ in 0..50 {
            let g = Arc::clone(&gate);
            let err =
                crate::attach::client::resolve_with_fn(Duration::from_millis(10), move || {
                    let (lock, cv) = &*g;
                    let mut done = lock.lock().unwrap();
                    while !*done {
                        done = cv.wait(done).unwrap();
                    }
                    Ok(Vec::new())
                });
            match err {
                Err(DialError::Network("DNS resolution timed out")) => timeouts += 1,
                Err(DialError::Network("DNS lookup capacity reached")) => cap_hits += 1,
                other => panic!("unexpected DNS result: {other:?}"),
            }
            assert!(
                crate::attach::client::dns_inflight_count()
                    <= crate::attach::client::MAX_DNS_INFLIGHT
            );
        }
        assert!(timeouts > 0);
        assert!(cap_hits > 0);
        {
            let (lock, cv) = &*gate;
            *lock.lock().unwrap() = true;
            cv.notify_all();
        }
        for _ in 0..100 {
            if crate::attach::client::dns_inflight_count() == 0 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(crate::attach::client::dns_inflight_count(), 0);
    }

    #[test]
    fn dial_with_timeout_aborts_trickle_handshake() {
        use std::io::Write;
        use std::net::TcpListener;
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            // Drip a valid-prefix incomplete HTTP response (< 120ms per-read timeout)
            // for > 300ms total so httparse stays partial until the deadline fires.
            let prefix = b"HTTP/1.1 101 Switching Protocols\r\nX-Pad: aaaaaaaaaaaaaaaaaaaa";
            for chunk in prefix.chunks(2) {
                if stream.write_all(chunk).is_err() {
                    break;
                }
                let _ = stream.flush();
                thread::sleep(Duration::from_millis(25));
            }
        });
        let req = build_ws_request(&format!("ws://127.0.0.1:{port}/vm/attach"), "sec").unwrap();
        let start = Instant::now();
        let res = dial_with_timeout(
            req,
            Duration::from_secs(2),
            Duration::from_millis(120),
            2 * 1024 * 1024,
        );
        assert!(matches!(
            res,
            Err(DialError::Network("handshake timed out"))
        ));
        assert!(start.elapsed() < Duration::from_millis(600));
        srv.join().unwrap();
    }

    #[test]
    fn run_with_retry_policy_retries_401_and_missing_secret() {
        use std::io::Write;
        use std::net::TcpListener;
        use std::sync::atomic::Ordering;
        use tungstenite::protocol::{frame::coding::CloseCode, CloseFrame};

        let scratch = TempDir::new();
        let path = scratch.path.join("secret");
        // Missing secret file at startup is accepted by Config::parse and retried at runtime.
        let args = [
            OsString::from("--switchboard"),
            OsString::from("ws://127.0.0.1:1/vm/attach"),
            OsString::from("--switchboard-secret-file"),
            path.clone().into_os_string(),
        ];
        assert!(Config::parse(&args).unwrap().is_some());

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let attempt = Arc::new(AtomicUsize::new(0));
        let srv_attempt = attempt.clone();
        let srv = thread::spawn(move || {
            // Attempt 1: reject with HTTP 401.
            let (mut s1, _) = listener.accept().unwrap();
            let mut buf = [0u8; 1024];
            let _ = s1.read(&mut buf);
            let _ = s1.write_all(b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n");
            let _ = s1.flush();
            drop(s1);
            srv_attempt.fetch_add(1, Ordering::AcqRel);

            // Attempt 2: accept WebSocket and close with 4002.
            let (s2, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(s2).unwrap();
            srv_attempt.fetch_add(1, Ordering::AcqRel);
            let _ = ws.close(Some(CloseFrame {
                code: CloseCode::from(4002),
                reason: "replaced".into(),
            }));
            let _ = ws.flush();
            let _ = ws.read();
        });

        let secret_writer_path = path.clone();
        thread::spawn(move || {
            thread::sleep(Duration::from_millis(120));
            let tmp = secret_writer_path.with_extension("tmp");
            fs::write(&tmp, "synthetic-test\n").unwrap();
            fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600)).unwrap();
            fs::rename(&tmp, &secret_writer_path).unwrap();
        });

        let config = Config {
            url: format!("ws://127.0.0.1:{port}/vm/attach"),
            secret_file: path,
            profile: "observe",
        };
        let policy = RetryPolicy {
            auth_delay: Duration::from_millis(50),
            stable_after: Duration::from_secs(60),
        };
        assert_eq!(run_with_retry_policy(config, policy), TERMINAL_EXIT);
        assert_eq!(attempt.load(Ordering::Acquire), 2);
        srv.join().unwrap();
    }

    #[test]
    fn sixteen_call_cap_and_two_mib_limit_are_enforced() {
        use std::net::TcpListener;
        use tungstenite::protocol::{frame::coding::CloseCode, CloseFrame};
        use tungstenite::Message;

        // 1) 16-call cap: when in_flight == 16, a 17th call receives "node busy".
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(stream).unwrap();
            ws.send(Message::Text(
                r#"{"jsonrpc":"2.0","id":17,"method":"tools/call","params":{"name":"sys_info","arguments":{}}}"#
                    .into(),
            ))
            .unwrap();
            let reply = ws.read().unwrap().into_text().unwrap();
            assert!(
                reply.contains("node busy"),
                "expected node busy, got {reply}"
            );
            let _ = ws.close(Some(CloseFrame {
                code: CloseCode::from(4002),
                reason: "done".into(),
            }));
            let _ = ws.flush();
        });

        let req = build_ws_request(&format!("ws://127.0.0.1:{port}/vm/attach"), "sec").unwrap();
        let mut socket = dial_with_timeout(
            req,
            Duration::from_secs(2),
            Duration::from_secs(2),
            2 * 1024 * 1024,
        )
        .unwrap();
        let cancelled = AtomicBool::new(false);
        let tuning = DialTuning {
            max_calls: Some(16),
            ..DialTuning::default()
        };
        let full = Arc::new(AtomicUsize::new(16));
        let end = serve_socket(
            &mut socket,
            "observe",
            &cancelled,
            &tuning,
            switchboard_close,
            None,
            Some(&full),
        );
        assert!(matches!(end, SocketEnd::Stop(_)));
        srv.join().unwrap();

        // 2) 2 MiB message limit: exact 2 MiB succeeds, 2 MiB + 1 causes Redial.
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(stream).unwrap();
            // Exact 2 MiB frame (valid text, not a JSON-RPC request -> ignored by serve_socket, no Redial).
            let exact = "x".repeat(2 * 1024 * 1024);
            ws.send(Message::Text(exact.into())).unwrap();
            ws.flush().unwrap();
            let _ = ws.close(Some(CloseFrame {
                code: CloseCode::from(4002),
                reason: "done".into(),
            }));
            let _ = ws.flush();
        });
        let req = build_ws_request(&format!("ws://127.0.0.1:{port}/vm/attach"), "sec").unwrap();
        let mut socket = dial_with_timeout(
            req,
            Duration::from_secs(2),
            Duration::from_secs(2),
            2 * 1024 * 1024,
        )
        .unwrap();
        let end = serve_socket(
            &mut socket,
            "observe",
            &cancelled,
            &tuning,
            switchboard_close,
            None,
            None,
        );
        assert!(matches!(end, SocketEnd::Stop(_)));
        srv.join().unwrap();

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(stream).unwrap();
            let oversized = "x".repeat(2 * 1024 * 1024 + 1);
            let _ = ws.send(Message::Text(oversized.into()));
            let _ = ws.flush();
        });
        let req = build_ws_request(&format!("ws://127.0.0.1:{port}/vm/attach"), "sec").unwrap();
        let mut socket = dial_with_timeout(
            req,
            Duration::from_secs(2),
            Duration::from_secs(2),
            2 * 1024 * 1024,
        )
        .unwrap();
        let end = serve_socket(
            &mut socket,
            "observe",
            &cancelled,
            &tuning,
            switchboard_close,
            None,
            None,
        );
        assert!(matches!(end, SocketEnd::Redial));
        srv.join().unwrap();
    }

    #[test]
    fn dangling_symlink_retries_and_eacces_fails_fast() {
        use std::net::TcpListener;
        use tungstenite::protocol::{frame::coding::CloseCode, CloseFrame};

        let scratch = TempDir::new();
        let target = scratch.path.join("real-secret");
        let link = scratch.path.join("secret-link");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        // Dangling symlink -> ErrorKind::NotFound -> Config::parse accepts and retries.
        let args = [
            OsString::from("--switchboard"),
            OsString::from("ws://127.0.0.1:1/vm/attach"),
            OsString::from("--switchboard-secret-file"),
            link.clone().into_os_string(),
        ];
        assert!(Config::parse(&args).unwrap().is_some());

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv = thread::spawn(move || {
            let (s, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(s).unwrap();
            let _ = ws.close(Some(CloseFrame {
                code: CloseCode::from(4002),
                reason: "done".into(),
            }));
            let _ = ws.flush();
            let _ = ws.read();
        });
        let t_clone = target.clone();
        thread::spawn(move || {
            thread::sleep(Duration::from_millis(80));
            let tmp = t_clone.with_extension("tmp");
            fs::write(&tmp, "secret-ok\n").unwrap();
            fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600)).unwrap();
            fs::rename(&tmp, &t_clone).unwrap();
        });
        let cfg = Config {
            url: format!("ws://127.0.0.1:{port}/vm/attach"),
            secret_file: link,
            profile: "observe",
        };
        assert_eq!(
            run_with_retry_policy(cfg, RetryPolicy::default()),
            TERMINAL_EXIT
        );
        srv.join().unwrap();

        // Parent dir EACCES -> ErrorKind::PermissionDenied -> Config::parse fails fast (non-root).
        if rustix::process::geteuid().as_raw() != 0 {
            let locked_dir = scratch.path.join("locked");
            fs::create_dir(&locked_dir).unwrap();
            let secret = locked_dir.join("secret");
            fs::write(&secret, "s\n").unwrap();
            fs::set_permissions(&secret, fs::Permissions::from_mode(0o600)).unwrap();
            fs::set_permissions(&locked_dir, fs::Permissions::from_mode(0o000)).unwrap();
            let args_bad = [
                OsString::from("--switchboard"),
                OsString::from("ws://127.0.0.1:1/vm/attach"),
                OsString::from("--switchboard-secret-file"),
                secret.into_os_string(),
            ];
            assert!(Config::parse(&args_bad).is_err());
            fs::set_permissions(&locked_dir, fs::Permissions::from_mode(0o700)).unwrap();
        }
    }

    #[test]
    fn truncated_secret_401_recovers_promptly_after_atomic_replace() {
        use std::io::Write;
        use std::net::TcpListener;
        use tungstenite::protocol::{frame::coding::CloseCode, CloseFrame};

        let scratch = TempDir::new();
        let path = scratch.path.join("secret");
        fs::write(&path, "trunc\n").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let p_clone = path.clone();
        let srv = thread::spawn(move || {
            let (mut s1, _) = listener.accept().unwrap();
            let mut buf = [0u8; 1024];
            let _ = s1.read(&mut buf);
            // Atomically replace truncated secret before returning 401 so the client
            // deterministically observes the updated secret on immediate re-read.
            let tmp = p_clone.with_extension("tmp");
            fs::write(&tmp, "full-secret\n").unwrap();
            fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600)).unwrap();
            fs::rename(&tmp, &p_clone).unwrap();

            let _ = s1.write_all(b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n");
            let _ = s1.flush();
            drop(s1);

            let (s2, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(s2).unwrap();
            let _ = ws.close(Some(CloseFrame {
                code: CloseCode::from(4002),
                reason: "done".into(),
            }));
            let _ = ws.flush();
            let _ = ws.read();
        });

        let cfg = Config {
            url: format!("ws://127.0.0.1:{port}/vm/attach"),
            secret_file: path,
            profile: "observe",
        };
        let policy = RetryPolicy {
            auth_delay: Duration::from_secs(10),
            stable_after: Duration::from_secs(60),
        };
        let start = Instant::now();
        assert_eq!(run_with_retry_policy(cfg, policy), TERMINAL_EXIT);
        assert!(start.elapsed() < Duration::from_secs(3));
        srv.join().unwrap();
    }
}
