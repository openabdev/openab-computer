# Linux release record, 0.15.5

Release record for `v0.15.5` from `main` (`bf08f1f` plus the `0.15.5` version bump in `Sources/oab-computer/main.swift` and this release record). Automated smoke cells and `V1`–`V5`/`V9`/`V10`–`V12` below are freshly verified against `origin/main` (`bf08f1f`) in `linux-release-smoke.yml` run `49944544785` (8/8 jobs `success`), alongside per-PR CI checks. Per owner and release ruling (`2026-12-10`), manual browser-tier checks `M1`–`M10` carry over from `v0.14.0` verification recorded in [`linux-0.14.0.md`](linux-0.14.0.md), with `M8` installer cutover/rollback re-verified against `#327` (`ER-B11-8`). Host classes only are named below; no host names, tailnet names, addresses, logins or tokens appear.

## Changed surfaces (`v0.15.4..bf08f1f`, 92 files) & per-PR attribution

- **Unchanged managed browser-tier & containment surfaces:** `git diff --stat v0.15.4..origin/main` is `0` files changed across `browser_cli.rs`, `cancel.rs`, `catalog.rs`, `child.rs`, `consent.rs`, `containment.rs`, `download.rs`, `elf.rs`, `extract.rs`, `hardening.rs`, `health.rs`, `install.rs`, `legacy.rs`, `manifest.rs`, `npm.rs`, `probe.rs`, `proc.rs`, `procnet.rs`, `run_record.rs`, `schema_shape.rs`, `signin.rs`, `sigstop.rs`, `state.rs`, `stdio_client.rs`, `sweep.rs`, and `unit.rs`. (`backend.rs` only updates `External::status` `"unprobed"` reason for `#388`; `preflight.rs` only adds `--no-upgrade` to the `apt-get install` root action for `#412`; `platform/{desktop.rs,linux/wlroots.rs}` only update `sysinfo` capability reporting for `#388`.)
- **PR `#387` (`b3d7504`, `#384`) & `#410` (`0278f26`, `#389`):** Stable `computer_id` in attach URL, mint, and grant records (`ComputerIdentity.swift`, `poc/reverse-attach-linux/src/attach/computer_id.rs`, `AttachManager.swift`, `ReverseAttachClient.swift`, `client.rs`, `store.rs`, `http.rs`, `conformance/reverse_attach_vectors.json`) plus persisted machine-id hardening and routing-label threat model docs.
- **PR `#411` (`c821aa0`):** `poc/reverse-attach-linux/src/attach/{mod.rs,client.rs,owner_auth.rs,owner_auth_tests.rs,owner_dial_tests.rs,owner_table.rs,owner_table_tests.rs}`, `poc/reverse-attach-linux/src/{http.rs,owner_socket.rs}`, `Tests/InstanceMCPCoreTests/OwnerRuntimePolicyTests.swift`, `conformance/owner_runtime_vectors.json` — verify and pin tailnet peer for `wss://` owner grants on Linux.
- **PR `#430` (`2d5959c`):** `poc/reverse-attach-linux/src/attach/{owner_auth.rs,owner_auth_tests.rs}`, `poc/reverse-attach-linux/src/{http.rs,owner_cli.rs,owner_cli_tests.rs,owner_socket.rs}`, `Tests/InstanceMCPCoreTests/ConformanceVectorTests.swift`, `conformance/{owner_runtime_vectors.json,pairing_code_vectors.json}` — Linux owner `pairing_code create` and `/attach` redeem.
- **PR `#388` (`1455b18`, `#385`), `#416` (`8b2e608`, `#138`), `#419` (`7002270`, `#169`), `#422` (`21dcde5`, `#373`):** `sys_info` L1 capabilities & `schema_version` normalization (`SysInfoTool.swift`, `sysinfo.rs`, `conformance/sys_info_vectors.json`, `backend.rs`, `platform/`), Apple Events browser tier (macOS Swift `AppleEventsBackend.swift`, `AppleEventsRunner.swift`, `main.swift`, `AppleEventsBackendTests.swift`, docs, plus release/packaging trust-boundary changes impacting codesigning/entitlements: `.github/workflows/release.yml`, `scripts/deploy.sh`, `scripts/assemble-app.sh`, new `scripts/oab-computer.entitlements`, `scripts/test-packaging.sh`), Chrome version display omission on check failure, and `notifications/initialized` failure propagation in Swift.
- **PR `#392` (`28abbae`), `#402` (`bf08f1f`, `#336`), `#420` (`18e8219`, `#168`), `#423` (`1619c87`, `#325`):** `ReverseAttachClient` `Retry-After` handling on `429` + TIME_WAIT soak check, attach runtime validation/clock/endpoint auth refactor (`AttachManager.swift`, `AuthPolicy.swift`, `MCPHTTPEndpoint.swift`), `ws://` percent-encoded prefix test, and `direct_audit` cross-path test for `PreAuth` limiting and identity mode.
- **PR `#412` (`14c9169`, `#219`), `#414` (`ee75695`, `#229`), `#398` (`9f1c54b`, `#119`):** Linux preflight `--no-upgrade` flag (`preflight.rs`, `preflight_tests.rs`), restricted-userns CI job in `linux-systemd.yml`, and Linux browser-tier ADR doc updates.
- **PR `#378` (`a2db34f`), `#379` (`18984f5`), `#380` (`5e55525`), `#382` (`b7603d4`), `#390` (`272fb5e`), `#391` (`79c4faa`), `#393` (`3fcabed`), `#401` (`6dfa740`), `#403` (`e7f215b`), `#407` (`1075a0f`), `#417` (`39736aa`):** Connect Room `from` allowlist and query URL handling, `SECURITY.md`, macOS UI/pasteboard/installer test hardening, docs, and CI watchdog error handling.
- **Carry-over justification (`M1`–`M10`):** Linux managed browser-tier containment, signing/download, and child-lifecycle modules are unchanged across `v0.15.4..bf08f1f`; `attach/`, `http.rs`, `owner_cli.rs`, `owner_socket.rs`, `sysinfo.rs`, `preflight.rs`, and `smoke.sh` changes are covered by per-PR CI and `linux-release-smoke.yml` run `49944544785` (`8/8` cells/gates `success`).

## Release

| Field | Value |
| --- | --- |
| Version | 0.15.5 |
| Commit | `bf08f1f` (informational: smoke-verified `origin/main` base commit; `v0.15.5` will tag the PR merge commit adding `main.swift` version bump and this record) |
| Date | 2026-12-17 |
| Person | Release verification operator (`OpenAB` automation + owner sign-off flow) |
| Smoke run URL (`linux-release-smoke.yml`, dispatched on `main`) | <https://github.com/openabdev/openab-computer/actions/runs/49944544785> |

## Automated smoke cells (section 3.3, from the smoke run above)

| Cell | Result | Notes |
| --- | --- | --- |
| Ubuntu 22.04 amd64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=314` |
| Ubuntu 22.04 arm64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=271` |
| Ubuntu 24.04 amd64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=307` |
| Ubuntu 24.04 arm64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=325` |
| Debian 12 container amd64 | pass | `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)`, `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok` |
| Debian 12 container arm64 | pass | `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)`, `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok` |

## Manual checks (section 3.4, M1 to M10 — carried over from `2026-12-10` `v0.14.0`, `M8` re-verified on `#327`)

| Check | Result | Date | Host class | Notes |
| --- | --- | --- | --- | --- |
| M1 amd64 desktop host with a seat: install, consent text, sign-in, restart, session persists | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04, glibc 2.39) | Carried over from `v0.14.0` (`docs/release-records/linux-0.14.0.md`; browser & schema modules unchanged) |
| M2 arm64 desktop host with a seat: the same, plus memory in use | pass | 2026-12-10 | arm64 desktop (Raspberry Pi 5 Debian 13, glibc 2.41) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M3 Headless-seat host with the AppArmor restriction: profile listed, health check fails without it and succeeds with it, sign-in through `screenshot`, `mouse` and `key` | pass | 2026-12-10 | amd64 headless-seat (Ubuntu 24.04, AppArmor `unprivileged_userns=on`) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M4 Each architecture: full install and run on the oldest supported host available (Debian 13 / Raspberry Pi OS hardware on arm64; Ubuntu 24.04 or Debian 13 on amd64), and glibc floor check against the build baseline (<= 2.36) | pass | 2026-12-10 | amd64 Ubuntu 24.04 + arm64 Pi 5 Debian 13 + Debian 12 builders | Authoritative host run carried over from `v0.14.0`; Debian 12 container builds in `49944544785` passed `GATE glibc pass ... needs GLIBC_2.34 at most (max 2.36)` |
| M5 Transient-unit mode: `kill -9` the daemon, restart, `systemctl stop`, reboot; `browser signin` over SSH and `kill -9` the CLI; a hand-started daemon is refused (`daemon_not_unit_main`) | pass | 2026-12-10 | amd64 headless-seat (Ubuntu 24.04) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M6 `browser update` with a deliberately broken pin (debug build) keeps the old version | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M7 `browser remove` with an unrelated directory inside the data root: it stays and is reported | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M8 Cutover rehearsal on a spare account for each host class, then rollback | pass | 2026-12-11 | arm64 headless-seat (spare account) + `v0.14.0` amd64/arm64 cutover | Re-verified live rollback in PR `#327` (`ER-B11-8`): forced direct health failure restored pre-upgrade binary (SHA-256 verified) and unit, re-bound legacy loopback listener, and kept `:8444/healthz` serving `ok` |
| M9 No TCP or UDP listener, and any Unix listener inside the private per-run `TMPDIR` (V2): `ss -ltnup` and `ss -lxp` during a browser call | pass | 2026-12-10 | amd64 desktop + arm64 Pi 5 desktop | Authoritative host `ss` verification carried over from `v0.14.0`; CI corroboration in `49944544785`: `listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass` across all 4 Ubuntu cells |
| M10 The hosts' real network: the downloads work through each host's actual egress | pass | 2026-12-10 | amd64 desktop + amd64 headless-seat + arm64 Pi 5 desktop | Carried over from `v0.14.0` (browser & schema modules unchanged) |

The wording of each check is in section 3.4 of
[the requirements](../requirements/linux-browser-tier.md); that text wins over the short names here.

## Release gates (section 3.5, V1 to V13)

"Blocking" is what section 3.5 says, not a choice made here. V2 and D7 are the two owner decisions, both decided.

| Gate | Result | Evidence | Blocking |
| --- | --- | --- | --- |
| V1 each platform has a pinned-version Chromium source | pass | `Pins cover and match upstream (all four platforms)` succeeded in `49944544785`; `GATE V1 pass pinned source downloaded and installed` across all 6 smoke cells | yes |
| V2 no TCP or UDP listener, Unix listeners only inside the private `TMPDIR`, on both architectures | pass | `49944544785` Ubuntu 22.04/24.04 amd64 and arm64 `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`; live `M9` carried over from `v0.14.0` | yes |
| V3 stdin EOF and Chromium exit timing after daemon `SIGKILL` | pass | `49944544785`: `GATE V3 info ms_until_tree_gone=314` (`ubuntu-22.04 amd64`), `271` (`ubuntu-22.04 arm64`), `307` (`ubuntu-24.04 amd64`), `325` (`ubuntu-24.04 arm64`) | no (informational) |
| V4 `systemd-run --user --pipe`, `BindsTo`, `NoNewPrivileges` with AppArmor | pass | `49944544785`: `GATE V4 pass containment=systemd` across all 4 Ubuntu systemd cells | no (the tier is unavailable if `BindsTo` does not fire; the smoke cell still fails) |
| V5 `minGlibc` below the oldest supported OS | pass | `49944544785` Debian 12 container amd64/arm64 jobs: `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)` | no (narrow the matrix) |
| V6 headed Wayland Chromium, sign-in survives a restart | pass | Carried over from `v0.14.0` `M1`/`M2`/`M3` (browser & schema modules unchanged) | no (doc fix) |
| V7 cookies readable headed and headless with `--password-store=basic` | pass | Carried over from `v0.14.0` `M1`/`M2`/`M3` (browser & schema modules unchanged) | yes (for sign-in) |
| V8 policy directory against a launch flag | pass | Carried over from `v0.14.0` `M1`–`M3` (`--password-store=basic` + `--sandbox` + AppArmor profile) | no |
| V9 ELF preflight against the loader | pass | `49944544785`: `GATE V9 info preflight_exit=0 health=ok` across all 6 cells | no |
| V10 `playwright-core` native dependency table | pass | `Pins cover and match upstream (all four platforms)` job passed in `49944544785` | no |
| V11 `ProtectHome=read-only` in a user manager | pass | Authoritative live `M2` (`containment=systemd+mount`) carried over from `v0.14.0`; `49944544785`: `GATE V11 info hardening_mount=dropped` on GitHub runners | no (drop the namespace tier) |
| V12 `/proc/net/tcp` owner uid | pass | Re-verified in `49944544785` (`GATE V2 pass`) + carried over from `v0.14.0` | no (fail closed) |
| V13 `wayvnc` options | pass | Carried over from `v0.14.0` `M3` + `M5` (browser & schema modules unchanged) | no |
| D7 AppArmor profile: the single path-scoped glob profile is kept (decided; residual risk in the ADR) | pass | Decided, glob kept; carried over from `v0.14.0` `M3` | no |

## Support table rows to update (ADR D16)

| Row of the supported-systems table in `docs/linux-setup.md` | Automated check | Manual run |
| --- | --- | --- |
| Debian 13 | pass (Debian 12 build baseline + glibc floor `2.36` green in `49944544785`) | pass (carried over from `v0.14.0` Pi 5 Debian 13 `trixie`) |
| Raspberry Pi OS | pass (arm64 Debian 12 build baseline + arm64 smoke green in `49944544785`) | pass (carried over from `v0.14.0` Pi 5 arm64) |
| Ubuntu 22.04 | pass (`49944544785` amd64 and arm64) | pass (carried over from `v0.14.0`) |
| Ubuntu 24.04 | pass (`49944544785` amd64 and arm64) | pass (carried over from `v0.14.0`) |
