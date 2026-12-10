//! The operator's ceiling on one lease (`ttl_secs`): 24 h unless `MCP_MAX_LEASE` raises it (1 h to
//! 365 d). The macOS daemon has the same grammar (`LeaseCap.parse`, `--max-lease`), and
//! `scripts/install-prebuilt.sh` checks its `max-lease` file. All three are tested against
//! `conformance/lease_cap_vectors.json`.

pub(crate) const DEFAULT_SECS: u64 = 24 * 3600;
const MIN_SECS: u64 = 3600;
pub(crate) const MAX_SECS: u64 = 365 * 24 * 3600;
/// The longest lease an `owner` grant (shell-equivalent) may request, whatever `MCP_MAX_LEASE` allows.
pub(crate) const OWNER_MAX_SECS: u64 = 30 * 24 * 3600;

/// The longest lease `profile` may request on a daemon whose `MCP_MAX_LEASE` is `daemon_secs`. A
/// shell-equivalent profile (`owner`) is capped at `OWNER_MAX_SECS`; the others get the daemon ceiling.
pub(crate) fn ceiling(profile: &str, daemon_secs: u64) -> u64 {
    if crate::mcp::profile_is_shell_equivalent(profile) {
        daemon_secs.min(OWNER_MAX_SECS)
    } else {
        daemon_secs
    }
}

/// Whether a stored lease is longer than the 24 h default, the point where a grant is audited.
pub(crate) fn exceeds_default(secs: u64) -> bool {
    secs > DEFAULT_SECS
}

/// Whole seconds for `<digits><s|m|h|d>` inside 1 h ..= 365 d, else None. Never clamps. Only ASCII
/// digits and a lowercase unit: no sign, space, fraction or bare number.
pub(crate) fn parse(text: &str) -> Option<u64> {
    let bytes = text.as_bytes();
    if bytes.len() < 2 || bytes.len() > 10 {
        return None;
    }
    let (digits, unit) = bytes.split_at(bytes.len() - 1);
    if !digits.iter().all(u8::is_ascii_digit) {
        return None;
    }
    let per: u64 = match unit[0] {
        b's' => 1,
        b'm' => 60,
        b'h' => 3600,
        b'd' => 86400,
        _ => return None,
    };
    let n: u64 = std::str::from_utf8(digits).ok()?.parse().ok()?;
    let secs = n.checked_mul(per)?;
    (MIN_SECS..=MAX_SECS).contains(&secs).then_some(secs)
}

/// What the daemon reads from its environment at start.
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub(crate) struct Config {
    pub(crate) max_lease_secs: u64,
}

impl Config {
    pub(crate) const DEFAULT: Config = Config {
        max_lease_secs: DEFAULT_SECS,
    };

    /// `MCP_MAX_LEASE` unset is the 24 h default; set (even empty) it must parse.
    pub(crate) fn from_env_with(get: impl Fn(&str) -> Option<String>) -> Result<Config, String> {
        match get("MCP_MAX_LEASE") {
            None => Ok(Config::DEFAULT),
            Some(v) => parse(&v)
                .map(|max_lease_secs| Config { max_lease_secs })
                .ok_or_else(|| format!("MCP_MAX_LEASE {v}: must be 1h..365d")),
        }
    }

    /// Like `from_env_with` for a raw OS value: a value that is not valid UTF-8 is a startup
    /// error, never a silent fall back to the default.
    pub(crate) fn from_os_value(v: Option<std::ffi::OsString>) -> Result<Config, String> {
        match v {
            None => Ok(Config::DEFAULT),
            Some(raw) => match raw.to_str() {
                Some(s) => Config::from_env_with(|_| Some(s.to_string())),
                None => Err("MCP_MAX_LEASE: not valid UTF-8".to_string()),
            },
        }
    }

    pub(crate) fn from_env() -> Result<Config, String> {
        Config::from_os_value(std::env::var_os("MCP_MAX_LEASE"))
    }
}

#[cfg(test)]
#[path = "lease_cap_tests.rs"]
mod lease_cap_tests;
