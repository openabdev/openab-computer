//! The owner passphrase: the second factor for owner grant creation on Linux.
//!
//! `oab-computer owner init-passphrase` generates a random passphrase, writes only a salted SHA-256 of it to
//! `owner.passphrase` beside the owner socket (mode 0600), and prints the passphrase once. The human types it
//! at `oab-computer owner create`, and the daemon checks it before any owner grant is created.
//!
//! Every failure refuses: a missing file, a file that is not a regular file or is readable by others, a file
//! that does not parse, or a passphrase that does not match. There is no resume path, so the check runs only
//! at creation.
//!
//! Residual risk: a process running as the same uid can replace `owner.passphrase` with the hash of a value it
//! chose, and then create owner grants. Linux has no system prompt to stop that, so this is documented, not fixed.

use std::fs::{self, File, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

use serde_json::{json, Value};
use sha2::{Digest, Sha256};

/// File name beside `owner.sock`.
const FILE: &str = "owner.passphrase";
/// Bytes of randomness in the passphrase and in the salt.
const RANDOM_BYTES: usize = 16;

pub(crate) const NOT_SET: &str =
    "owner passphrase is not set; run `oab-computer owner init-passphrase` first";
pub(crate) const WRONG: &str = "owner passphrase is wrong";
pub(crate) const UNREADABLE: &str =
    "owner passphrase file is missing its contents or permissions; refusing";

/// Where the verifier lives for a daemon whose owner socket is at `socket`.
pub(crate) fn verifier_path(socket: &Path) -> Option<PathBuf> {
    socket.parent().map(|dir| dir.join(FILE))
}

/// Generate a passphrase, store its verifier at `path` (refusing to replace an existing file), and return the
/// passphrase so the caller can show it once. The returned value is never written anywhere else.
pub(crate) fn init(path: &Path) -> Result<String, String> {
    if let Some(dir) = path.parent() {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)
            .map_err(|e| format!("creating {}: {e}", dir.display()))?;
    }
    let salt = random::<RANDOM_BYTES>()?;
    let passphrase = hex(&random::<RANDOM_BYTES>()?);
    let record = json!({
        "v": 1,
        "salt": hex(&salt),
        "hash": hex(&digest(&salt, passphrase.as_bytes())),
    })
    .to_string();
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .map_err(|e| match e.kind() {
            ErrorKind::AlreadyExists => format!(
                "an owner passphrase already exists at {}; remove it to make a new one",
                path.display()
            ),
            _ => format!("writing {}: {e}", path.display()),
        })?;
    file.write_all(record.as_bytes())
        .and_then(|()| file.sync_all())
        .map_err(|e| format!("writing {}: {e}", path.display()))?;
    Ok(passphrase)
}

/// Check `passphrase` against the verifier at `path`. The reason on refusal is a fixed phrase.
pub(crate) fn verify(path: &Path, passphrase: &str) -> Result<(), &'static str> {
    let meta = fs::symlink_metadata(path).map_err(|e| match e.kind() {
        ErrorKind::NotFound => NOT_SET,
        _ => UNREADABLE,
    })?;
    if !meta.is_file() || meta.permissions().mode() & 0o077 != 0 {
        return Err(UNREADABLE);
    }
    let text = fs::read_to_string(path).map_err(|_| UNREADABLE)?;
    let record: Value = serde_json::from_str(&text).map_err(|_| UNREADABLE)?;
    if record["v"].as_u64() != Some(1) {
        return Err(UNREADABLE);
    }
    let salt = record["salt"].as_str().and_then(unhex).ok_or(UNREADABLE)?;
    let want = record["hash"].as_str().and_then(unhex).ok_or(UNREADABLE)?;
    if constant_time_eq(&digest(&salt, passphrase.as_bytes()), &want) {
        Ok(())
    } else {
        Err(WRONG)
    }
}

fn digest(salt: &[u8], passphrase: &[u8]) -> Vec<u8> {
    let mut hasher = Sha256::new();
    hasher.update(salt);
    hasher.update(passphrase);
    hasher.finalize().to_vec()
}

fn random<const N: usize>() -> Result<[u8; N], String> {
    let mut buf = [0u8; N];
    File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut buf))
        .map_err(|e| format!("random source: {e}"))?;
    Ok(buf)
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn unhex(text: &str) -> Option<Vec<u8>> {
    if !text.len().is_multiple_of(2) {
        return None;
    }
    (0..text.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(text.get(i..i + 2)?, 16).ok())
        .collect()
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("oab-owner-pass-{}-{tag}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        dir.join(FILE)
    }

    #[test]
    fn init_then_verify_accepts_the_printed_passphrase_and_refuses_others() {
        let path = scratch("ok");
        let pass = init(&path).unwrap();
        assert_eq!(pass.len(), RANDOM_BYTES * 2);
        assert_eq!(verify(&path, &pass), Ok(()));
        assert_eq!(verify(&path, "not-the-passphrase"), Err(WRONG));
        assert_eq!(verify(&path, ""), Err(WRONG));
        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn the_file_holds_no_plaintext_passphrase() {
        let path = scratch("hash-only");
        let pass = init(&path).unwrap();
        let text = fs::read_to_string(&path).unwrap();
        assert!(
            !text.contains(&pass),
            "the verifier file holds the passphrase"
        );
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn init_refuses_to_replace_an_existing_verifier() {
        let path = scratch("replace");
        init(&path).unwrap();
        let err = init(&path).unwrap_err();
        assert!(err.contains("already exists"), "{err}");
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn a_missing_file_fails_closed_as_not_set() {
        let path = scratch("missing");
        assert_eq!(verify(&path, "anything"), Err(NOT_SET));
    }

    #[test]
    fn a_file_readable_by_others_fails_closed() {
        let path = scratch("wide");
        let pass = init(&path).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        assert_eq!(verify(&path, &pass), Err(UNREADABLE));
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn a_malformed_file_fails_closed() {
        let path = scratch("bad");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, b"{\"v\":2}").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        assert_eq!(verify(&path, "anything"), Err(UNREADABLE));
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn a_symlink_is_not_followed() {
        let path = scratch("link");
        let pass = init(&path).unwrap();
        let moved = path.with_extension("real");
        fs::rename(&path, &moved).unwrap();
        std::os::unix::fs::symlink(&moved, &path).unwrap();
        assert_eq!(verify(&path, &pass), Err(UNREADABLE));
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }
}
