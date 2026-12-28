# Linux release record, 0.15.6

Release record for `v0.15.6` from `main` (`1b3566b` plus the `0.15.6` version bump in `Sources/oab-computer/main.swift` and this release record). Automated smoke cells and `V1`–`V5`/`V9`/`V10`–`V12` below are freshly verified against `origin/main` (`1b3566b`) in `linux-release-smoke.yml` run `52235089296` (8/8 jobs `success`), alongside per-PR CI checks. Per owner and release ruling (`2026-12-10`), manual browser-tier checks `M1`–`M10` carry over from `v0.14.0` verification recorded in [`linux-0.14.0.md`](linux-0.14.0.md), with `M8` installer cutover/rollback re-verified against `#327` (`ER-B11-8`). Host classes only are named below; no host names, tailnet names, addresses, logins or tokens appear.

## Changed surfaces (`v0.15.5..1b3566b`, 92 files) & per-PR attribution

- **Unchanged managed browser-tier download, install, signing, and schema surfaces:** `git diff --stat v0.15.5..origin/main` is `0` files changed across `browser_cli.rs`, `cancel.rs`, `catalog.rs`, `consent.rs`, `download.rs`, `elf.rs`, `extract.rs`, `health.rs`, `install.rs`, `legacy.rs`, `manifest.rs`, `npm.rs`, `preflight.rs`, `proc.rs`, `procnet.rs`, `schema_shape.rs`, `signin.rs`, `sigstop.rs`, `state.rs`, `stdio_client.rs`, and `sweep.rs`.
- **PR `#472` (`1b3566b`, `#471`):** Tag-based allow-list entries (`--allow-tag` / `MCP_ALLOW_TAGS`) across direct-bind Linux (`direct_bind.rs`, `http.rs`, `auth.rs`), macOS Swift CLI/auth, and `docs/linux-setup.md` with parity tests.
- **PR `#418` (`9379259`, `#292` Phase 2), `#455` (`035efd7`, `#292` Phase 3), `#456` (`999e87a`), `#446` (`a78b8a1`), `#424` (`a164ff5`, `#322`), `#438` (`2a68f3a`, `#257`):** Short-lived session tokens with static bearer bootstrap demotion, scoped `/attach` capability tokens, immediate macOS observe-grant revocation on terminal transition, `#428` auth hardening follow-ups, direct-bind concurrent connection cap + total read deadline, and defaulting `MCP_WHOIS_MODE` to `enforce` in the Linux daemon and `scripts/install-linux.sh`.
- **PR `#400` (`6efc2a2`) & `#432` (`bf75cd1`, `#431`):** Optional pairing-code redeemer binding (`expectedPrincipal`) with ADR threat model and macOS menu-bar UI wiring.
- **PR `#408` (`0eb9304`, `#217`), `#409` (`60eaa56`, `#227`), `#435` (`d3e6948`), `#413` (`85d8714`, `#218`), `#443` (`05e386e`, `#32`), `#437` (`9bee25b`), `#449` (`5023fb3`, `#448`):** Linux containment refusal persistence (`run_record.rs`, `containment.rs`, `child.rs`, `unit.rs`), AppArmor `:ns:name` and `(kill)` mode parsing (`hardening.rs`), `BaseHardening` enum refactor + `sys_info` `none` → `verified` rename (`hardening.rs`, `probe.rs`, `tools/sysinfo.rs`), `scripts/install-linux.sh --apply-browser-root-actions`, `wlroots.rs` modifier release on `wtype` error, headed Wayland Chromium + `browser signin` smoke harness (`scripts/smoke-wayland-headed.sh`), and hardening docs precision notes.
- **PR `#405` (`18737eb`, `#264`), `#406` (`5fc4381`, `#208`), `#425` (`7a63ceb`, `#125`), `#426` (`26e1967`), `#461` (`cd93639`), `#465` (`6f8ae66`, `#463`):** Browser backend supervision & lifecycle hardening (`ManagedProcess.send` poll deadline/queue cap, `PlaywrightInstaller.remove()` linearization, `PlaywrightBackend` caching/`peekStatus`, `PWTEST_SERVER_REGISTRY` isolation inside managed root, orphaned `.registry-init-*` sweep) and `switchboard.rs` follow-ups.
- **PR `#394` (`61fffb7`), `#415` (`64273f3`), `#434` (`874a8bb`), `#436` (`209d136`), `#445` (`e2c24b7`), `#447` (`44ffe3f`), `#450` (`960b395`), `#452` (`1b462f8`), `#454` (`b9bfe60`), `#459` (`596a657`), `#464` (`b32674d`), `#466` (`6ee3093`), `#467` (`315dedc`), `#468` (`797eac2`), `#469` (`31c6d9e`), `#470` (`e7ae54f`):** Deterministic property tests, Ubuntu 22.04 systemd transient-unit CI, test reliability fixes (`ETXTBSY`, Tart timing, write-queue timeouts, `/..` proc root), and CI workflow syncs (`auto-triage`, stale PR workflows).
- **Carry-over justification (`M1`–`M10`):** Core managed browser-tier download, signing, installation, schema, and sign-in modules are unchanged across `v0.15.5..1b3566b`; targeted Linux containment/hardening (`#408`, `#409`, `#435`), installer (`#413`, `#438`), direct-bind/auth (`#418`, `#424`, `#455`, `#472`), and Wayland smoke (`#437`) changes are covered by per-PR CI, unit/property tests, and `linux-release-smoke.yml` run `52235089296` (`8/8` cells/gates `success`).

## Release

| Field | Value |
| --- | --- |
| Version | 0.15.6 |
| Commit | `1b3566b` (informational: smoke-verified `origin/main` base commit; `v0.15.6` will tag the PR merge commit adding `main.swift` version bump and this record) |
| Date | 2026-12-28 |
| Person | Release verification operator (`OpenAB` automation + owner sign-off flow) |
| Smoke run URL (`linux-release-smoke.yml`, dispatched on `main`) | <https://github.com/openabdev/openab-computer/actions/runs/52235089296> |

## Automated smoke cells (section 3.3, from the smoke run above)

| Cell | Result | Notes |
| --- | --- | --- |
| Ubuntu 22.04 amd64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=338` |
| Ubuntu 22.04 arm64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=286` |
| Ubuntu 24.04 amd64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=303` |
| Ubuntu 24.04 arm64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=314` |
| Debian 12 container amd64 | pass | `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)`, `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok` |
| Debian 12 container arm64 | pass | `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)`, `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok` |

## Manual checks (section 3.4, M1 to M10 — carried over from `2026-12-10` `v0.14.0`, `M8` re-verified on `#327`)

| Check | Result | Date | Host class | Notes |
| --- | --- | --- | --- | --- |
| M1 amd64 desktop host with a seat: install, consent text, sign-in, restart, session persists | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04, glibc 2.39) | Carried over from `v0.14.0` (`docs/release-records/linux-0.14.0.md`; core browser install/signin/schema modules unchanged) |
| M2 arm64 desktop host with a seat: the same, plus memory in use | pass | 2026-12-10 | arm64 desktop (Raspberry Pi 5 Debian 13, glibc 2.41) | Carried over from `v0.14.0` (core browser install/signin/schema modules unchanged) |
| M3 Headless-seat host with the AppArmor restriction: profile listed, health check fails without it and succeeds with it, sign-in through `screenshot`, `mouse` and `key` | pass | 2026-12-10 | amd64 headless-seat (Ubuntu 24.04, AppArmor `unprivileged_userns=on`) | Carried over from `v0.14.0` (AppArmor parser additions in `#409` and `#435` verified by unit tests and CI) |
| M4 Each architecture: full install and run on the oldest supported host available (Debian 13 / Raspberry Pi OS hardware on arm64; Ubuntu 24.04 or Debian 13 on amd64), and glibc floor check against the build baseline (<= 2.36) | pass | 2026-12-10 | amd64 Ubuntu 24.04 + arm64 Pi 5 Debian 13 + Debian 12 builders | Authoritative host run carried over from `v0.14.0`; Debian 12 container builds in `52235089296` passed `GATE glibc pass ... needs GLIBC_2.34 at most (max 2.36)` |
| M5 Transient-unit mode: `kill -9` the daemon, restart, `systemctl stop`, reboot; `browser signin` over SSH and `kill -9` the CLI; a hand-started daemon is refused (`daemon_not_unit_main`) | pass | 2026-12-10 | amd64 headless-seat (Ubuntu 24.04) | Carried over from `v0.14.0`; transient-unit containment & survivor checks re-verified in `52235089296` across all 4 Ubuntu cells |
| M6 `browser update` with a deliberately broken pin (debug build) keeps the old version | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04) | Carried over from `v0.14.0` (download/install/manifest modules unchanged) |
| M7 `browser remove` with an unrelated directory inside the data root: it stays and is reported | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04) | Carried over from `v0.14.0` (browser install/remove modules unchanged) |
| M8 Cutover rehearsal on a spare account for each host class, then rollback | pass | 2026-12-11 | arm64 headless-seat (spare account) + `v0.14.0` amd64/arm64 cutover | Re-verified live rollback in PR `#327` (`ER-B11-8`): forced direct health failure restored pre-upgrade binary (SHA-256 verified) and unit, re-bound legacy loopback listener, and kept `:8444/healthz` serving `ok` |
| M9 No TCP or UDP listener, and any Unix listener inside the private per-run `TMPDIR` (V2): `ss -ltnup` and `ss -lxp` during a browser call | pass | 2026-12-10 | amd64 desktop + arm64 Pi 5 desktop | Authoritative host `ss` verification carried over from `v0.14.0`; CI corroboration in `52235089296`: `listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass` across all 4 Ubuntu cells |
| M10 The hosts' real network: the downloads work through each host's actual egress | pass | 2026-12-10 | amd64 desktop + amd64 headless-seat + arm64 Pi 5 desktop | Carried over from `v0.14.0` (download/pin modules unchanged) |

The wording of each check is in section 3.4 of
[the requirements](../requirements/linux-browser-tier.md); that text wins over the short names here.

## Release gates (section 3.5, V1 to V13)

"Blocking" is what section 3.5 says, not a choice made here. V2 and D7 are the two owner decisions, both decided.

| Gate | Result | Evidence | Blocking |
| --- | --- | --- | --- |
| V1 each platform has a pinned-version Chromium source | pass | `Pins cover and match upstream (all four platforms)` succeeded in `52235089296`; `GATE V1 pass pinned source downloaded and installed` across all 6 smoke cells | yes |
| V2 no TCP or UDP listener, Unix listeners only inside the private `TMPDIR`, on both architectures | pass | `52235089296` Ubuntu 22.04/24.04 amd64 and arm64 `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`; live `M9` carried over from `v0.14.0` | yes |
| V3 stdin EOF and Chromium exit timing after daemon `SIGKILL` | pass | `52235089296`: `GATE V3 info ms_until_tree_gone=338` (`ubuntu-22.04 amd64`), `286` (`ubuntu-22.04 arm64`), `303` (`ubuntu-24.04 amd64`), `314` (`ubuntu-24.04 arm64`) | no (informational) |
| V4 `systemd-run --user --pipe`, `BindsTo`, `NoNewPrivileges` with AppArmor | pass | `52235089296`: `GATE V4 pass containment=systemd` across all 4 Ubuntu systemd cells | no (the tier is unavailable if `BindsTo` does not fire; the smoke cell still fails) |
| V5 `minGlibc` below the oldest supported OS | pass | `52235089296` Debian 12 container amd64/arm64 jobs: `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)` | no (narrow the matrix) |
| V6 headed Wayland Chromium, sign-in survives a restart | pass | Carried over from `v0.14.0` `M1`/`M2`/`M3` (plus headed Wayland smoke harness added in `#437`) | no (doc fix) |
| V7 cookies readable headed and headless with `--password-store=basic` | pass | Carried over from `v0.14.0` `M1`/`M2`/`M3` (browser signin/schema modules unchanged) | yes (for sign-in) |
| V8 policy directory against a launch flag | pass | Carried over from `v0.14.0` `M1`–`M3` (`--password-store=basic` + `--sandbox` + AppArmor profile) | no |
| V9 ELF preflight against the loader | pass | `52235089296`: `GATE V9 info preflight_exit=0 health=ok` across all 6 cells | no |
| V10 `playwright-core` native dependency table | pass | `Pins cover and match upstream (all four platforms)` job passed in `52235089296` | no |
| V11 `ProtectHome=read-only` in a user manager | pass | Authoritative live `M2` (`containment=systemd+mount`) carried over from `v0.14.0`; `52235089296`: `GATE V11 info hardening_mount=dropped` on GitHub runners | no (drop the namespace tier) |
| V12 `/proc/net/tcp` owner uid | pass | Re-verified in `52235089296` (`GATE V2 pass`) + carried over from `v0.14.0` | no (fail closed) |
| V13 `wayvnc` options | pass | Carried over from `v0.14.0` `M3` + `M5` (browser signin/wayvnc modules unchanged) | no |
| D7 AppArmor profile: the single path-scoped glob profile is kept (decided; residual risk in the ADR) | pass | Decided, glob kept; carried over from `v0.14.0` `M3` | no |

## Support table rows to update (ADR D16)

| Row of the supported-systems table in `docs/linux-setup.md` | Automated check | Manual run |
| --- | --- | --- |
| Debian 13 | pass (Debian 12 build baseline + glibc floor `2.36` green in `52235089296`) | pass (carried over from `v0.14.0` Pi 5 Debian 13 `trixie`) |
| Raspberry Pi OS | pass (arm64 Debian 12 build baseline + arm64 smoke green in `52235089296`) | pass (carried over from `v0.14.0` Pi 5 arm64) |
| Ubuntu 22.04 | pass (`52235089296` amd64 and arm64) | pass (carried over from `v0.14.0`) |
| Ubuntu 24.04 | pass (`52235089296` amd64 and arm64) | pass (carried over from `v0.14.0`) |
