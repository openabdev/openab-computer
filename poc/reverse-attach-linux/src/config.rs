//! Command-line flags of the daemon (#32 item 8), beside the environment variables.
//!
//! The flag names follow the Swift daemon (`Sources/oab-computer/main.swift`) where the flag
//! exists there. The two daemons differ (default port, `--token`, `--quiet`, request logging; see
//! the README table), so a Mac command line is not always valid here. Rules:
//!
//! - an environment variable keeps working; when a flag and its variable are both set the flag wins;
//! - no flag changes an auth default: with no auth configured the daemon still refuses to start,
//!   `--insecure-local` can only be turned on, and `--token` is not offered (a token on the command
//!   line shows up in `ps`; use `--token-file`).

#[derive(Debug, Default, PartialEq, Eq, Clone)]
pub(crate) struct Flags {
    pub(crate) host: Option<String>,
    pub(crate) port: Option<u16>,
    pub(crate) allow_logins: Vec<String>,
    pub(crate) token_file: Option<String>,
    pub(crate) insecure_local: bool,
    pub(crate) no_attach: bool,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Parsed {
    Run(Flags),
    Help,
    Version,
}

const DEFAULT_HOST: &str = "127.0.0.1";
const DEFAULT_PORT: u16 = 8790;

const TOKEN_REFUSAL: &str =
    "--token is not supported: a token on the command line is visible in `ps`; use --token-file <path>";

pub(crate) fn parse(args: &[String]) -> Result<Parsed, String> {
    let mut f = Flags::default();
    // `--help` and `--version` are remembered, not returned at once: an unknown argument anywhere
    // on the line is still a usage error (`--bogus --help` exits 64).
    let mut early: Option<Parsed> = None;
    let mut it = args.iter();
    fn value<'a>(it: &mut std::slice::Iter<'a, String>, flag: &str) -> Result<&'a String, String> {
        it.next().ok_or_else(|| format!("missing value for {flag}"))
    }
    // A blank `--allow-login`, `--host` or `--token-file` is a usage error, never "unset": a blank
    // `--allow-login` would otherwise replace `MCP_ALLOW_LOGIN` with an empty list and start the
    // server with fewer restrictions than the environment set.
    fn nonblank(it: &mut std::slice::Iter<'_, String>, flag: &str) -> Result<String, String> {
        let v = value(it, flag)?;
        if v.trim().is_empty() {
            return Err(format!("{flag} must not be empty"));
        }
        Ok(v.clone())
    }
    while let Some(a) = it.next() {
        match a.as_str() {
            "--host" => f.host = Some(check_host(&nonblank(&mut it, "--host")?, "--host")?),
            "--port" => {
                let v = value(&mut it, "--port")?;
                f.port = Some(
                    v.parse::<u16>()
                        .map_err(|_| "--port wants a number from 0 to 65535".to_string())?,
                );
            }
            "--allow-login" => f.allow_logins.push(nonblank(&mut it, "--allow-login")?),
            "--token-file" => f.token_file = Some(nonblank(&mut it, "--token-file")?),
            "--insecure-local" => f.insecure_local = true,
            "--no-attach" => f.no_attach = true,
            "--version" => early = early.or(Some(Parsed::Version)),
            "-h" | "--help" => early = early.or(Some(Parsed::Help)),
            // Never echo what may be a token.
            t if t == "--token" || t.starts_with("--token=") => {
                return Err(TOKEN_REFUSAL.to_string())
            }
            other => return Err(format!("unknown argument: {}", sanitize(other))),
        }
    }
    Ok(early.unwrap_or(Parsed::Run(f)))
}

/// The listen address: `--host` / `--port` replace the matching half of `BIND`
/// (default `127.0.0.1:8790`). An empty `BIND` (`Environment=BIND=` in a unit) counts as unset.
/// A `BIND` or `--host` that cannot be read is an error (a usage error in the daemon), never
/// passed on as written; without `--port`, `BIND` must carry a port.
pub(crate) fn bind_addr(
    host: Option<&str>,
    port: Option<u16>,
    env_bind: Option<&str>,
) -> Result<String, String> {
    let env_bind = env_bind.filter(|b| !b.is_empty());
    let (env_host, env_port) = match env_bind {
        Some(b) => split_bind(b)?,
        None => (None, None),
    };
    if env_bind.is_some() && port.is_none() && env_port.is_none() {
        return Err("BIND needs a port (host:port, or [v6]:port), or pass --port".to_string());
    }
    let host = match host {
        Some(h) => check_host(h, "--host")?,
        None => env_host.unwrap_or_else(|| DEFAULT_HOST.to_string()),
    };
    let port = port.or(env_port).unwrap_or(DEFAULT_PORT);
    Ok(if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    })
}

/// A host on its own: an IPv4 address, an IPv6 address (brackets allowed) or a host name. A value
/// with a port in it (`127.0.0.1:9999`) is refused: the port comes from `--port` or `BIND`.
/// Returns the host without brackets.
pub(crate) fn check_host(h: &str, what: &str) -> Result<String, String> {
    let bad = |why: &str| format!("{what} \"{}\": {why}", sanitize(h));
    let bracketed = h.strip_prefix('[').and_then(|r| r.strip_suffix(']'));
    let inner = bracketed.unwrap_or(h);
    if inner.is_empty() {
        return Err(bad("the host is empty"));
    }
    if inner.contains(':') {
        return inner
            .parse::<std::net::Ipv6Addr>()
            .map(|_| inner.to_string())
            .map_err(|_| bad("not an IPv6 address; put the port in --port, not in the host"));
    }
    if bracketed.is_some() {
        return Err(bad("brackets are only for an IPv6 address"));
    }
    // Digits and dots only must be a real IPv4 address (`999.1.1.1` is not a host name).
    if inner.chars().all(|c| c.is_ascii_digit() || c == '.') {
        return inner
            .parse::<std::net::Ipv4Addr>()
            .map(|_| inner.to_string())
            .map_err(|_| bad("not an IPv4 address"));
    }
    if inner
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == '_')
    {
        return Ok(inner.to_string());
    }
    Err(bad("not an IP address or a host name"))
}

/// `BIND` as host and port: `host:port`, `[v6]:port`, a bare host, or a bare IPv6 address such as
/// `::1` (no port). A bare IPv6 address that could also be read as `address:port` (`::1:8795`) is
/// refused: write `[::1]:8795`, or `[::1]` with `--port`.
fn split_bind(b: &str) -> Result<(Option<String>, Option<u16>), String> {
    let bad = |why: &str| format!("BIND \"{}\": {why}", sanitize(b));
    let port = |p: &str| {
        p.parse::<u16>()
            .map_err(|_| bad("the port must be a number from 0 to 65535"))
    };
    if let Some(rest) = b.strip_prefix('[') {
        let (h, tail) = rest
            .split_once(']')
            .ok_or_else(|| bad("a [ without a closing ]"))?;
        let host = check_host(&format!("[{h}]"), "BIND")?;
        return match tail {
            "" => Ok((Some(host), None)),
            t => match t.strip_prefix(':') {
                Some(p) => Ok((Some(host), Some(port(p)?))),
                None => Err(bad("expected :port after ]")),
            },
        };
    }
    if b.matches(':').count() >= 2 {
        // A bare IPv6 address.
        if let Some((h, p)) = b.rsplit_once(':') {
            if h.parse::<std::net::Ipv6Addr>().is_ok() && p.parse::<u16>().is_ok() {
                return Err(bad(
                    "an IPv6 address with a port needs brackets: [addr]:port",
                ));
            }
        }
        return Ok((Some(check_host(b, "BIND")?), None));
    }
    match b.split_once(':') {
        Some((h, p)) => Ok((Some(check_host(h, "BIND")?), Some(port(p)?))),
        None => Ok((Some(check_host(b, "BIND")?), None)),
    }
}

pub(crate) fn usage() -> String {
    "\
oab-computer: MCP server for this Linux node (reverse-attach hands node)

USAGE: oab-computer [--host 127.0.0.1] [--port 8790] [--allow-login <login>]...
                    [--token-file <path>] [--insecure-local] [--no-attach]
       oab-computer browser <plan|preflight|install|update|remove|status|signin> ...

Every flag has an environment variable where one existed before; a flag wins over its variable.

Listen:
  --host        Address to listen on. Replaces the host of BIND. Default 127.0.0.1.
  --port        Port to listen on. Replaces the port of BIND. Default 8790.

Auth (at least one required unless --insecure-local; the daemon refuses to start otherwise):
  --allow-login   Tailscale login (the Tailscale-User-Login header that `tailscale serve` adds).
                  Repeatable. Replaces MCP_ALLOW_LOGIN.
  --token-file    Read the bearer token from a file (trailing newline stripped). Replaces
                  MCP_TOKEN and MCP_TOKEN_FILE. There is no --token: it would show in `ps`.
  --insecure-local  Allow unauthenticated requests that arrive on loopback without Tailscale
                  headers. For local debugging only. Same as MCP_INSECURE_LOCAL=1.

Surface:
  --no-attach     Disable the reverse-attach plane (POST/GET /attach, DELETE /attach/{id}); the
                  routes answer 404 and saved grants are not re-dialled.

  --version, -h/--help
"
    .to_string()
}

/// A user-supplied string made safe for one error line: control characters become `?`, the
/// length is capped.
pub(crate) fn sanitize(s: &str) -> String {
    s.chars()
        .map(|c| if c.is_control() { '?' } else { c })
        .take(128)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn a(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    fn run(v: &[&str]) -> Flags {
        match parse(&a(v)) {
            Ok(Parsed::Run(f)) => f,
            other => panic!("{v:?}: {other:?}"),
        }
    }

    #[test]
    fn no_arguments_is_all_defaults() {
        assert_eq!(run(&[]), Flags::default());
    }

    #[test]
    fn every_flag_parses() {
        let f = run(&[
            "--host",
            "::1",
            "--port",
            "9000",
            "--allow-login",
            "A@example.com",
            "--allow-login",
            "b@example.com",
            "--token-file",
            "/p/t",
            "--insecure-local",
            "--no-attach",
        ]);
        assert_eq!(f.host.as_deref(), Some("::1"));
        assert_eq!(f.port, Some(9000));
        assert_eq!(f.allow_logins, ["A@example.com", "b@example.com"]);
        assert_eq!(f.token_file.as_deref(), Some("/p/t"));
        assert!(f.insecure_local && f.no_attach);
    }

    #[test]
    fn help_and_version_are_their_own_outcome() {
        assert_eq!(parse(&a(&["--help"])), Ok(Parsed::Help));
        assert_eq!(parse(&a(&["-h"])), Ok(Parsed::Help));
        assert_eq!(parse(&a(&["--version"])), Ok(Parsed::Version));
    }

    #[test]
    fn bad_input_is_an_error_naming_the_flag() {
        for (args, needle) in [
            (&["--bogus"][..], "--bogus"),
            (&["--port"][..], "--port"),
            (&["--port", "99999"][..], "--port"),
            (&["--port", "x"][..], "--port"),
            (&["--host"][..], "--host"),
            (&["--token-file"][..], "--token-file"),
            (&["--allow-login"][..], "--allow-login"),
            (&["--token", "secret"][..], "--token"),
        ] {
            let e = parse(&a(args)).expect_err(&format!("{args:?} should fail"));
            assert!(e.contains(needle), "{args:?}: {e}");
        }
    }

    #[test]
    fn an_inline_token_is_refused_without_echoing_it() {
        let e = parse(&a(&["--token", "hunter2hunter2"])).unwrap_err();
        assert!(!e.contains("hunter2"), "{e}");
        assert!(e.contains("--token-file"), "{e}");
    }

    #[test]
    fn usage_lists_every_flag() {
        let u = usage();
        for f in [
            "--host",
            "--port",
            "--allow-login",
            "--token-file",
            "--insecure-local",
            "--no-attach",
        ] {
            assert!(u.contains(f), "{f} missing from usage");
        }
    }

    fn bind(h: Option<&str>, p: Option<u16>, e: Option<&str>) -> String {
        bind_addr(h, p, e).unwrap()
    }

    #[test]
    fn bind_defaults_and_env() {
        assert_eq!(bind(None, None, None), "127.0.0.1:8790");
        assert_eq!(bind(None, None, Some("127.0.0.1:8795")), "127.0.0.1:8795");
    }

    #[test]
    fn flags_win_over_bind() {
        assert_eq!(
            bind(None, Some(9001), Some("127.0.0.1:8795")),
            "127.0.0.1:9001"
        );
        assert_eq!(
            bind(Some("127.0.0.2"), None, Some("127.0.0.1:8795")),
            "127.0.0.2:8795"
        );
        assert_eq!(
            bind(Some("127.0.0.2"), Some(9002), Some("127.0.0.1:8795")),
            "127.0.0.2:9002"
        );
        assert_eq!(bind(None, Some(9003), None), "127.0.0.1:9003");
        assert_eq!(bind(Some("::1"), Some(9004), None), "[::1]:9004");
        assert_eq!(bind(None, Some(9005), Some("[::1]:8795")), "[::1]:9005");
    }

    #[test]
    fn an_unreadable_bind_is_an_error_not_passed_through() {
        for b in [
            "whatever",
            "::1",
            "127.0.0.1:abc",
            "127.0.0.1:99999",
            "[::1",
            "[::1]x",
            ":8795",
            "[]:8795",
        ] {
            assert!(bind_addr(None, None, Some(b)).is_err(), "{b:?}");
        }
        // A bad port or host in BIND is an error even when a flag could cover it.
        assert!(bind_addr(None, Some(9001), Some("127.0.0.1:abc")).is_err());
        assert!(bind_addr(None, Some(9001), Some("[::1")).is_err());
        let e = bind_addr(None, None, Some("whatever")).unwrap_err();
        assert!(e.contains("BIND"), "{e}");
    }

    #[test]
    fn an_empty_bind_counts_as_unset() {
        // `Environment=BIND=` in a unit: the default applies and flags can still set both halves.
        assert_eq!(bind(None, None, Some("")), "127.0.0.1:8790");
        assert_eq!(bind(None, Some(9001), Some("")), "127.0.0.1:9001");
        assert_eq!(
            bind(Some("127.0.0.2"), Some(9002), Some("")),
            "127.0.0.2:9002"
        );
    }

    #[test]
    fn digits_and_dots_must_be_ipv4_and_brackets_are_for_ipv6_only() {
        for h in ["999.1.1.1", "1.2.3", "127.0.0.1."] {
            let e = parse(&a(&["--host", h])).unwrap_err();
            assert!(e.contains("IPv4"), "{h}: {e}");
        }
        let e = parse(&a(&["--host", "[127.0.0.1]"])).unwrap_err();
        assert!(e.contains("IPv6"), "{e}");
        assert!(bind_addr(None, None, Some("[127.0.0.1]:8795")).is_err());
        // A name that merely starts with a digit is still a host name.
        assert!(parse(&a(&["--host", "1host.example"])).is_ok());
    }

    #[test]
    fn a_host_with_a_port_in_it_is_refused() {
        // --host takes a host only.
        let e = parse(&a(&["--host", "127.0.0.1:9999"])).unwrap_err();
        assert!(e.contains("--host") && e.contains("--port"), "{e}");
        assert!(parse(&a(&["--host", "localhost:80"])).is_err());
        assert!(bind_addr(Some("127.0.0.1:9999"), Some(9001), None).is_err());
        // Hosts that are fine.
        for h in [
            "127.0.0.1",
            "localhost",
            "my-node.local",
            "::1",
            "[::1]",
            "fe80::1",
        ] {
            assert!(parse(&a(&["--host", h])).is_ok(), "{h}");
        }
        assert!(parse(&a(&["--host", "bad host"])).is_err());
        assert_eq!(bind(Some("[::1]"), Some(9001), None), "[::1]:9001");
    }

    #[test]
    fn an_unbracketed_ipv6_with_a_port_is_refused_but_a_bare_one_works() {
        // The review's example: `::1:8795` read as `[::1:8795]:9001` before.
        let e = bind_addr(None, Some(9001), Some("::1:8795")).unwrap_err();
        assert!(e.contains("brackets"), "{e}");
        assert!(bind_addr(None, None, Some("::1:8795")).is_err());
        assert!(bind_addr(None, Some(9001), Some("2001:db8::1:8795")).is_err());
        // `BIND=::1 --port 9001` keeps working, so does the bracketed spelling.
        assert_eq!(bind(None, Some(9001), Some("::1")), "[::1]:9001");
        assert_eq!(bind(None, None, Some("[::1]:8795")), "[::1]:8795");
        assert_eq!(bind(None, Some(9001), Some("[::1]")), "[::1]:9001");
        assert_eq!(bind(None, Some(9001), Some("fe80::1")), "[fe80::1]:9001");
    }

    #[test]
    fn an_unknown_argument_beats_help_and_version() {
        assert!(parse(&a(&["--bogus", "--help"])).is_err());
        assert!(parse(&a(&["--help", "--bogus"])).is_err());
        assert!(parse(&a(&["--version", "--port", "x"])).is_err());
        assert_eq!(parse(&a(&["--port", "9000", "--help"])), Ok(Parsed::Help));
    }

    #[test]
    fn sanitize_strips_control_characters_and_caps_length() {
        assert_eq!(sanitize("a\nb\r\x1b[31mc"), "a?b??[31mc");
        assert_eq!(sanitize(&"x".repeat(500)).chars().count(), 128);
    }
    #[test]
    fn blank_values_are_usage_errors_that_name_the_flag() {
        for flag in ["--allow-login", "--host", "--token-file"] {
            for blank in ["", "   ", "\t"] {
                let e = parse(&a(&[flag, blank])).expect_err(&format!("{flag} {blank:?}"));
                assert!(
                    e.contains(flag) && e.contains("empty"),
                    "{flag} {blank:?}: {e}"
                );
            }
        }
        // A blank value among good ones still fails; nothing is silently dropped.
        assert!(parse(&a(&["--allow-login", "a@example.com", "--allow-login", ""])).is_err());
    }

    #[test]
    fn a_blank_allow_login_never_loosens_mcp_allow_login() {
        // The environment restricts to one login. A blank flag must stop the start (parse error),
        // never replace that list with an empty one.
        let env = |k: &str| (k == "MCP_ALLOW_LOGIN").then(|| "only@example.com".to_string());
        assert!(parse(&a(&["--allow-login", ""])).is_err());
        let flags = run(&["--allow-login", "only@example.com"]);
        assert!(crate::auth::AuthPolicy::from_inputs(&flags, &env).is_ok());
        // Without the flag the variable still applies.
        let p = crate::auth::AuthPolicy::from_inputs(&Flags::default(), &env).unwrap();
        assert!(
            p.describe().contains("only@example.com"),
            "{}",
            p.describe()
        );
    }

    #[test]
    fn a_portless_ipv6_bind_keeps_its_host() {
        assert_eq!(bind(None, Some(9001), Some("::1")), "[::1]:9001");
        assert_eq!(bind(None, Some(9001), Some("[::1]")), "[::1]:9001");
        assert_eq!(bind(None, Some(9001), Some("fe80::1")), "[fe80::1]:9001");
        assert_eq!(bind(None, Some(9001), Some("localhost")), "localhost:9001");
        assert_eq!(bind(Some("::2"), None, Some("[::1]:8795")), "[::2]:8795");
        assert_eq!(bind(None, Some(9001), Some("[::1]:8795")), "[::1]:9001");
    }
}
