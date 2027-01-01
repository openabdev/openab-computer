//! Test helpers for fixtures that write an executable and then run it (#147, #254).
//!
//! Linux refuses to `exec` a file that any process still holds open for writing (`ETXTBSY`). In a
//! multi-threaded test runner, opening a fixture for writing in the parent process allows another
//! thread's concurrent `fork()`/`clone()` to inherit the write descriptor. `write_exec` avoids
//! this by writing and `chmod`ing the executable inside a single-threaded child process and waiting
//! for it to exit, so no parent write descriptor ever exists. Only the test helpers retry
//! (`spawn_retry`), and only on `ETXTBSY`; production code never retries.

use std::io::{self, Write};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

/// `ETXTBSY` ("text file busy") on Linux.
const ETXTBSY: i32 = 26;

/// The prefix of every transient unit a test may create, so one `list-units 'oab-l4-test-*'`
/// covers them all (self-test, probe and browser units share it).
pub(crate) const TEST_UNIT_PREFIX: &str = "oab-l4-test";

/// Writes `bytes` to a new file with mode 0755 in a single-threaded child process, and returns
/// only after that child exits. Because the multi-threaded test runner never opens `path` for
/// writing, no concurrent `fork()`/`clone()` in another test thread can inherit a write descriptor
/// to `path` (eliminating the `copy_files()` -> `attach_pid()` `ETXTBSY` race window).
pub(crate) fn write_exec(path: &Path, bytes: &[u8]) {
    // A fixture may be rewritten; unlink first so a still-running old copy is not written to.
    let _ = std::fs::remove_file(path);
    let mut child = Command::new("/bin/sh")
        .args(["-c", "cat > \"$1\" && chmod 0755 \"$1\"", "_"])
        .arg(path)
        .stdin(Stdio::piped())
        .spawn()
        .unwrap();
    {
        let mut stdin = child.stdin.take().unwrap();
        stdin.write_all(bytes).unwrap();
    }
    let st = child.wait().unwrap();
    assert!(
        st.success(),
        "write_exec failed for {}: {st}",
        path.display()
    );
}

/// Copies `src` to `dst` as an executable, through memory (not `fs::copy`, which leaves the
/// destination open while it copies and whose mode follows the source).
pub(crate) fn copy_exec(src: &Path, dst: &Path) {
    let bytes = std::fs::read(src).unwrap();
    write_exec(dst, &bytes);
}

/// `spawn`, retried on `ETXTBSY` only, for at most 10 s.
pub(crate) fn spawn_retry(c: &mut Command) -> io::Result<Child> {
    retry_busy(Duration::from_secs(10), || c.spawn())
}

/// Runs `attempt` until it does not fail with `ETXTBSY` or `limit` has passed. Any other error
/// returns at once.
fn retry_busy<T>(limit: Duration, mut attempt: impl FnMut() -> io::Result<T>) -> io::Result<T> {
    let end = Instant::now() + limit;
    let mut pause = 10;
    loop {
        match attempt() {
            Err(e) if e.raw_os_error() == Some(ETXTBSY) && Instant::now() < end => {
                std::thread::sleep(Duration::from_millis(pause));
                pause = (pause * 2).min(50);
            }
            r => return r,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::tests::TempDir;
    use std::cell::Cell;

    #[test]
    fn retry_busy_retries_etxtbsy_only() {
        let n = Cell::new(0);
        let r = retry_busy(Duration::from_secs(5), || {
            n.set(n.get() + 1);
            if n.get() < 3 {
                Err(io::Error::from_raw_os_error(ETXTBSY))
            } else {
                Ok(n.get())
            }
        });
        assert_eq!(r.unwrap(), 3);

        let n = Cell::new(0);
        let r: io::Result<()> = retry_busy(Duration::from_secs(5), || {
            n.set(n.get() + 1);
            Err(io::Error::from_raw_os_error(2))
        });
        assert_eq!(r.unwrap_err().raw_os_error(), Some(2));
        assert_eq!(n.get(), 1, "another error is not retried");
    }

    #[test]
    fn retry_busy_gives_up_at_the_deadline() {
        let start = Instant::now();
        let r: io::Result<()> = retry_busy(Duration::from_millis(150), || {
            Err(io::Error::from_raw_os_error(ETXTBSY))
        });
        assert_eq!(r.unwrap_err().raw_os_error(), Some(ETXTBSY));
        assert!(start.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn a_written_executable_runs_the_first_time_under_concurrent_forks() {
        let t = TempDir::new();
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let forkers: Vec<_> = (0..3)
            .map(|_| {
                let stop = stop.clone();
                std::thread::spawn(move || {
                    while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                        let _ = Command::new("/bin/true").status();
                        std::thread::sleep(Duration::from_millis(1));
                    }
                })
            })
            .collect();
        for i in 0..100 {
            let p = t.path.join(format!("x{i}"));
            write_exec(&p, b"#!/bin/sh\nexit 0\n");
            // No retry here: the helper alone must make the first exec safe.
            let st = Command::new(&p).status().unwrap();
            assert!(st.success());
        }
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        for f in forkers {
            f.join().unwrap();
        }
    }
}
