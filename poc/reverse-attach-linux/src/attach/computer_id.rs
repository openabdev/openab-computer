//! Stable `computer_id` routing label for multi-computer reverse-attach
//! (`openab-computer#384`, `openab-computer#389`, `openab-pty#123`).
//!
//! Threat model (`#389`):
//! - `computer_id` is a **routing label, not an identity claim** or authentication boundary.
//! - It is derived from controllable inputs (hostname + machine id) and exposed in attach URLs,
//!   grant JSON, mint responses, runtime audit records (`computer={computer}`), and tool-name
//!   prefixes (`<computer>__<tool>`). Anyone who can read those surfaces learns the label, and a
//!   caller holding the admin credential can mint a secret for another computer's slot (the runtime
//!   verifies `(session, computer_id)` + secret hash, not cryptographic possession of the machine).
//! - Verifiable computer identity, if ever needed, requires its own design (keypair signing or
//!   runtime-registered certificates); a longer hash does not provide it.
//!
//! Parity with Swift `ComputerIdentity`:
//! - Format: `[a-zA-Z0-9_-]{1,64}` without `__`
//! - Derivation: `{sanitized_host_label}-{sha256(machine_id)[0..12]}`
//! - Fallback format divergence (`#389`): when `/etc/machine-id` (or `/var/lib/dbus/machine-id`)
//!   is unavailable, Linux persists 32 lowercase hex chars, whereas Swift persists a lowercase
//!   UUID string (`xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`) when `IOPlatformUUID` is unavailable.
//!   Both are SHA-256 hashed in `derive`, so the final `computer_id` format is identical.

use std::fs;
use std::io::{Read, Write};
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use sha2::{Digest, Sha256};

pub(crate) const MAX_LENGTH: usize = 64;
const MAX_LABEL_LENGTH: usize = 51;
const HASH_HEX_LENGTH: usize = 12;

static CACHED_ID: OnceLock<String> = OnceLock::new();

/// Returns the stable `computer_id` routing label for this host, cached for the process lifetime.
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
    read_or_create_persisted_machine_id_at(&path)
}

fn ensure_private_dir(dir: &Path, expected_uid: u32) -> bool {
    match rustix::fs::lstat(dir) {
        Ok(st) => {
            rustix::fs::FileType::from_raw_mode(st.st_mode) == rustix::fs::FileType::Directory
                && st.st_uid == expected_uid
                && (st.st_mode & 0o077) == 0
        }
        Err(rustix::io::Errno::NOENT) => {
            if fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(dir)
                .is_err()
            {
                return false;
            }
            if fs::set_permissions(dir, fs::Permissions::from_mode(0o700)).is_err() {
                return false;
            }
            match rustix::fs::lstat(dir) {
                Ok(st) => {
                    rustix::fs::FileType::from_raw_mode(st.st_mode)
                        == rustix::fs::FileType::Directory
                        && st.st_uid == expected_uid
                        && (st.st_mode & 0o077) == 0
                }
                Err(_) => false,
            }
        }
        Err(_) => false,
    }
}

fn random_hex_128() -> Option<String> {
    let mut f = fs::File::open("/dev/urandom").ok()?;
    let mut buf = [0u8; 16];
    f.read_exact(&mut buf).ok()?;
    Some(buf.iter().map(|b| format!("{b:02x}")).collect::<String>())
}

enum PersistedReadResult {
    Ok(String),
    NotFound,
    Invalid,
}

fn read_validated_persisted_machine_id(path: &Path, expected_uid: u32) -> PersistedReadResult {
    let fd = match rustix::fs::open(
        path,
        rustix::fs::OFlags::RDONLY
            | rustix::fs::OFlags::NOFOLLOW
            | rustix::fs::OFlags::NONBLOCK
            | rustix::fs::OFlags::CLOEXEC,
        rustix::fs::Mode::empty(),
    ) {
        Ok(fd) => fd,
        Err(rustix::io::Errno::NOENT) => return PersistedReadResult::NotFound,
        Err(_) => return PersistedReadResult::Invalid,
    };
    let Ok(st) = rustix::fs::fstat(&fd) else {
        return PersistedReadResult::Invalid;
    };
    if rustix::fs::FileType::from_raw_mode(st.st_mode) != rustix::fs::FileType::RegularFile
        || st.st_uid != expected_uid
        || (st.st_mode & 0o077) != 0
    {
        return PersistedReadResult::Invalid;
    }
    let mut text = String::new();
    if fs::File::from(fd)
        .take(256)
        .read_to_string(&mut text)
        .is_err()
    {
        return PersistedReadResult::Invalid;
    }
    let trimmed = text.trim();
    if trimmed.is_empty() {
        // Do not silently overwrite an existing blank file.
        return PersistedReadResult::Invalid;
    }
    PersistedReadResult::Ok(trimmed.to_string())
}

/// Hardened persisted fallback machine-id reader/creator (#389):
/// - Created directory uses mode `0700` and created file uses mode `0600`; existing
///   directory/file is accepted iff it is a non-symlink owned by `geteuid()` with no
///   group/other bits (`(mode & 0o077) == 0`, e.g. `0700`/`0500` dir or `0600`/`0400` file).
/// - Legacy fallback dirs/files with group/other bits (e.g. `0755`/`0644`) are intentionally
///   rejected (fail-closed) rather than silently `chmod`-migrated.
/// - Existing file is opened with `O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`.
/// - An existing blank file is rejected (`None`) rather than silently overwritten.
/// - New files are created via `O_CREAT | O_EXCL | O_NOFOLLOW` mode `0600` and published with
///   `renameat_with(RenameFlags::NOREPLACE)` so concurrent creators never overwrite each other;
///   a creator that loses with `EEXIST` unlinks its temp file and re-reads the winner's file.
fn read_or_create_persisted_machine_id_at(path: &Path) -> Option<String> {
    read_or_create_persisted_machine_id_at_with_hooks(
        path,
        rustix::process::geteuid().as_raw(),
        || {},
    )
}

fn read_or_create_persisted_machine_id_at_with_hooks(
    path: &Path,
    expected_uid: u32,
    before_publish: impl FnOnce(),
) -> Option<String> {
    let dir = path.parent()?;
    let file_name = path.file_name()?;
    if !ensure_private_dir(dir, expected_uid) {
        return None;
    }

    match read_validated_persisted_machine_id(path, expected_uid) {
        PersistedReadResult::Ok(existing) => return Some(existing),
        PersistedReadResult::Invalid => return None,
        PersistedReadResult::NotFound => {}
    }

    let generated = random_hex_128()?;
    let tmp_name = format!(
        "computer-id.tmp.{}.{}",
        std::process::id(),
        random_hex_128().unwrap_or_default()
    );
    let tmp = dir.join(&tmp_name);
    let tmp_fd = rustix::fs::open(
        &tmp,
        rustix::fs::OFlags::WRONLY
            | rustix::fs::OFlags::CREATE
            | rustix::fs::OFlags::EXCL
            | rustix::fs::OFlags::NOFOLLOW
            | rustix::fs::OFlags::CLOEXEC,
        rustix::fs::Mode::from_raw_mode(0o600),
    )
    .ok()?;
    let mut f = fs::File::from(tmp_fd);
    if f.write_all(generated.as_bytes()).is_err()
        || f.set_permissions(fs::Permissions::from_mode(0o600))
            .is_err()
        || f.sync_all().is_err()
    {
        drop(f);
        let _ = fs::remove_file(&tmp);
        return None;
    }
    drop(f);

    let dir_fd = match rustix::fs::open(
        dir,
        rustix::fs::OFlags::RDONLY
            | rustix::fs::OFlags::DIRECTORY
            | rustix::fs::OFlags::NOFOLLOW
            | rustix::fs::OFlags::CLOEXEC,
        rustix::fs::Mode::empty(),
    ) {
        Ok(fd) => fd,
        Err(_) => {
            let _ = fs::remove_file(&tmp);
            return None;
        }
    };

    before_publish();

    match rustix::fs::renameat_with(
        &dir_fd,
        &tmp_name,
        &dir_fd,
        file_name,
        rustix::fs::RenameFlags::NOREPLACE,
    ) {
        Ok(()) => Some(generated),
        Err(rustix::io::Errno::EXIST) => {
            let _ = fs::remove_file(&tmp);
            match read_validated_persisted_machine_id(path, expected_uid) {
                PersistedReadResult::Ok(winner) => Some(winner),
                _ => None,
            }
        }
        Err(_) => {
            let _ = fs::remove_file(&tmp);
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Self {
            let suffix = random_hex_128().unwrap_or_else(|| format!("{}", std::process::id()));
            let p = std::env::temp_dir().join(format!("oab-cid-test-{label}-{suffix}"));
            fs::create_dir_all(&p).unwrap();
            Self(p)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn mode(p: &Path) -> u32 {
        fs::symlink_metadata(p).unwrap().permissions().mode() & 0o777
    }

    #[test]
    fn creates_private_dir_0700_and_file_0600_and_reuses_value() {
        let root = TempDir::new("create");
        let dir = root.0.join("oab-computer");
        let file = dir.join("computer-id");

        let first = read_or_create_persisted_machine_id_at(&file).expect("should create");
        assert_eq!(first.len(), 32);
        assert!(first
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')));
        assert_eq!(mode(&dir), 0o700);
        assert_eq!(mode(&file), 0o600);

        let second = read_or_create_persisted_machine_id_at(&file).expect("should reuse");
        assert_eq!(second, first);
    }

    #[test]
    fn reads_existing_0600_file_and_trims_whitespace() {
        let root = TempDir::new("read");
        let dir = root.0.join("oab-computer");
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let file = dir.join("computer-id");
        fs::write(&file, "  abc-123-def \n").unwrap();
        fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();

        assert_eq!(
            read_or_create_persisted_machine_id_at(&file).as_deref(),
            Some("abc-123-def")
        );
    }

    #[test]
    fn rejects_file_with_group_or_other_permissions_without_overwriting() {
        let root = TempDir::new("bad-mode");
        let dir = root.0.join("oab-computer");
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let file = dir.join("computer-id");
        fs::write(&file, "original-id").unwrap();
        fs::set_permissions(&file, fs::Permissions::from_mode(0o644)).unwrap();

        assert_eq!(read_or_create_persisted_machine_id_at(&file), None);
        assert_eq!(fs::read_to_string(&file).unwrap(), "original-id");
    }

    #[test]
    fn rejects_symlink_file_without_following_or_overwriting() {
        let root = TempDir::new("symlink-file");
        let dir = root.0.join("oab-computer");
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let target = root.0.join("target-id");
        fs::write(&target, "secret-target").unwrap();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o600)).unwrap();

        let link = dir.join("computer-id");
        symlink(&target, &link).unwrap();

        assert_eq!(read_or_create_persisted_machine_id_at(&link), None);
        assert!(fs::symlink_metadata(&link)
            .unwrap()
            .file_type()
            .is_symlink());
    }

    #[test]
    fn rejects_blank_file_without_overwriting() {
        let root = TempDir::new("blank");
        let dir = root.0.join("oab-computer");
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let file = dir.join("computer-id");
        fs::write(&file, "   \n").unwrap();
        fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();

        assert_eq!(read_or_create_persisted_machine_id_at(&file), None);
        assert_eq!(fs::read_to_string(&file).unwrap(), "   \n");
    }

    #[test]
    fn rejects_directory_with_group_or_other_permissions() {
        let root = TempDir::new("bad-dir-mode");
        let dir = root.0.join("oab-computer");
        fs::DirBuilder::new().mode(0o755).create(&dir).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        let file = dir.join("computer-id");

        assert_eq!(read_or_create_persisted_machine_id_at(&file), None);
        assert!(!file.exists());
    }

    #[test]
    fn rejects_symlink_directory() {
        let root = TempDir::new("symlink-dir");
        let real = root.0.join("real");
        fs::DirBuilder::new().mode(0o700).create(&real).unwrap();
        let link = root.0.join("oab-computer");
        symlink(&real, &link).unwrap();
        let file = link.join("computer-id");

        assert_eq!(read_or_create_persisted_machine_id_at(&file), None);
    }

    #[test]
    fn rejects_directory_at_file_path() {
        let root = TempDir::new("dir-at-file");
        let dir = root.0.join("oab-computer");
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let file_as_dir = dir.join("computer-id");
        fs::DirBuilder::new()
            .mode(0o700)
            .create(&file_as_dir)
            .unwrap();

        assert_eq!(read_or_create_persisted_machine_id_at(&file_as_dir), None);
    }

    #[test]
    fn rejects_zero_byte_blank_file_without_overwriting() {
        let root = TempDir::new("zero-byte");
        let dir = root.0.join("oab-computer");
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let file = dir.join("computer-id");
        fs::write(&file, b"").unwrap();
        fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();

        assert_eq!(read_or_create_persisted_machine_id_at(&file), None);
        assert_eq!(fs::metadata(&file).unwrap().len(), 0);
    }

    #[test]
    fn rejects_owner_mismatch_file_and_directory_without_overwriting() {
        let root = TempDir::new("owner-mismatch");
        let dir = root.0.join("oab-computer");
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let file = dir.join("computer-id");
        let wrong_uid = rustix::process::geteuid().as_raw().wrapping_add(1);

        // Directory owner mismatch: must not create file.
        assert_eq!(
            read_or_create_persisted_machine_id_at_with_hooks(&file, wrong_uid, || {}),
            None
        );
        assert!(!file.exists());

        // File owner mismatch: must reject without overwriting.
        fs::write(&file, "existing-id").unwrap();
        fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
        assert_eq!(
            read_or_create_persisted_machine_id_at_with_hooks(&file, wrong_uid, || {}),
            None
        );
        assert_eq!(fs::read_to_string(&file).unwrap(), "existing-id");
    }

    #[test]
    fn concurrent_first_create_race_returns_single_winner_id() {
        use std::sync::{Arc, Barrier};

        let root = TempDir::new("race");
        let dir = root.0.join("oab-computer");
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        let file = dir.join("computer-id");

        let barrier = Arc::new(Barrier::new(2));
        let uid = rustix::process::geteuid().as_raw();

        let f1 = file.clone();
        let b1 = Arc::clone(&barrier);
        let t1 = std::thread::spawn(move || {
            read_or_create_persisted_machine_id_at_with_hooks(&f1, uid, || {
                b1.wait();
            })
        });

        let f2 = file.clone();
        let b2 = Arc::clone(&barrier);
        let t2 = std::thread::spawn(move || {
            read_or_create_persisted_machine_id_at_with_hooks(&f2, uid, || {
                b2.wait();
            })
        });

        let id1 = t1.join().unwrap().expect("thread 1 should succeed");
        let id2 = t2.join().unwrap().expect("thread 2 should succeed");
        assert_eq!(id1, id2, "loser must re-read and return winner's ID");
        assert_eq!(fs::read_to_string(&file).unwrap(), id1);
        assert_eq!(mode(&file), 0o600);
        let entries: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(entries, vec!["computer-id"]);
    }
}
