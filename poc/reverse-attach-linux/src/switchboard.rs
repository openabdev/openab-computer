//! Outbound-only switchboard mode. Unlike a reverse-attach grant, this is an
//! operator-configured connection for the life of the process. There is no
//! local HTTP control plane or per-session credential mint.

use std::ffi::OsString;
use std::fs::File;
use std::io::Read;
use std::net::IpAddr;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tungstenite::http::Uri;

use crate::attach::client::{
    build_ws_request, handshake_status, serve_socket, DialTuning, SocketEnd,
};
use crate::attach::Disposition;
use crate::mcp::{resolve_requested_profile, DEFAULT_PROFILE, PROFILE_REJECTION, UPSTREAMS};

const MAX_SECRET_BYTES: usize = 4096;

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

const AUTH_RETRY_DELAY: Duration = Duration::from_secs(300);

fn wait_for_retry(backoff: &mut u64) {
    thread::sleep(backoff_delay(*backoff));
    *backoff = (*backoff * 2).min(60);
}

fn backoff_delay(secs: u64) -> Duration {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .subsec_nanos();
    let permille = 800 + u64::from(nanos % 401);
    Duration::from_millis(secs * permille)
}

pub(crate) fn run(config: Config) {
    if config.profile == "owner" {
        let ups = crate::backend::build_for_daemon(&crate::backend::EnvIn::from_env());
        if let Ok(mut store) = UPSTREAMS.lock() {
            *store = ups;
        }
    }
    let cancelled = AtomicBool::new(false);
    let tuning = DialTuning::default();
    let mut backoff = 1;
    eprintln!(
        "switchboard: outbound-only; serving profile {}",
        config.profile
    );
    loop {
        let secret = match read_secret(&config.secret_file) {
            Ok(secret) => secret,
            Err(error) => {
                eprintln!("{error}; retrying");
                wait_for_retry(&mut backoff);
                continue;
            }
        };
        let request = match build_ws_request(&config.url, &secret) {
            Ok(request) => request,
            Err(_) => {
                eprintln!("switchboard: invalid WebSocket configuration");
                return;
            }
        };
        // Never forward the attach secret to a shifted origin on redirect.
        match tungstenite::client::connect_with_config(request, None, 0) {
            Ok((mut socket, _)) => {
                let connected_at = Instant::now();
                eprintln!("switchboard: attached");
                let end = serve_socket(
                    &mut socket,
                    config.profile,
                    &cancelled,
                    &tuning,
                    switchboard_close,
                    Some(crate::sigstop::stop_all),
                );
                if connected_at.elapsed() >= tuning.stable_after {
                    backoff = 1;
                }
                match end {
                    SocketEnd::Cancelled => return,
                    SocketEnd::Stop(reason) => {
                        eprintln!("switchboard: stopped ({reason})");
                        return;
                    }
                    SocketEnd::Redial => eprintln!("switchboard: disconnected; retrying"),
                }
            }
            Err(error) => {
                match handshake_status(&error) {
                    Some(status @ (401 | 403)) => {
                        eprintln!("switchboard: credential refused (HTTP {status}); retrying in 5 minutes");
                        thread::sleep(AUTH_RETRY_DELAY);
                        continue;
                    }
                    Some(status) => eprintln!("switchboard: attach HTTP {status}; retrying"),
                    None => eprintln!("switchboard: connection failed; retrying"),
                }
            }
        }
        wait_for_retry(&mut backoff);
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
            "ws://192.0.2.1/vm/attach",
            "https://sb.example/vm/attach",
            "wss://sb.example/wrong-path",
            "wss://name@sb.example/vm/attach",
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
}
