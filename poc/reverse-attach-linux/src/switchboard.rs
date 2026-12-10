//! Outbound-only switchboard mode. Unlike a reverse-attach grant, this is an
//! operator-configured connection for the life of the process. There is no
//! local HTTP control plane or per-session credential mint.

use std::ffi::OsString;
use std::fs::File;
use std::io::Read;
use std::net::{IpAddr, Shutdown, TcpStream, ToSocketAddrs};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tungstenite::http::{Request, Uri};
use tungstenite::protocol::WebSocketConfig;
use tungstenite::stream::MaybeTlsStream;
use tungstenite::{Error, HandshakeError, WebSocket};

use crate::attach::client::{
    build_ws_request, handshake_status, serve_socket, DialTuning, SocketEnd,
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
        // Validate before warming up the desktop; re-read for every dial.
        read_secret(&secret_file)?;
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
    if !uri.path().ends_with("/vm/attach")
        || uri.authority().is_some_and(|a| a.as_str().contains('@'))
    {
        return Err(INVALID);
    }
    match uri.scheme_str() {
        Some("wss") => Ok(uri.to_string()),
        // Do not resolve a plaintext hostname: even localhost must stay loopback.
        Some("ws") if host.eq_ignore_ascii_case("localhost") => {
            let port = uri
                .port()
                .map_or_else(String::new, |p| format!(":{}", p.as_u16()));
            Ok(format!("ws://127.0.0.1{port}{}", uri.path()))
        }
        Some("ws")
            if host
                .trim_matches(['[', ']'])
                .parse::<IpAddr>()
                .is_ok_and(|ip| ip.is_loopback()) =>
        {
            Ok(uri.to_string())
        }
        Some("ws") => Err("--switchboard: ws:// is only allowed on loopback; use wss://"),
        _ => Err(INVALID),
    }
}

fn read_secret(path: &Path) -> Result<String, &'static str> {
    // Inspect the same descriptor we read. Nonblocking open prevents a
    // misconfigured FIFO from hanging startup before we can reject it.
    use std::os::unix::fs::OpenOptionsExt;
    let file: File = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(rustix::fs::OFlags::NONBLOCK.bits() as i32)
        .open(path)
        .map_err(|_| "switchboard: cannot open secret file")?;
    let meta = file
        .metadata()
        .map_err(|_| "switchboard: cannot inspect secret file")?;
    if !meta.is_file() || meta.permissions().mode() & 0o077 != 0 {
        return Err("switchboard: secret file must be a regular private file (chmod 600)");
    }
    let mut text = String::new();
    file.take((MAX_SECRET_BYTES + 1) as u64)
        .read_to_string(&mut text)
        .map_err(|_| "switchboard: cannot read secret file")?;
    let secret = text.trim();
    if text.len() > MAX_SECRET_BYTES
        || secret.is_empty()
        || !secret.bytes().all(|b| b.is_ascii_graphic())
    {
        return Err("switchboard: invalid secret file contents");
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

fn sleep_cancellable(delay: Duration, cancelled: &AtomicBool) -> bool {
    let until = Instant::now() + delay;
    loop {
        if cancelled.load(std::sync::atomic::Ordering::Acquire) {
            return false;
        }
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return true;
        }
        thread::sleep(left.min(Duration::from_millis(50)));
    }
}

fn next_delay(seconds: u64, jitter: u32) -> (Duration, u64) {
    (
        Duration::from_millis(seconds * (800 + u64::from(jitter))),
        (seconds * 2).min(60),
    )
}

type Socket = WebSocket<MaybeTlsStream<TcpStream>>;

enum DialError {
    Network(&'static str),
    Handshake(Box<Error>),
}

fn dial(request: Request<()>, handshake_timeout: Duration) -> Result<Socket, DialError> {
    let host = request
        .uri()
        .host()
        .ok_or(DialError::Network("missing host"))?;
    let port = request.uri().port_u16().unwrap_or_else(|| {
        if request.uri().scheme_str() == Some("wss") {
            443
        } else {
            80
        }
    });
    let addresses = (host.trim_matches(['[', ']']), port)
        .to_socket_addrs()
        .map_err(|_| DialError::Network("DNS resolution failed"))?;
    let deadline = Instant::now() + CONNECT_TIMEOUT;
    let mut stream = None;
    let mut failure = "no usable address";
    for addr in addresses {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            failure = "TCP connect timed out";
            break;
        }
        // Divide attempts so an unreachable first address does not starve
        // the other addresses returned by DNS.
        match TcpStream::connect_timeout(&addr, left.min(Duration::from_secs(4))) {
            Ok(connected) => {
                stream = Some(connected);
                break;
            }
            Err(error) => {
                failure = match error.kind() {
                    std::io::ErrorKind::TimedOut => "TCP connect timed out",
                    std::io::ErrorKind::ConnectionRefused => "TCP connection refused",
                    _ => "TCP connection failed",
                }
            }
        }
    }
    let stream = stream.ok_or(DialError::Network(failure))?;
    stream
        .set_read_timeout(Some(handshake_timeout))
        .and_then(|()| stream.set_write_timeout(Some(handshake_timeout)))
        .map_err(|_| DialError::Network("cannot set handshake timeouts"))?;

    // Per-operation timeouts alone don't bound a slowly trickling handshake.
    // Stop the underlying socket at a wall-clock deadline as well.
    let watchdog_stream = stream
        .try_clone()
        .map_err(|_| DialError::Network("cannot duplicate socket"))?;
    let (done, waiting) = std::sync::mpsc::channel::<()>();
    let watchdog = thread::Builder::new()
        .name("switchboard-handshake".into())
        .spawn(move || {
            if waiting
                .recv_timeout(handshake_timeout)
                .is_err_and(|e| e == std::sync::mpsc::RecvTimeoutError::Timeout)
            {
                let _ = watchdog_stream.shutdown(Shutdown::Both);
                true
            } else {
                false
            }
        })
        .map_err(|_| DialError::Network("cannot start handshake watchdog"))?;
    let limits = WebSocketConfig {
        max_message_size: Some(2 * 1024 * 1024),
        max_frame_size: Some(2 * 1024 * 1024),
        ..WebSocketConfig::default()
    };
    // This single-address TLS client verifies system roots and never follows redirects.
    let result = tungstenite::client_tls_with_config(request, stream, Some(limits), None);
    let _ = done.send(());
    if watchdog.join().unwrap_or(true) {
        return Err(DialError::Network("handshake timed out"));
    }
    match result {
        Ok((socket, _)) => Ok(socket),
        Err(HandshakeError::Interrupted(_)) => Err(DialError::Network("handshake timed out")),
        Err(HandshakeError::Failure(Error::Io(error)))
            if matches!(
                error.kind(),
                std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock
            ) =>
        {
            Err(DialError::Network("handshake timed out"))
        }
        Err(HandshakeError::Failure(error)) => Err(DialError::Handshake(Box::new(error))),
    }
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
    run_with_retry_policy_and_cancel(config, retry, Arc::new(AtomicBool::new(false)))
}

fn run_with_retry_policy_and_cancel(
    config: Config,
    retry: RetryPolicy,
    cancelled: Arc<AtomicBool>,
) -> i32 {
    if config.profile == "owner" {
        crate::platform::linux::seat::warm_up(crate::platform::linux::wlroots::seat_command);
        let ups = crate::backend::build_for_daemon(&crate::backend::EnvIn::from_env());
        if let Ok(mut store) = UPSTREAMS.lock() {
            *store = ups;
        }
    }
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
        if cancelled.load(std::sync::atomic::Ordering::Acquire) {
            eprintln!("switchboard: shutting down; stopping reconnect loop");
            return 0;
        }
        let secret = match read_secret(&config.secret_file) {
            Ok(secret) => secret,
            Err(error) => {
                reconnect_attempts = reconnect_attempts.saturating_add(1);
                let prev_backoff = backoff;
                let delay = next_retry_wait(&mut backoff);
                eprintln!(
                    "{error}; retrying (attempt #{reconnect_attempts} in {:.1}s, backoff {prev_backoff}s, max 60s)",
                    delay.as_secs_f64()
                );
                if !sleep_cancellable(delay, &cancelled) {
                    eprintln!("switchboard: shutting down; stopping reconnect loop");
                    return 0;
                }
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
        match dial(request, HANDSHAKE_TIMEOUT) {
            Ok(mut socket) => {
                let connected_at = Instant::now();
                if reconnect_attempts > 0 {
                    eprintln!(
                        "switchboard: reconnected after {reconnect_attempts} attempt(s) at {}",
                        crate::attach::now_epoch_secs()
                    );
                } else {
                    eprintln!("switchboard: attached");
                }
                reconnect_attempts = 0;
                let end = serve_socket(
                    &mut socket,
                    config.profile,
                    &cancelled,
                    &tuning,
                    switchboard_close,
                    Some(terminal_cleanup),
                    Some(&in_flight),
                );
                backoff = retry.after_attachment(backoff, connected_at.elapsed());
                match end {
                    SocketEnd::Cancelled => {
                        eprintln!("switchboard: shutting down; stopping reconnect loop");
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
                    eprintln!(
                            "switchboard: credential refused (HTTP {status}); redial attempt #{reconnect_attempts} in {} seconds",
                            delay.as_secs()
                        );
                    if !sleep_cancellable(delay, &cancelled) {
                        eprintln!("switchboard: shutting down; stopping reconnect loop");
                        return 0;
                    }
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
        let prev_backoff = backoff;
        let delay = next_retry_wait(&mut backoff);
        eprintln!(
            "switchboard: {failure_reason}; retrying (attempt #{reconnect_attempts} in {:.1}s, backoff {prev_backoff}s, max 60s)",
            delay.as_secs_f64()
        );
        if !sleep_cancellable(delay, &cancelled) {
            eprintln!("switchboard: shutting down; stopping reconnect loop");
            return 0;
        }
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
        assert!(validate_url("wss://sb.example:8443/prefix/vm/attach").is_ok());
        assert!(validate_url("ws://[::1]:1234/vm/attach").is_ok());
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
        let stalled = dial(
            build_ws_request(&url, "synthetic-test").unwrap(),
            Duration::from_millis(100),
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
        assert!(dial(
            build_ws_request(&url, "synthetic-test").unwrap(),
            Duration::from_secs(3)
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
        let Ok(mut socket) = dial(request, Duration::from_secs(3)) else {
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
    fn switchboard_outage_reconnects_and_cancel_stops_loop() {
        use std::net::TcpListener;
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
        crate::install_crypto_provider();
        let scratch = TempDir::new();
        let path = scratch.path.join("secret");
        fs::write(&path, "synthetic-test\n").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        listener.set_nonblocking(true).unwrap();

        let accepting = Arc::new(AtomicBool::new(true));
        let stop_server = Arc::new(AtomicBool::new(false));
        let accepted = Arc::new(AtomicUsize::new(0));
        let rejected = Arc::new(AtomicUsize::new(0));

        let srv_accept = accepting.clone();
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
                            while !srv_stop.load(Ordering::Acquire) {
                                thread::sleep(Duration::from_millis(20));
                            }
                            let _ = ws.close(None);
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
        let cancelled = Arc::new(AtomicBool::new(false));
        let c_clone = cancelled.clone();
        let handle = thread::spawn(move || {
            run_with_retry_policy_and_cancel(config, RetryPolicy::default(), c_clone)
        });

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

        // Clean shutdown must stop promptly without further reconnect attempts.
        cancelled.store(true, Ordering::Release);
        assert!(wait(Duration::from_secs(3), || handle.is_finished()));
        assert_eq!(handle.join().unwrap(), TERMINAL_EXIT);
        let before = accepted.load(Ordering::Acquire);
        thread::sleep(Duration::from_millis(200));
        assert_eq!(accepted.load(Ordering::Acquire), before);

        stop_server.store(true, Ordering::Release);
        srv.join().unwrap();
    }
}
