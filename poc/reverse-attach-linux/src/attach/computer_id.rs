//! Stable, collision-free computer identity (`computer_id`) for multi-computer
//! reverse-attach (`openab-computer#384`, `openab-pty#123`).
//!
//! Parity with Swift `ComputerIdentity`:
//! - Format: `[a-zA-Z0-9_-]{1,64}` without `__`
//! - Derivation: `{sanitized_host_label}-{sha256(machine_id)[0..12]}`

use std::fs;
use std::path::PathBuf;
use std::sync::OnceLock;

use sha2::{Digest, Sha256};

pub(crate) const MAX_LENGTH: usize = 64;
const MAX_LABEL_LENGTH: usize = 51;
const HASH_HEX_LENGTH: usize = 12;

static CACHED_ID: OnceLock<String> = OnceLock::new();

/// Returns the stable `computer_id` for this host, cached for the process lifetime.
pub(crate) fn current() -> String {
    CACHED_ID
        .get_or_init(|| {
            let hostname =
                read_file_trim("/proc/sys/kernel/hostname").unwrap_or_else(|| "linux".to_string());
            let machine_id = read_machine_id()
                .or_else(read_or_create_persisted_machine_id)
                .unwrap_or_else(|| hostname.clone());
            derive(&hostname, &machine_id)
        })
        .clone()
}

/// Pure derivation of `computer_id` from `hostname` and `machine_id`.
/// Shared with `conformance/reverse_attach_vectors.json` and Swift `ComputerIdentity.derive`.
pub(crate) fn derive(hostname: &str, machine_id: &str) -> String {
    let label = sanitize_host_label(hostname);
    let clean_machine = machine_id.trim().to_ascii_lowercase();
    if clean_machine.is_empty() {
        return label;
    }
    let digest = Sha256::digest(clean_machine.as_bytes());
    let mut hex = String::with_capacity(HASH_HEX_LENGTH);
    for b in &digest[..(HASH_HEX_LENGTH / 2)] {
        hex.push_str(&format!("{b:02x}"));
    }
    format!("{label}-{hex}")
}

/// Returns true iff `id` satisfies `openab-pty`'s `ComputerId` contract:
/// `[a-zA-Z0-9_-]{1,64}` without `__`.
pub(crate) fn is_valid(id: &str) -> bool {
    (1..=MAX_LENGTH).contains(&id.len())
        && !id.contains("__")
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
}

/// Sanitizes an arbitrary string into a valid `ComputerId` (`[a-zA-Z0-9_-]{1,64}`, no `__`).
#[allow(dead_code)]
pub(crate) fn sanitize(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len().min(MAX_LENGTH));
    for b in raw.bytes() {
        let allowed = b.is_ascii_alphanumeric() || b == b'_' || b == b'-';
        if allowed {
            if b == b'_' && out.ends_with('_') {
                continue;
            }
            out.push(b as char);
        } else if !out.ends_with('-') {
            out.push('-');
        }
        if out.len() >= MAX_LENGTH {
            break;
        }
    }
    let trimmed = out.trim_matches('-');
    if trimmed.is_empty() {
        "default".to_string()
    } else {
        trimmed.to_string()
    }
}

fn sanitize_host_label(raw: &str) -> String {
    let lower = raw.trim().to_ascii_lowercase();
    let stripped = lower.strip_suffix(".local").unwrap_or(&lower);
    let mut out = String::with_capacity(stripped.len().min(MAX_LABEL_LENGTH));
    let mut last_was_hyphen = false;
    for b in stripped.bytes() {
        if b.is_ascii_lowercase() || b.is_ascii_digit() {
            out.push(b as char);
            last_was_hyphen = false;
        } else if !out.is_empty() && !last_was_hyphen {
            out.push('-');
            last_was_hyphen = true;
        }
        if out.len() >= MAX_LABEL_LENGTH {
            break;
        }
    }
    let trimmed = out.trim_end_matches('-');
    if trimmed.is_empty() {
        "computer".to_string()
    } else {
        trimmed.to_string()
    }
}

fn read_file_trim(path: &str) -> Option<String> {
    let s = fs::read_to_string(path).ok()?;
    let trimmed = s.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

fn read_machine_id() -> Option<String> {
    read_file_trim("/etc/machine-id").or_else(|| read_file_trim("/var/lib/dbus/machine-id"))
}

fn persisted_machine_id_path() -> Option<PathBuf> {
    let base = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/state")))?;
    Some(base.join("oab-computer/computer-id"))
}

fn read_or_create_persisted_machine_id() -> Option<String> {
    let path = persisted_machine_id_path()?;
    if let Ok(s) = fs::read_to_string(&path) {
        let trimmed = s.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }
    // Generate a pseudo-random 128-bit hex id from OS entropy if available, else pid+time.
    let generated = if let Ok(mut f) = fs::File::open("/dev/urandom") {
        use std::io::Read;
        let mut buf = [0u8; 16];
        if f.read_exact(&mut buf).is_ok() {
            buf.iter().map(|b| format!("{b:02x}")).collect::<String>()
        } else {
            return None;
        }
    } else {
        return None;
    };
    if let Some(dir) = path.parent() {
        let _ = fs::create_dir_all(dir);
    }
    let _ = fs::write(&path, &generated);
    Some(generated)
}
