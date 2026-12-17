use super::*;
use std::process::Command;

/// A `$` that is not half of a `$$` pair: systemd would try to expand it.
fn lone_dollar(s: &str) -> bool {
    let mut it = s.chars().peekable();
    while let Some(c) = it.next() {
        if c == '$' {
            if it.peek() == Some(&'$') {
                it.next();
            } else {
                return true;
            }
        }
    }
    false
}

// ---- the argv ---------------------------------------------------------------------------------

#[test]
fn the_probe_argv_has_no_lone_dollar_and_no_percent_for_systemd_to_read() {
    // The scripts themselves are full of `$`, and have no `%`.
    assert!(lone_dollar(BASE_SCRIPT) && lone_dollar(MOUNT_SCRIPT));
    assert!(!BASE_SCRIPT.contains('%') && !MOUNT_SCRIPT.contains('%'));
    let args = vec![
        "$HOME".to_string(),
        "a${b}c".to_string(),
        "x$$y".to_string(),
    ];
    for script in [BASE_SCRIPT, MOUNT_SCRIPT] {
        let a = probe_argv("oab-x-probe-0", &[], script, &args).unwrap();
        for w in &a {
            assert!(!lone_dollar(w), "{w}");
            assert!(!w.contains('%'), "{w}");
        }
    }
}

#[test]
fn a_percent_in_any_piece_means_no_probe_is_started() {
    let props = vec!["ReadWritePaths=/a%h".to_string()];
    assert!(probe_argv("oab-x-probe-0", &props, BASE_SCRIPT, &[]).is_none());
    assert!(probe_argv("oab-x-probe-0", &[], BASE_SCRIPT, &["100%".into()]).is_none());
    assert!(probe_argv("oab-x-probe-0", &[], "echo %d", &[]).is_none());
    assert!(probe_argv("oab-x-probe-0", &[], BASE_SCRIPT, &["ok".into()]).is_some());
}

#[test]
fn the_probe_command_is_env_i_sh_c_and_host_values_are_only_positional() {
    let props = unit::base_props_for(1 << 30, 100, unit::BaseHardening::Full);
    let a = probe_argv(
        "oab-x-probe-0",
        &props,
        BASE_SCRIPT,
        &[
            "SENTINEL-1".into(),
            "SENTINEL-2".into(),
            "SENTINEL-3".into(),
        ],
    )
    .unwrap();
    let dash = a.iter().position(|x| x == "--").unwrap();
    assert_eq!(
        &a[dash + 1..dash + 5],
        ["/usr/bin/env", "-i", "/bin/sh", "-c"]
    );
    let script = &a[dash + 5];
    assert_eq!(*script, escape(BASE_SCRIPT));
    assert!(
        !script.contains("SENTINEL"),
        "a host value is inside the script text"
    );
    assert_eq!(a[dash + 6], "sh");
    assert_eq!(&a[dash + 7..], ["SENTINEL-1", "SENTINEL-2", "SENTINEL-3"]);
    // Bounded, transient, collected, and carrying exactly the production list.
    assert!(a.windows(2).any(|w| w == ["-p", "RuntimeMaxSec=20"]));
    assert!(
        a.contains(&"--collect".to_string()) && a.contains(&"--unit=oab-x-probe-0".to_string())
    );
    let carried: Vec<&String> = a[..dash]
        .windows(2)
        .filter(|w| w[0] == "-p" && w[1] != "RuntimeMaxSec=20")
        .map(|w| &w[1])
        .collect();
    assert_eq!(carried, props.iter().collect::<Vec<_>>());
}

#[test]
fn the_scripts_use_shell_builtins_only() {
    let external = [
        "awk", "sed", "grep", "cat ", "cut ", "tr ", "head", "tail", "ls ", "find", "python",
        "perl", "curl", "wget", "touch", "mkdir", "rm ",
    ];
    for w in external {
        assert!(!BASE_SCRIPT.contains(w), "{w} in the base script");
        assert!(!MOUNT_SCRIPT.contains(w), "{w} in the mount script");
    }
    assert!(!BASE_SCRIPT.contains("stat ") && !MOUNT_SCRIPT.contains("stat "));
    assert!(!BASE_SCRIPT.contains("/usr/bin/") && !MOUNT_SCRIPT.contains("/usr/bin/"));
    // Nothing the probes do writes a file or opens a port.
    for s in [BASE_SCRIPT, MOUNT_SCRIPT] {
        assert!(!s.contains(">>"), "{s}");
        for tail in s.split('>').skip(1) {
            let t = tail.trim_start();
            assert!(
                t.starts_with("/dev/null") || t.starts_with('&'),
                "a redirect to {t:.20}"
            );
        }
        assert!(!s.contains("--port") && !s.contains("8794"));
    }
}

// ---- the parser -------------------------------------------------------------------------------

#[test]
fn the_parser_accepts_only_known_tokens_and_values() {
    let all = "no_new_privs=1\nseccomp_filter=1\numask=1\nmemory_max=na\ntasks_max=0\n\
               kernel_tunables=1\ncontrol_groups=1\nkernel_modules=1\n";
    let v = parse(all, &BASE_TOKENS).unwrap();
    assert_eq!(v[3], Val::Na);
    assert_eq!(v[4], Val::Zero);
    assert_eq!(v[0], Val::One);
    // A missing token reads Na, not One.
    let v = parse("umask=1\n", &BASE_TOKENS).unwrap();
    assert_eq!(v[2], Val::One);
    assert!(v.iter().enumerate().all(|(i, x)| i == 2 || *x == Val::Na));
    for bad in [
        "bogus=1\n",
        "umask=2\n",
        "umask=yes\n",
        "umask\n",
        "umask=1\numask=0\n",
        "umask=1\numask=1\n",
        "umask=1 extra\n",
        "NO_NEW_PRIVS=1\n",
        "",
        "\n\n",
    ] {
        assert!(parse(bad, &BASE_TOKENS).is_none(), "{bad:?}");
    }
    // Tokens of the other tier are unknown here.
    assert!(parse("private_tmp=1\n", &BASE_TOKENS).is_none());
    assert!(parse("private_tmp=1\n", &MOUNT_TOKENS).is_some());
}

#[test]
fn a_flood_of_output_is_not_a_result() {
    let line = "umask=1\n";
    let flood = line.repeat(64 * 1024 / line.len() + 1);
    assert!(flood.len() >= 64 * 1024);
    assert!(parse(&flood, &BASE_TOKENS).is_none());
}

// ---- the reporting rule -----------------------------------------------------------------------

fn base(v: Val) -> BaseVals {
    [v; BASE_TOKENS.len()]
}

#[test]
fn a_tier_is_verified_only_when_every_token_is_one() {
    let mut t = Tiers {
        base: Some(base(Val::One)),
        mount: MountTier::Applied([Val::One; 4]),
    };
    assert_eq!(t.base_state(), "verified");
    assert_eq!(t.mount_state(), "verified");
    assert_eq!(t.unverified_text(), "none");
    // `na` and `0` are both "not verified".
    for v in [Val::Na, Val::Zero] {
        t.mount = MountTier::Applied([Val::One; 4]);
        let mut b = base(Val::One);
        b[3] = v;
        t.base = Some(b);
        assert_eq!(t.base_state(), "partial");
        assert_eq!(t.unverified_tokens(), ["memory_max"]);
        let mut m = [Val::One; 4];
        m[1] = v;
        t.mount = MountTier::Applied(m);
        assert_eq!(t.mount_state(), "partial");
        assert_eq!(t.unverified_tokens(), ["memory_max", "protect_home"]);
        assert_eq!(t.unverified_text(), "memory_max,protect_home");
    }
}

#[test]
fn the_states_of_a_dropped_missing_and_unprobed_tier() {
    assert_eq!(Tiers::NONE.base_state(), "not_checked");
    assert_eq!(Tiers::NONE.mount_state(), "not_checked");
    assert_eq!(Tiers::NONE.unverified_text(), "not_checked");
    let t = Tiers {
        base: Some(base(Val::One)),
        mount: MountTier::Dropped,
    };
    assert_eq!(t.mount_state(), "dropped");
    // A dropped tier is not applied, so its tokens are not listed.
    assert_eq!(t.unverified_text(), "none");
    let t = Tiers {
        base: Some(base(Val::One)),
        mount: MountTier::NotApplicable,
    };
    assert_eq!(t.mount_state(), "not_applicable");
    assert_eq!(
        t.log_line(),
        "browser: hardening base=verified mount=not_applicable unverified=none"
    );
}

#[test]
fn the_unverified_list_only_ever_holds_tokens_of_the_fixed_vocabulary() {
    let t = Tiers {
        base: Some(base(Val::Zero)),
        mount: MountTier::Applied([Val::Na; 4]),
    };
    let all: Vec<&str> = BASE_TOKENS
        .iter()
        .chain(MOUNT_TOKENS.iter())
        .copied()
        .collect();
    assert_eq!(t.unverified_tokens(), all);
    for tok in t.unverified_tokens() {
        assert!(tok.bytes().all(|b| b.is_ascii_lowercase() || b == b'_'));
    }
}

#[test]
fn the_mount_state_of_a_mode_never_overstates() {
    // The constants carry no probe results, so they read "not checked", never "verified".
    assert_eq!(crate::containment::SYSTEMD.tiers, Tiers::NONE);
    assert_eq!(crate::containment::SYSTEMD_MOUNT.tiers, Tiers::NONE);
}

#[test]
fn host_mount_options_are_read_from_mountinfo() {
    let t = "25 1 0:22 / /etc rw,relatime - ext4 /dev/x rw\n\
             26 25 0:23 / /etc ro,nosuid,relatime shared:1 - ext4 /dev/x rw\n\
             27 1 0:24 / /usr rw - ext4 /dev/x rw\n";
    assert!(host_mount_is_ro(t, "/etc"), "the top mount wins");
    assert!(!host_mount_is_ro(t, "/usr"));
    assert!(!host_mount_is_ro(t, "/nope"));
    assert!(!host_mount_is_ro("garbage\n", "/etc"));
}

// ---- the scripts, run directly in a shell -----------------------------------------------------
//
// The scripts are plain shell with positional parameters, so their logic is tested here without a
// unit. What a unit adds (the effect of each property) is measured by the ignored tests of
// `containment_tests`.

fn run_script(script: &str, pre: &str, args: &[&str]) -> Vec<Val> {
    let text = format!("{pre}\n{script}");
    let out = Command::new("/bin/sh")
        .arg("-c")
        .arg(&text)
        .arg("sh")
        .args(args)
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    let toks = if script == BASE_SCRIPT {
        &BASE_TOKENS[..]
    } else {
        &MOUNT_TOKENS[..]
    };
    parse(&String::from_utf8(out.stdout).unwrap(), toks).expect("a parsable answer")
}

const NO_MOUNTINFO: &str = "/nonexistent-oab-mountinfo";

#[test]
fn the_base_script_reads_the_umask_and_never_answers_outside_the_vocabulary() {
    let v = run_script(BASE_SCRIPT, "umask 077", &[NO_MOUNTINFO, "100", "100", "-"]);
    assert_eq!(v.len(), BASE_TOKENS.len());
    assert_eq!(v[2], Val::One, "umask 077");
    let v = run_script(BASE_SCRIPT, "umask 022", &[NO_MOUNTINFO, "100", "100", "-"]);
    assert_eq!(v[2], Val::Zero, "umask 022");
    // No modules directory was passed and no mount table could be read: `na`.
    assert_eq!(v[7], Val::Na);
    assert_eq!(v[5], Val::Na);
    assert_eq!(v[6], Val::Na);
    // A directory this user can traverse is "not protected".
    let v = run_script(BASE_SCRIPT, "", &[NO_MOUNTINFO, "100", "100", "/"]);
    assert_eq!(v[7], Val::Zero);
    // A requested limit that is not the file's content is never `1`.
    let v = run_script(BASE_SCRIPT, "", &[NO_MOUNTINFO, "not-a-limit", "nope", "-"]);
    assert_ne!(v[3], Val::One);
    assert_ne!(v[4], Val::One);
}

fn mountinfo_file(t: &crate::state::tests::TempDir, text: &str) -> String {
    let p = t.path.join("mountinfo");
    std::fs::write(&p, text).unwrap();
    p.to_str().unwrap().to_string()
}

#[test]
fn the_base_script_reads_read_only_mounts_from_the_mount_table() {
    let t = crate::state::tests::TempDir::new();
    let ro = mountinfo_file(
        &t,
        "30 25 0:27 / /proc/sys ro,nosuid,nodev,noexec,relatime - proc proc rw\n\
         31 25 0:28 / /sys/fs/cgroup ro,nosuid,nodev,noexec,relatime - cgroup2 cgroup2 rw\n",
    );
    let v = run_script(BASE_SCRIPT, "", &[&ro, "1", "1", "-"]);
    assert_eq!((v[5], v[6]), (Val::One, Val::One));
    let rw = mountinfo_file(
        &t,
        "30 25 0:27 / /proc/sys rw,nosuid,nodev,noexec,relatime - proc proc rw\n\
         31 25 0:28 / /sys/fs/cgroup rw,nosuid,nodev,noexec,relatime - cgroup2 cgroup2 rw\n",
    );
    let v = run_script(BASE_SCRIPT, "", &[&rw, "1", "1", "-"]);
    assert_eq!((v[5], v[6]), (Val::Zero, Val::Zero));
    // `ro` as a substring of another option is not read-only.
    let tricky = mountinfo_file(
        &t,
        "30 25 0:27 / /proc/sys rw,nosuid,errors=remount-ro - proc proc rw\n",
    );
    let v = run_script(BASE_SCRIPT, "", &[&tricky, "1", "1", "-"]);
    assert_eq!(v[5], Val::Zero);
    // No entry at all for the mount point: it cannot be shown either way.
    let none = mountinfo_file(&t, "27 1 0:24 / /usr rw - ext4 /dev/x rw\n");
    let v = run_script(BASE_SCRIPT, "", &[&none, "1", "1", "-"]);
    assert_eq!((v[5], v[6]), (Val::Na, Val::Na));
}

#[test]
fn the_mount_script_reads_the_private_tmp_and_the_read_only_etc_from_the_mount_table() {
    let t = crate::state::tests::TempDir::new();
    let dir = t.path.to_str().unwrap().to_string();
    let private = mountinfo_file(
        &t,
        "40 25 8:2 /tmp/systemd-private-abc-oab-x.service-q/tmp /tmp rw,relatime - ext4 /dev/x rw\n\
         41 25 8:2 /etc /etc ro,relatime - ext4 /dev/x rw\n",
    );
    let v = run_script(MOUNT_SCRIPT, "", &[&private, &dir, "0", &dir]);
    assert_eq!((v[0], v[2]), (Val::One, Val::One));
    // The host's own /etc being read-only means the property cannot be shown.
    let v = run_script(MOUNT_SCRIPT, "", &[&private, &dir, "1", &dir]);
    assert_eq!(v[2], Val::Na);
    // An ordinary /tmp and a writable /etc: the effects are absent.
    let plain = mountinfo_file(&t, "40 25 8:2 / /tmp rw,relatime - ext4 /dev/x rw\n");
    let v = run_script(MOUNT_SCRIPT, "", &[&plain, &dir, "0", &dir]);
    assert_eq!((v[0], v[2]), (Val::Zero, Val::Zero));
    // No mount table: neither can be shown.
    let v = run_script(MOUNT_SCRIPT, "", &[NO_MOUNTINFO, &dir, "0", &dir]);
    assert_eq!((v[0], v[2]), (Val::Na, Val::Na));
}

#[test]
fn the_mount_script_checks_home_and_the_paths_and_never_creates_a_file() {
    let t = crate::state::tests::TempDir::new();
    let dir = t.path.to_str().unwrap().to_string();
    let before = std::fs::read_dir(&t.path).unwrap().count();
    // A home that is writable here is "not protected"; none passed is `na`.
    let v = run_script(MOUNT_SCRIPT, "", &[NO_MOUNTINFO, &dir, "1", &dir]);
    assert_eq!(v[1], Val::Zero);
    let v = run_script(MOUNT_SCRIPT, "", &[NO_MOUNTINFO, "-", "1", &dir]);
    assert_eq!(v[1], Val::Na);
    // Writable paths are `1`, an unwritable one `0`, none at all `na`.
    assert_eq!(v[3], Val::One);
    let v = run_script(
        MOUNT_SCRIPT,
        "",
        &[NO_MOUNTINFO, "-", "1", &dir, "/nonexistent-oab-path"],
    );
    assert_eq!(v[3], Val::Zero);
    let v = run_script(MOUNT_SCRIPT, "", &[NO_MOUNTINFO, "-", "1"]);
    assert_eq!(v[3], Val::Na);
    assert_eq!(std::fs::read_dir(&t.path).unwrap().count(), before);
}

#[test]
fn the_mount_tier_applies_only_where_the_child_can_write_and_protect_home_is_not_shown_absent() {
    use Val::{Na, One, Zero};
    // rw_paths One and protect_home One or Na (cannot be shown): applied.
    assert!(mount_applies(&[One, One, One, One]));
    assert!(
        mount_applies(&[One, Na, Zero, One]),
        "protect_home na stays, and is reported partial"
    );
    // No mount-namespace effect was observed at all (HOME unwritable, properties ignored): dropped.
    assert!(!mount_applies(&[Zero, Na, Zero, One]));
    // The user manager started the unit but ignored the properties (V11): dropped.
    assert!(!mount_applies(&[Zero, Zero, Zero, One]));
    assert!(!mount_applies(&[One, Zero, One, One]));
    // The child cannot write what it needs: dropped, whatever else is true.
    for rw in [Zero, Na] {
        assert!(!mount_applies(&[One, One, One, rw]));
    }
}

/// The reduced-list probe on a status file: `(exit code, stdout)` of the real script.
fn run_reduced(
    t: &crate::state::tests::TempDir,
    status: Option<&str>,
    reduced: &str,
) -> (i32, String) {
    let file = t.path.join("status");
    if let Some(text) = status {
        std::fs::write(&file, text).unwrap();
    }
    let out = Command::new("/bin/sh")
        .arg("-c")
        .arg(BASE_SCRIPT)
        .arg("sh")
        .args([NO_MOUNTINFO, "100", "100", "-", reduced])
        .arg(&file)
        .output()
        .unwrap();
    (
        out.status.code().unwrap(),
        String::from_utf8(out.stdout).unwrap(),
    )
}

#[test]
fn the_reduced_list_probe_refuses_unless_cap_sys_module_is_clear_and_no_new_privs_is_set() {
    let st = |nnp: &str, eff: &str, prm: &str| {
        let mut s = String::from("Name:\tx\n");
        for (k, v) in [("NoNewPrivs", nnp), ("CapPrm", prm), ("CapEff", eff)] {
            if !v.is_empty() {
                s += &format!("{k}:\t{v}\n");
            }
        }
        s
    };
    let zero = "0000000000000000";
    let clear_neighbours = "000001fffffeffff"; // bit 16 clear, every other low bit set
    for (name, text, ok) in [
        ("all clear", st("1", zero, zero), true),
        (
            "neighbours set, bit 16 clear",
            st("1", clear_neighbours, clear_neighbours),
            true,
        ),
        ("CapEff bit 16", st("1", "0000000000010000", zero), false),
        ("CapEff all bits", st("1", "000001ffffffffff", zero), false),
        ("CapPrm only", st("1", zero, "0000000000010000"), false),
        ("NoNewPrivs 0", st("0", zero, zero), false),
        ("NoNewPrivs missing", st("", zero, zero), false),
        ("CapEff missing", st("1", "", zero), false),
        ("CapPrm missing", st("1", zero, ""), false),
        ("CapEff truncated", st("1", "0000", zero), false),
        ("CapEff too long", st("1", "00000000000000000", zero), false),
        ("CapEff garbage", st("1", "zzzzzzzzzzz0zzzz", zero), false),
        ("CapPrm garbage", st("1", zero, "not-hex-at-all-x"), false),
    ] {
        let t = crate::state::tests::TempDir::new();
        let (code, out) = run_reduced(&t, Some(&text), "1");
        if ok {
            assert_eq!(code, 0, "{name}: {out}");
            assert!(!out.contains("cap_sys_module"), "{name}");
            assert!(parse(&out, &BASE_TOKENS).is_some(), "{name}");
        } else {
            assert_eq!(code, 1, "{name}: {out}");
            assert!(out.contains("cap_sys_module=1"), "{name}");
            assert!(parse(&out, &BASE_TOKENS).is_none(), "{name}");
        }
        // The full list never reads the capabilities.
        let (code, out) = run_reduced(&t, Some(&text), "0");
        assert_eq!(code, 0, "{name} full list");
        assert!(!out.contains("cap_sys_module"), "{name} full list");
    }
    // An unreadable status file is a refusal for the reduced list only.
    let t = crate::state::tests::TempDir::new();
    assert_eq!(run_reduced(&t, None, "1").0, 1);
    assert_eq!(run_reduced(&t, None, "0").0, 0);
}

/// The base script with the label gate on: `(exit code, stdout)`. `label` is the content of the
/// label file (`None`: no such file), `enabled` the content of the module's `enabled` parameter
/// file (`None`: no such file, a kernel without AppArmor).
fn run_label(
    t: &crate::state::tests::TempDir,
    label: Option<&str>,
    enabled: Option<&str>,
) -> (i32, String) {
    let at = t.path.join("attr");
    if let Some(text) = label {
        std::fs::write(&at, text).unwrap();
    }
    let module = t.path.join("enabled");
    if let Some(text) = enabled {
        std::fs::write(&module, text).unwrap();
    }
    let status = t.path.join("status");
    std::fs::write(
        &status,
        "NoNewPrivs:\t1\nCapEff:\t0000000000000000\nCapPrm:\t0000000000000000\n",
    )
    .unwrap();
    let out = Command::new("/bin/sh")
        .arg("-c")
        .arg(BASE_SCRIPT)
        .arg("sh")
        .args([NO_MOUNTINFO, "100", "100", "-", "1"])
        .arg(&status)
        .arg(&at)
        .arg(&module)
        .output()
        .unwrap();
    (
        out.status.code().unwrap(),
        String::from_utf8(out.stdout).unwrap(),
    )
}

#[test]
fn a_label_with_unprivileged_userns_exits_77_and_any_other_label_does_not() {
    for (label, expected_match) in [
        ("unprivileged_userns (enforce)\n", true),
        (
            "oab-computer-chromium-b14d4180//&unprivileged_userns (mixed)\n",
            true,
        ),
        (
            "unprivileged_userns//&oab-computer-chromium-b14d4180 (enforce)\n",
            true,
        ),
        ("unprivileged_userns (kill)\n", true),
        ("unprivileged_userns (user)\n", true),
        (
            "oab-computer-chromium-b14d4180//&unprivileged_userns (user)\n",
            true,
        ),
        // A complain-mode or unconfined label denies nothing: no reduction.
        ("unprivileged_userns (complain)\n", false),
        ("unprivileged_userns (unconfined)\n", false),
        (
            "oab-computer-chromium-b14d4180//&unprivileged_userns (unconfined)\n",
            false,
        ),
        // Another profile's child or look-alike name: not the profile.
        ("unprivileged_userns//child (enforce)\n", false),
        ("my&unprivileged_userns (enforce)\n", false),
        // A label inside another AppArmor namespace (kernel `:ns:name` or `:ns://name`), including
        // non-first components, is still the profile; contrived mid-string `://` or empty parts are not.
        (":ns://unprivileged_userns (enforce)\n", true),
        (":ns:unprivileged_userns (enforce)\n", true),
        ("foo//&:ns:unprivileged_userns (kill)\n", true),
        ("foo//&:ns://unprivileged_userns (mixed)\n", true),
        (":ns:foo//&bar://unprivileged_userns (enforce)\n", false),
        (":ns:foo://unprivileged_userns (enforce)\n", false),
        ("foo///&unprivileged_userns (enforce)\n", false),
        ("foo//&//&unprivileged_userns (enforce)\n", false),
        ("foo//&//&unprivileged_userns\n", false),
        // Kernel `aa_splitn_fqname`: `://name` has no second `:` (no profile name -> false),
        // whereas `::name` and `:://name` have `*ns_len == 0` -> current namespace (`true`).
        ("://unprivileged_userns (enforce)\n", false),
        ("::unprivileged_userns (enforce)\n", true),
        (":://unprivileged_userns (enforce)\n", true),
        ("foo//&::unprivileged_userns (enforce)\n", true),
        ("foo//&:ns:bar://unprivileged_userns (enforce)\n", false),
        // Trailing space is rejected consistently by both direct classifier and framing path.
        ("unprivileged_userns (enforce) \n", false),
        ("unconfined\n", false),
        ("oab-computer-chromium-b14d4180 (unconfined)\n", false),
        ("/usr/bin/foo (enforce)\n", false),
        ("/opt/unprivileged_userns_tools/x (enforce)\n", false),
    ] {
        let t = crate::state::tests::TempDir::new();
        let (got, out) = run_label(&t, Some(label), Some("Y\n"));
        assert_eq!(got, 0, "{label:?}: {out}");
        let (extracted, rest) = split_base_output(&out);
        let extracted = extracted.expect("apparmor_label line must be emitted");
        assert_eq!(
            is_unprivileged_userns_label(extracted),
            expected_match,
            "{label:?} -> extracted {extracted:?}"
        );
        assert!(parse(&rest, &BASE_TOKENS).is_some(), "{label:?}: {rest}");
    }
}

#[test]
fn a_label_that_cannot_be_read_fails_closed_where_apparmor_is_present() {
    let t = crate::state::tests::TempDir::new();
    // No label file, or an empty one, on a kernel with AppArmor: refused, never read as fine.
    let y = Some("Y\n");
    assert_eq!(run_label(&t, None, y).0, 1);
    assert_eq!(run_label(&t, Some(""), y).0, 1);
    assert_eq!(run_label(&t, Some("\n"), y).0, 1);
    // An `enabled` file that is empty or says anything but `N` is not "off".
    assert_eq!(run_label(&t, None, Some("")).0, 1);
    assert_eq!(run_label(&t, None, Some("maybe\n")).0, 1);
    // A kernel without AppArmor has no such label, and `apparmor=0` leaves it unreadable: the
    // gate has nothing to read.
    let t = crate::state::tests::TempDir::new();
    assert_eq!(run_label(&t, None, None).0, 0);
    let t = crate::state::tests::TempDir::new();
    assert_eq!(run_label(&t, None, Some("N\n")).0, 0);
}

#[test]
fn the_capability_check_still_applies_after_the_label_gate() {
    let t = crate::state::tests::TempDir::new();
    let at = t.path.join("attr");
    std::fs::write(&at, "unconfined\n").unwrap();
    let status = t.path.join("status");
    std::fs::write(
        &status,
        "NoNewPrivs:\t1\nCapEff:\t0000000000010000\nCapPrm:\t0\n",
    )
    .unwrap();
    let out = Command::new("/bin/sh")
        .arg("-c")
        .arg(BASE_SCRIPT)
        .arg("sh")
        .args([NO_MOUNTINFO, "100", "100", "-", "1"])
        .arg(&status)
        .arg(&at)
        .arg(t.path.join("enabled"))
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&out.stdout).contains("cap_sys_module=1"));
}

// ---- run_probe: which exits select the reduced list (#215) ------------------------------------

/// A directory with a fake `systemd-run` that runs `run_body` and a fake `systemctl` that answers
/// `show` with `state` and succeeds for every other call. Returns the `Sys` that finds them.
fn fake_probe_tools(t: &crate::state::tests::TempDir, run_body: &str, state: &str) -> Sys {
    let bin = t.path.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    crate::test_exec::write_exec(
        &bin.join("systemd-run"),
        format!("#!/bin/sh\n{run_body}\n").as_bytes(),
    );
    crate::test_exec::write_exec(
        &bin.join("systemctl"),
        format!(
            "#!/bin/sh\ncase \" $* \" in\n  *\" show \"*) echo {state}; exit 0;;\n  *) exit 0;;\nesac\n"
        )
        .as_bytes(),
    );
    Sys {
        path: vec![bin],
        runtime_dir: Some(t.path.clone()),
        bus: None,
    }
}

fn probe_with(run_body: &str, state: &str, deadline: Duration) -> Result<String, ProbeFail> {
    let t = crate::state::tests::TempDir::new();
    let sys = fake_probe_tools(&t, run_body, state);
    run_probe_within(
        &sys,
        crate::test_exec::TEST_UNIT_PREFIX,
        &[],
        "echo ok",
        &[],
        deadline,
    )
}

#[test]
fn an_exit_218_with_the_unit_gone_is_the_capabilities_refusal() {
    let r = probe_with("exit 218", "inactive", Duration::from_secs(5));
    assert_eq!(r, Err(ProbeFail::Capabilities));
    // `failed` counts as gone as well.
    let r = probe_with("exit 218", "failed", Duration::from_secs(5));
    assert_eq!(r, Err(ProbeFail::Capabilities));
}

#[test]
fn an_exit_218_with_the_unit_not_shown_gone_is_not_a_retry() {
    let r = probe_with("exit 218", "active", Duration::from_secs(5));
    assert_eq!(r, Err(ProbeFail::Other));
}

#[test]
fn trailing_whitespace_is_rejected_consistently_by_framing_and_classifier() {
    let raw = "unprivileged_userns (enforce) \n";
    assert!(!is_unprivileged_userns_label(raw));
    let framed = format!("apparmor_label={raw}no_new_privs=1\n");
    let (extracted, _) = split_base_output(&framed);
    assert!(!is_unprivileged_userns_label(extracted.unwrap()));
}

#[test]
fn base_script_label_transport_is_byte_preserving_for_escapes_and_whitespace() {
    for malformed in [
        "unprivileged_userns (enforce)\\cjunk (enforce)\n",
        "unprivileged_userns (enforce)\\njunk (enforce)\n",
        "\\165nprivileged_userns (enforce)\n",
        "foo\\napparmor_label=unprivileged_userns (enforce)\n",
        "foo\napparmor_label=unprivileged_userns (enforce)\n",
        " unprivileged_userns (enforce)\n",
        "\tunprivileged_userns (enforce)\n",
        "unprivileged_userns (enforce)\t\n",
        "unprivileged_userns (enforce)\\\n",
    ] {
        let t = crate::state::tests::TempDir::new();
        let (code, out) = run_label(&t, Some(malformed), Some("Y\n"));
        assert_eq!(code, 0, "{malformed:?}: {out}");
        let (extracted, rest) = split_base_output(&out);
        let extracted = extracted.expect("apparmor_label line must be emitted");
        assert!(
            !is_unprivileged_userns_label(extracted),
            "false accept for {malformed:?} -> {extracted:?}"
        );
        assert!(
            parse(&rest, &BASE_TOKENS).is_some(),
            "{malformed:?}: {rest}"
        );

        // Feed the actual BASE_SCRIPT stdout through fake systemd-run -> probe_base.
        let t_probe = crate::state::tests::TempDir::new();
        let out_file = t_probe.path.join("stdout");
        std::fs::write(&out_file, &out).unwrap();
        let sys = fake_probe_tools(
            &t_probe,
            &format!("/bin/cat {}; exit 0", out_file.display()),
            "inactive",
        );
        assert_ne!(
            probe_base(
                &sys,
                crate::test_exec::TEST_UNIT_PREFIX,
                &[],
                false,
                100,
                100
            ),
            Err(ProbeFail::Userns),
            "probe_base false accept for {malformed:?}"
        );
    }

    // Genuine label fed through BASE_SCRIPT -> fake systemd-run -> probe_base still yields Userns.
    let t = crate::state::tests::TempDir::new();
    let (code, out) = run_label(&t, Some("unprivileged_userns (enforce)\n"), Some("Y\n"));
    assert_eq!(code, 0, "{out}");
    let t_probe = crate::state::tests::TempDir::new();
    let out_file = t_probe.path.join("stdout");
    std::fs::write(&out_file, &out).unwrap();
    let sys = fake_probe_tools(
        &t_probe,
        &format!("/bin/cat {}; exit 0", out_file.display()),
        "inactive",
    );
    assert_eq!(
        probe_base(
            &sys,
            crate::test_exec::TEST_UNIT_PREFIX,
            &[],
            false,
            100,
            100
        ),
        Err(ProbeFail::Userns)
    );
}

#[test]
fn probe_base_routes_apparmor_label_through_fake_systemd_to_userns_or_vals() {
    let t = crate::state::tests::TempDir::new();
    let base_lines = BASE_TOKENS
        .iter()
        .map(|tok| format!("echo {tok}=1"))
        .collect::<Vec<_>>()
        .join("; ");
    let sys_userns = fake_probe_tools(
        &t,
        &format!("{base_lines}; echo 'apparmor_label=unprivileged_userns (enforce)'; exit 0"),
        "inactive",
    );
    assert_eq!(
        probe_base(
            &sys_userns,
            crate::test_exec::TEST_UNIT_PREFIX,
            &[],
            false,
            100,
            100
        ),
        Err(ProbeFail::Userns)
    );

    let t2 = crate::state::tests::TempDir::new();
    let sys_ok = fake_probe_tools(
        &t2,
        &format!("{base_lines}; echo 'apparmor_label=unconfined'; exit 0"),
        "inactive",
    );
    assert_eq!(
        probe_base(
            &sys_ok,
            crate::test_exec::TEST_UNIT_PREFIX,
            &[],
            false,
            100,
            100
        ),
        Ok([Val::One; BASE_TOKENS.len()])
    );
}

#[test]
fn an_exit_77_with_the_token_and_the_unit_gone_is_the_label_refusal_and_otherwise_nothing() {
    let r = probe_with("echo userns=1; exit 77", "inactive", Duration::from_secs(5));
    assert_eq!(r, Err(ProbeFail::Userns));
    // A bare 77 without the token is no answer.
    let r = probe_with("exit 77", "inactive", Duration::from_secs(5));
    assert_eq!(r, Err(ProbeFail::Other));
    let r = probe_with("echo userns=1; exit 77", "active", Duration::from_secs(5));
    assert_eq!(r, Err(ProbeFail::Other));
}

#[test]
fn any_other_exit_a_signal_or_a_timeout_is_not_the_capabilities_refusal() {
    for (what, body) in [
        ("exit 1", "exit 1"),
        ("exit 217", "exit 217"),
        ("exit 219", "exit 219"),
        ("a signal", "kill -9 $$"),
    ] {
        let r = probe_with(body, "inactive", Duration::from_secs(5));
        assert_eq!(r, Err(ProbeFail::Other), "{what}");
    }
    let t0 = std::time::Instant::now();
    let r = probe_with("exec /bin/sleep 5", "inactive", Duration::from_millis(200));
    assert_eq!(r, Err(ProbeFail::Other), "a timeout");
    assert!(t0.elapsed() < Duration::from_secs(4), "the probe waited");
}

#[test]
fn an_exit_0_is_an_answer_only_when_the_unit_is_shown_gone() {
    let r = probe_with(
        "echo no_new_privs=1; exit 0",
        "inactive",
        Duration::from_secs(5),
    );
    assert_eq!(r.as_deref(), Ok("no_new_privs=1\n"));
    let r = probe_with(
        "echo no_new_privs=1; exit 0",
        "active",
        Duration::from_secs(5),
    );
    assert_eq!(r, Err(ProbeFail::Other));
}
