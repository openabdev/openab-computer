//! Deterministic, zero-dependency property tests for `OwnerRuntimePolicy` (`owner_auth`),
//! `LeaseCap` (`lease_cap`), and `SessionTokenStore` (`auth`).
//!
//! Uses a local `SplitMix64` PRNG so every run is fast (< 1s) and reproducible.
//! On any invariant failure, the panic message includes the exact `seed`, `iteration`/`step`,
//! and input/operation trace needed to reproduce it.

use std::collections::{HashMap, HashSet};
use std::net::Ipv4Addr;
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};

use crate::attach::owner_auth::{
    owner_runtime_allowed, owner_runtime_allowed_with_verified, verify_owner_runtime_with,
    OwnerRuntimeTarget,
};
use crate::attach::{set_ended, GrantInfo, Registry};
use crate::auth::{AttachCapabilityScope, SessionTokenStore, TokenScope};
use crate::lease_cap;

const BASE_SEED: u64 = 0x0AB0_0458_2026_1219;

/// Deterministic 64-bit PRNG (SplitMix64). Zero external dependencies.
#[derive(Clone, Debug)]
struct SplitMix64(u64);

impl SplitMix64 {
    fn new(seed: u64) -> Self {
        Self(seed)
    }

    fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn gen_bool(&mut self, num: u64, den: u64) -> bool {
        (self.next_u64() % den) < num
    }

    fn gen_range(&mut self, upper: usize) -> usize {
        (self.next_u64() as usize) % upper
    }

    fn pick<'a, T>(&mut self, items: &'a [T]) -> &'a T {
        &items[self.gen_range(items.len())]
    }
}

// ---------------------------------------------------------------------------
// 1. OwnerRuntimePolicy URL property test
// ---------------------------------------------------------------------------

const VERIFIED_STATUS_JSON: &str = r#"{
  "Self": {
    "DNSName": "self.tail1234.ts.net.",
    "TailscaleIPs": ["100.64.0.1", "fd7a:115c:a1e0::1"]
  },
  "Peer": {
    "nodekey:1": {
      "DNSName": "peer.tail1234.ts.net.",
      "TailscaleIPs": ["100.64.0.2", "fd7a:115c:a1e0::2"]
    }
  }
}"#;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum HostKind {
    LiteralAllowed,
    NonCgnatIpv4,
    DisallowedIpv6,
    Hostname,
}

fn gen_host(rng: &mut SplitMix64) -> (String, HostKind) {
    match rng.gen_range(6) {
        0 => {
            let h = *rng.pick(&["localhost", "LOCALHOST", "LocalHost"]);
            (h.to_string(), HostKind::LiteralAllowed)
        }
        1 => {
            // Loopback 127.0.0.0/8 or CGNAT 100.64.0.0/10
            if rng.gen_bool(1, 2) {
                let b = (rng.next_u64() % 256) as u8;
                let c = (rng.next_u64() % 256) as u8;
                let d = (rng.next_u64() % 256) as u8;
                (format!("127.{b}.{c}.{d}"), HostKind::LiteralAllowed)
            } else {
                let b = 64 + (rng.next_u64() % 64) as u8;
                let c = (rng.next_u64() % 256) as u8;
                let d = (rng.next_u64() % 256) as u8;
                (format!("100.{b}.{c}.{d}"), HostKind::LiteralAllowed)
            }
        }
        2 => ("[::1]".to_string(), HostKind::LiteralAllowed),
        3 => {
            // Non-CGNAT, non-loopback IPv4 (including exact boundaries around 100.64/10 & 127/8)
            let presets = [
                "100.63.255.255",
                "100.128.0.0",
                "126.255.255.255",
                "128.0.0.1",
                "198.51.100.1",
                "203.0.113.1",
                "192.0.2.1",
                "8.8.8.8",
                "0.0.0.0",
            ];
            if rng.gen_bool(1, 2) {
                ((*rng.pick(&presets)).to_string(), HostKind::NonCgnatIpv4)
            } else {
                let ip;
                loop {
                    let a = (rng.next_u64() % 256) as u8;
                    let b = (rng.next_u64() % 256) as u8;
                    let c = (rng.next_u64() % 256) as u8;
                    let d = (rng.next_u64() % 256) as u8;
                    let is_allowed = a == 127 || (a == 100 && (64..=127).contains(&b));
                    if !is_allowed {
                        ip = Ipv4Addr::new(a, b, c, d).to_string();
                        break;
                    }
                }
                (ip, HostKind::NonCgnatIpv4)
            }
        }
        4 => {
            let h = *rng.pick(&["[::2]", "[fe80::1]", "[fd7a:115c:a1e0::1]", "[2001:db8::1]"]);
            (h.to_string(), HostKind::DisallowedIpv6)
        }
        _ => {
            let h = *rng.pick(&[
                "peer.tail1234.ts.net",
                "self.tail1234.ts.net",
                "unknown.tail1234.ts.net",
                "pod.example.test",
                "evil.com",
                "localhost.evil.com",
                "127.0.0.1.evil.com",
            ]);
            (h.to_string(), HostKind::Hostname)
        }
    }
}

#[test]
fn owner_runtime_policy_url_properties() {
    let seed = BASE_SEED ^ 0x1;
    let mut rng = SplitMix64::new(seed);
    let schemes = [
        "ws", "wss", "http", "https", "WSS", "WS", "HTTP", "HTTPS", "ftp",
    ];
    let userinfos = ["", "user@", "user:pass@", "@"];
    let valid_ports = ["", ":443", ":8443", ":1", ":65535", ":0"];
    let invalid_ports = [":65536", ":99999", ":abc", ":123456"];
    let paths = ["", "/", "/tools/attach", "/a/b"];
    let queries = ["", "?", "?a=1", "?token=secret"];
    let fragments = ["", "#", "#frag"];

    for iter in 0..1000usize {
        let scheme = *rng.pick(&schemes);
        let userinfo = if rng.gen_bool(1, 3) {
            *rng.pick(&userinfos[1..])
        } else {
            ""
        };
        let (host, host_kind) = gen_host(&mut rng);
        let (port, port_valid) = if rng.gen_bool(1, 6) {
            (*rng.pick(&invalid_ports), false)
        } else {
            (*rng.pick(&valid_ports), true)
        };
        let path = *rng.pick(&paths);
        let query = if rng.gen_bool(1, 3) {
            *rng.pick(&queries[1..])
        } else {
            ""
        };
        let fragment = if rng.gen_bool(1, 3) {
            *rng.pick(&fragments[1..])
        } else {
            ""
        };

        let url = format!("{scheme}://{userinfo}{host}{port}{path}{query}{fragment}");
        let is_wss = scheme.eq_ignore_ascii_case("wss");
        let has_userinfo = !userinfo.is_empty();
        let has_query = !query.is_empty();
        let has_fragment = !fragment.is_empty();
        let structural_ok = is_wss && !has_userinfo && !has_query && !has_fragment && port_valid;
        let expected_literal_allow = structural_ok && host_kind == HostKind::LiteralAllowed;

        let got_literal = owner_runtime_allowed(&url);
        assert_eq!(
            got_literal, expected_literal_allow,
            "seed={seed:#x} iter={iter} url={url:?} host_kind={host_kind:?} structural_ok={structural_ok}: \
             owner_runtime_allowed got {got_literal}, want {expected_literal_allow}"
        );

        let got_unverified = owner_runtime_allowed_with_verified(&url, false);
        assert_eq!(
            got_unverified, expected_literal_allow,
            "seed={seed:#x} iter={iter} url={url:?}: owner_runtime_allowed_with_verified(false) \
             got {got_unverified}, want {expected_literal_allow}"
        );

        // Unverified tailnet lookup (status_json returns None) must always reject non-literal hosts.
        let got_verify_none = verify_owner_runtime_with(&url, || None);
        if expected_literal_allow {
            assert_eq!(
                got_verify_none,
                Some(OwnerRuntimeTarget::Literal),
                "seed={seed:#x} iter={iter} url={url:?}: expected Literal target"
            );
        } else {
            assert!(
                got_verify_none.is_none(),
                "seed={seed:#x} iter={iter} url={url:?}: unverified host must be rejected, got {got_verify_none:?}"
            );
        }

        // Structural failures and non-CGNAT IPs / disallowed IPv6 must still be rejected even with status JSON.
        if !structural_ok || matches!(host_kind, HostKind::NonCgnatIpv4 | HostKind::DisallowedIpv6)
        {
            let got_verify_some =
                verify_owner_runtime_with(&url, || Some(VERIFIED_STATUS_JSON.to_string()));
            assert!(
                got_verify_some.is_none(),
                "seed={seed:#x} iter={iter} url={url:?} host_kind={host_kind:?}: \
                 must reject even with status JSON, got {got_verify_some:?}"
            );
        }
    }
}

// ---------------------------------------------------------------------------
// 2. LeaseCap grammar property test
// ---------------------------------------------------------------------------

fn oracle_lease_cap_parse(text: &str, min_secs: u64, max_secs: u64) -> Option<u64> {
    let bytes = text.as_bytes();
    if bytes.len() < 2 || bytes.len() > 10 {
        return None;
    }
    let (&unit, digits) = bytes.split_last()?;
    if !digits.iter().all(u8::is_ascii_digit) {
        return None;
    }
    let mult: u64 = match unit {
        b's' => 1,
        b'm' => 60,
        b'h' => 3600,
        b'd' => 86_400,
        _ => return None,
    };
    let n: u64 = std::str::from_utf8(digits).ok()?.parse().ok()?;
    let secs = n.checked_mul(mult)?;
    (min_secs..=max_secs).contains(&secs).then_some(secs)
}

#[test]
fn lease_cap_grammar_properties() {
    let vectors: serde_json::Value =
        serde_json::from_str(include_str!("../../../conformance/lease_cap_vectors.json")).unwrap();
    let min_secs = vectors["min_secs"].as_u64().unwrap();
    let max_secs = vectors["max_secs"].as_u64().unwrap();

    let seed = BASE_SEED ^ 0x2;
    let mut rng = SplitMix64::new(seed);
    let valid_units = ['s', 'm', 'h', 'd'];
    let bad_units = ['S', 'M', 'H', 'D', 'w', 'y', 'x', ' '];
    let boundary_nums: &[u64] = &[
        0,
        1,
        59,
        60,
        61,
        3599,
        3600,
        3601,
        86_399,
        86_400,
        86_401,
        8759,
        8760,
        8761,
        364,
        365,
        366,
        525_599,
        525_600,
        525_601,
        31_535_999,
        31_536_000,
        31_536_001,
        999_999_999,
    ];

    for iter in 0..1000usize {
        let input = match rng.gen_range(10) {
            0..=3 => {
                // Boundary numbers with optional leading zero padding
                let n = *rng.pick(boundary_nums);
                let u = *rng.pick(&valid_units);
                let mut s = format!("{n}");
                if rng.gen_bool(1, 3) && s.len() < 9 {
                    s = format!("0{s}");
                }
                s.push(u);
                s
            }
            4..=5 => {
                // Random 1..=9 ASCII digits + valid unit
                let len = 1 + rng.gen_range(9);
                let mut s = String::with_capacity(len + 1);
                for _ in 0..len {
                    s.push((b'0' + (rng.gen_range(10) as u8)) as char);
                }
                s.push(*rng.pick(&valid_units));
                s
            }
            6 => {
                // Bad unit
                let n = *rng.pick(boundary_nums);
                let u = *rng.pick(&bad_units);
                format!("{n}{u}")
            }
            7 => {
                // Whitespace, sign, fraction, or bare number/unit
                let n = *rng.pick(boundary_nums);
                let u = *rng.pick(&valid_units);
                match rng.gen_range(7) {
                    0 => format!(" {n}{u}"),
                    1 => format!("{n}{u} "),
                    2 => format!("+{n}{u}"),
                    3 => format!("-{n}{u}"),
                    4 => format!("{n}.5{u}"),
                    5 => format!("{n}"),
                    _ => format!("{u}"),
                }
            }
            8 => {
                // Overlong digit strings (10..=14 digits) + valid unit
                let len = 10 + rng.gen_range(5);
                let mut s = String::with_capacity(len + 1);
                for _ in 0..len {
                    s.push((b'0' + (rng.gen_range(10) as u8)) as char);
                }
                s.push(*rng.pick(&valid_units));
                s
            }
            _ => {
                // Empty string or non-ASCII digit prefix
                if rng.gen_bool(1, 2) {
                    String::new()
                } else {
                    let u = *rng.pick(&valid_units);
                    format!("\u{0661}{u}")
                }
            }
        };

        let expected = oracle_lease_cap_parse(&input, min_secs, max_secs);
        let got = lease_cap::parse(&input);
        assert_eq!(
            got, expected,
            "seed={seed:#x} iter={iter} input={input:?}: got {got:?}, want {expected:?}"
        );
        // Never clamp out-of-range or invalid input to min_secs / max_secs.
        if expected.is_none() {
            assert!(
                got.is_none(),
                "seed={seed:#x} iter={iter} input={input:?}: invalid input was clamped to {got:?}"
            );
        }
    }
}

// ---------------------------------------------------------------------------
// 3. SessionTokenStore revocation state machine property test
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
struct ModelToken {
    token: String,
    grant_id: Option<String>, // None => session token
    principal: String,
    expires_at: u64,
    generation: u64,
    revoked: bool,
}

fn make_grant(id: &str, store: Arc<SessionTokenStore>) -> GrantInfo {
    GrantInfo {
        id: id.to_string(),
        runtime: "wss://127.0.0.1:9".to_string(),
        session: "prop-session".to_string(),
        computer_id: Some("prop-comp".to_string()),
        profile: "observe".to_string(),
        requested_profile: "observe".to_string(),
        warning: None,
        principal: "owner@example.com".to_string(),
        state: "attached".to_string(),
        ended: None,
        expires_at_epoch_secs: u64::MAX,
        cancelled: Arc::new(AtomicBool::new(false)),
        reconnect_attempts: 0,
        last_connected_at: None,
        redial_in_secs: None,
        secret: "fake-secret".to_string(),
        capability_store: Some(store),
    }
}

#[test]
fn session_token_store_revocation_state_machine_properties() {
    let grant_ids = ["g0", "g1", "g2", "g3", "g4"];
    let principals = ["alice@example.com", "bob@example.com"];

    for run in 0..20u64 {
        let seed = BASE_SEED ^ 0x3000 ^ run;
        let mut rng = SplitMix64::new(seed);
        let store = Arc::new(SessionTokenStore::new(300, 3600, 2048));
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        for gid in grant_ids {
            registry
                .lock()
                .unwrap()
                .insert(gid.to_string(), make_grant(gid, Arc::clone(&store)));
        }

        let mut now: u64 = 1_700_000_000;
        let mut current_gen: u64 = 1;
        let mut ended_grants: HashSet<String> = HashSet::new();
        let mut tokens: Vec<ModelToken> = Vec::new();
        let mut trace: Vec<String> = Vec::new();

        for step in 0..80usize {
            let op = rng.gen_range(10);
            match op {
                0..=3 => {
                    // Mint capability token for a grant
                    let gid = *rng.pick(&grant_ids);
                    if ended_grants.contains(gid) {
                        trace.push(format!("step {step}: skip mint for ended grant {gid}"));
                        continue;
                    }
                    let principal = *rng.pick(&principals);
                    let ttl = 5 + rng.next_u64() % 120;
                    let expires_at = now + ttl;
                    let scope = AttachCapabilityScope {
                        session: "prop-session".to_string(),
                        grant_id: gid.to_string(),
                        profile: "observe".to_string(),
                        runtime: "wss://127.0.0.1:9".to_string(),
                    };
                    let minted = store
                        .mint_attach_capability_at(
                            scope,
                            principal,
                            expires_at,
                            now,
                            Some(current_gen),
                        )
                        .unwrap_or_else(|e| {
                            panic!(
                                "seed={seed:#x} step={step} mint failed: {e:?}\ntrace:\n{}",
                                trace.join("\n")
                            )
                        });
                    trace.push(format!(
                        "step {step}: mint_cap idx={} grant={gid} exp={expires_at} gen={current_gen}",
                        tokens.len()
                    ));
                    tokens.push(ModelToken {
                        token: minted.token,
                        grant_id: Some(gid.to_string()),
                        principal: principal.to_string(),
                        expires_at,
                        generation: current_gen,
                        revoked: false,
                    });
                }
                4 => {
                    // Mint session token (must NOT be affected by revoke_grant / set_ended)
                    let principal = *rng.pick(&principals);
                    let expires_at = now + 30 + rng.next_u64() % 120;
                    let minted = store.insert_at(principal, TokenScope::Session, expires_at, now);
                    trace.push(format!(
                        "step {step}: mint_session idx={} exp={expires_at} gen={current_gen}",
                        tokens.len()
                    ));
                    tokens.push(ModelToken {
                        token: minted.token,
                        grant_id: None,
                        principal: principal.to_string(),
                        expires_at,
                        generation: current_gen,
                        revoked: false,
                    });
                }
                5 => {
                    // revoke_grant
                    let gid = *rng.pick(&grant_ids);
                    let expected_removed = tokens
                        .iter()
                        .filter(|t| {
                            !t.revoked
                                && t.generation == current_gen
                                && t.expires_at > now
                                && t.grant_id.as_deref() == Some(gid)
                        })
                        .count();
                    let removed = store.revoke_grant(gid);
                    trace.push(format!(
                        "step {step}: revoke_grant grant={gid} removed={removed} (exp_live={expected_removed})"
                    ));
                    for t in &mut tokens {
                        if t.grant_id.as_deref() == Some(gid) {
                            t.revoked = true;
                        }
                    }
                    // Immediately verify all tokens for this grant return None.
                    for (idx, t) in tokens.iter().enumerate() {
                        if t.grant_id.as_deref() == Some(gid) {
                            assert!(
                                store.verify_at(&t.token, now).is_none(),
                                "seed={seed:#x} step={step}: revoked grant {gid} token idx={idx} still verified!\ntrace:\n{}",
                                trace.join("\n")
                            );
                        }
                    }
                }
                6 => {
                    // set_ended on a grant (must immediately revoke its capability tokens)
                    let gid = *rng.pick(&grant_ids);
                    set_ended(&registry, gid, "revoked");
                    ended_grants.insert(gid.to_string());
                    trace.push(format!("step {step}: set_ended grant={gid}"));
                    for t in &mut tokens {
                        if t.grant_id.as_deref() == Some(gid) {
                            t.revoked = true;
                        }
                    }
                    for (idx, t) in tokens.iter().enumerate() {
                        if t.grant_id.as_deref() == Some(gid) {
                            assert!(
                                store.verify_at(&t.token, now).is_none(),
                                "seed={seed:#x} step={step}: ended grant {gid} token idx={idx} still verified!\ntrace:\n{}",
                                trace.join("\n")
                            );
                        }
                    }
                }
                7 => {
                    // Revoke a single token
                    if !tokens.is_empty() {
                        let idx = rng.gen_range(tokens.len());
                        store.revoke(&tokens[idx].token);
                        tokens[idx].revoked = true;
                        trace.push(format!("step {step}: revoke_single idx={idx}"));
                    }
                }
                8 => {
                    // Advance fake clock
                    let delta = 1 + rng.next_u64() % 45;
                    now += delta;
                    trace.push(format!("step {step}: advance_clock +{delta} => now={now}"));
                }
                _ => {
                    // Verify a random token OR (rarely) bump generation
                    if rng.gen_bool(1, 10) {
                        current_gen = store.bump_generation();
                        trace.push(format!("step {step}: bump_generation => gen={current_gen}"));
                        for t in &mut tokens {
                            t.revoked = true;
                        }
                    } else if !tokens.is_empty() {
                        let idx = rng.gen_range(tokens.len());
                        let t = &tokens[idx];
                        let want_valid =
                            !t.revoked && t.generation == current_gen && t.expires_at > now;
                        let got = store.verify_at(&t.token, now);
                        trace.push(format!(
                            "step {step}: verify idx={idx} want_valid={want_valid} got_some={}",
                            got.is_some()
                        ));
                        assert_eq!(
                            got.is_some(),
                            want_valid,
                            "seed={seed:#x} step={step}: token idx={idx} (grant={:?}) verify mismatch\ntrace:\n{}",
                            t.grant_id,
                            trace.join("\n")
                        );
                    }
                }
            }

            // Full invariant sweep across all tokens after every step:
            // revoked/ended/expired/old-generation tokens return None; sibling live tokens remain valid.
            for (idx, t) in tokens.iter().enumerate() {
                let want_valid = !t.revoked && t.generation == current_gen && t.expires_at > now;
                let got = store.verify_at(&t.token, now);
                match (&got, want_valid) {
                    (Some(v), true) => {
                        assert_eq!(
                            v.principal, t.principal,
                            "seed={seed:#x} step={step}: principal mismatch on idx={idx}\ntrace:\n{}",
                            trace.join("\n")
                        );
                        assert_eq!(
                            v.generation, t.generation,
                            "seed={seed:#x} step={step}: generation mismatch on idx={idx}\ntrace:\n{}",
                            trace.join("\n")
                        );
                        match (&v.scope, &t.grant_id) {
                            (TokenScope::AttachCapability(scope), Some(gid)) => {
                                assert_eq!(
                                    &scope.grant_id, gid,
                                    "seed={seed:#x} step={step}: grant_id mismatch on idx={idx}\ntrace:\n{}",
                                    trace.join("\n")
                                );
                            }
                            (TokenScope::Session, None) => {}
                            (scope, gid) => panic!(
                                "seed={seed:#x} step={step}: scope mismatch idx={idx} got={scope:?} want_grant={gid:?}\ntrace:\n{}",
                                trace.join("\n")
                            ),
                        }
                    }
                    (None, false) => {}
                    _ => panic!(
                        "seed={seed:#x} step={step}: invariant failed for idx={idx} grant={:?} revoked={} \
                         exp={} now={} gen={} cur_gen={} got_some={} want_valid={}\ntrace:\n{}",
                        t.grant_id,
                        t.revoked,
                        t.expires_at,
                        now,
                        t.generation,
                        current_gen,
                        got.is_some(),
                        want_valid,
                        trace.join("\n")
                    ),
                }
            }
        }
    }
}
