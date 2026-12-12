# Linux release record, 0.15.2

Release record for `v0.15.2` from `main` (`a2e37ea` plus the `0.15.2` version bump in `Sources/oab-computer/main.swift` and this release record). Automated smoke cells and `V1`–`V5`/`V9`/`V10`–`V12` below are freshly verified against `origin/main` (`a2e37ea`) in `linux-release-smoke.yml` run `48978634466` (8/8 jobs `success`), alongside per-PR CI checks. Per owner and release ruling (`2026-12-10`), manual browser-tier checks `M1`–`M10` carry over from `v0.14.0` verification recorded in [`linux-0.14.0.md`](linux-0.14.0.md), with `M8` installer cutover/rollback re-verified against `#327` (`ER-B11-8`). Host classes only are named below; no host names, tailnet names, addresses, logins or tokens appear.

## Changed surfaces (`v0.15.1..a2e37ea`, 51 files) & per-PR attribution

- **Unchanged managed browser-tier & schema-validation surfaces:** `git diff --stat v0.15.1..origin/main` is `0` files changed across the 28 browser-tier/schema `.rs` modules under `poc/reverse-attach-linux/src/` (`backend.rs`, `browser_cli.rs`, `cancel.rs`, `catalog.rs`, `child.rs`, `consent.rs`, `containment.rs`, `download.rs`, `elf.rs`, `external.rs`, `extract.rs`, `hardening.rs`, `health.rs`, `install.rs`, `legacy.rs`, `manifest.rs`, `npm.rs`, `probe.rs`, `proc.rs`, `procnet.rs`, `run_record.rs`, `schema_shape.rs`, `signin.rs`, `sigstop.rs`, `state.rs`, `stdio_client.rs`, `sweep.rs`, `unit.rs`) and `poc/reverse-attach-linux/src/platform/`.
- **PR `#334` (`58fb8b2`, `#332`) — `Sources/InstanceMCPCore/{AttachManager.swift,MCPHTTPEndpoint.swift,MCPRequestGuard.swift,MCPServer.swift,OwnerRuntimePolicy.swift,ReverseAttachClient.swift}`, `Sources/oab-computer/{StatusItemController.swift,main.swift}`, `Tests/InstanceMCPCoreTests/{MCPRequestGuardTests.swift,OwnerGrantPairingTests.swift,OwnerRuntimePolicyTests.swift}`, `conformance/{owner_runtime_vectors.json,profile_vectors.json}`, `poc/reverse-attach-linux/src/attach/owner_auth.rs`, `docs/adr/reverse-attach.md`:** Standalone owner pairing flow and identity-based runtime policy; verified by Swift + Rust unit/conformance tests and head CI.
- **PR `#343` (`61dbf6c`, `#342`) — `.github/{scripts/swift_watchdog.py,scripts/test_swift_watchdog.py,workflows/{ci.yml,swift-hosted-watchdog.yml,swift-selfhosted-dispatch.yml,swift-selfhosted.yml}}`:** Adds Tart self-hosted Swift fallback workflows and watchdog; CI workflow/script only.
- **PR `#337` (`a118bf5`, `#333`) — `README.md`, `Sources/InstanceMCPCore/DirectBind/{DirectBindConfig.swift,DirectBindListener.swift}`, `Sources/oab-computer/main.swift`, `Tests/InstanceMCPCoreTests/DirectBindTests.swift`, `docs/{linux-cutover.md,linux-setup.md,operators.md,oracle-cloud-refarch.md,releasing.md}`, `poc/reverse-attach-linux/{README.md,smoke.sh,src/direct_bind.rs,src/docs_table.rs,src/http.rs}`, `scripts/{e2e_async.py,install-linux.sh,install-prebuilt.sh,test-install-linux.sh,test-packaging.sh}`:** Converges default direct-bind port on `:8444`; verified by `DirectBindTests`, `http`/`direct_bind` Rust tests, `test-install-linux.sh`, `test-packaging.sh`, and `linux-release-smoke.yml` (`48978634466`, `8/8`).
- **PR `#345` (`06158ac`, `#344`) — `Sources/InstanceMCPCore/Browser/{BrowserRouter.swift,BrowserTabCoordinator.swift}`, `Tests/InstanceMCPCoreTests/{BrowserAdmissionFenceTests.swift,BrowserRouterTests.swift,BrowserTabGroupTests.swift}`, `docs/{adr/browser-tiers.md,requirements/browser-tiers.md}`:** macOS browser single-driver exclusive lease + logical tab groups; macOS Swift only, no Linux runtime changes.
- **PR `#355` (`7b0db9e`, `#354`) — `docs/requirements/browser-tiers.md`:** Documents `SESSION_DISCONNECTED` code and fail-closed nil admission; docs-only.
- **PR `#350` (`a2e37ea`, `#328`) — `Sources/InstanceMCPCore/DirectBind/{DirectBindCertificate.swift,DirectBindListener.swift,DirectBindRenewal.swift}`, `Tests/InstanceMCPCoreTests/DirectBindTests.swift`:** Presents full TLS certificate chain including intermediates on macOS direct-bind listener; macOS Swift only (`DirectBindTests` 56/56, full `swift test` 1030 executed / 3 skipped / 0 failures).
- **Carry-over justification (`M1`–`M10`):** All 28 managed browser-tier and schema modules plus `platform/` are unchanged across `v0.15.1..a2e37ea`. Surfaces modified by `#334` (`owner_auth.rs`) and `#337` (`:8444` port convergence in `direct_bind.rs`, `http.rs`, `install-linux.sh`, `smoke.sh`) are covered by per-PR CI, `test-install-linux.sh`, and `linux-release-smoke.yml` run `48978634466` (`8/8` cells/gates `success`), with `M8` installer cutover/rollback carried from `#327` (`ER-B11-8`).

## Release

| Field | Value |
| --- | --- |
| Version | 0.15.2 |
| Commit | `a2e37ea` (informational: smoke-verified `origin/main` base commit; `v0.15.2` will tag the PR merge commit adding `main.swift` version bump and this record) |
| Date | 2026-12-12 |
| Person | Release verification operator (`OpenAB` automation + owner sign-off flow) |
| Smoke run URL (`linux-release-smoke.yml`, dispatched on `main`) | <https://github.com/openabdev/openab-computer/actions/runs/48978634466> |

## Automated smoke cells (section 3.3, from the smoke run above)

| Cell | Result | Notes |
| --- | --- | --- |
| Ubuntu 22.04 amd64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=114` |
| Ubuntu 22.04 arm64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=292` |
| Ubuntu 24.04 amd64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=308` |
| Ubuntu 24.04 arm64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=181` |
| Debian 12 container amd64 | pass | `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)`, `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok` |
| Debian 12 container arm64 | pass | `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)`, `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok` |

## Manual checks (section 3.4, M1 to M10 — carried over from `2026-12-10` `v0.14.0`, `M8` re-verified on `#327`)

| Check | Result | Date | Host class | Notes |
| --- | --- | --- | --- | --- |
| M1 amd64 desktop host with a seat: install, consent text, sign-in, restart, session persists | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04, glibc 2.39) | Carried over from `v0.14.0` (`docs/release-records/linux-0.14.0.md`; browser & schema modules unchanged) |
| M2 arm64 desktop host with a seat: the same, plus memory in use | pass | 2026-12-10 | arm64 desktop (Raspberry Pi 5 Debian 13, glibc 2.41) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M3 Headless-seat host with the AppArmor restriction: profile listed, health check fails without it and succeeds with it, sign-in through `screenshot`, `mouse` and `key` | pass | 2026-12-10 | amd64 headless-seat (Ubuntu 24.04, AppArmor `unprivileged_userns=on`) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M4 Each architecture: full install and run on the oldest supported host available (Debian 13 / Raspberry Pi OS hardware on arm64; Ubuntu 24.04 or Debian 13 on amd64), and glibc floor check against the build baseline (<= 2.36) | pass | 2026-12-10 | amd64 Ubuntu 24.04 + arm64 Pi 5 Debian 13 + Debian 12 builders | Authoritative host run carried over from `v0.14.0`; Debian 12 container builds in `48978634466` passed `GATE glibc pass ... needs GLIBC_2.34 at most (max 2.36)` |
| M5 Transient-unit mode: `kill -9` the daemon, restart, `systemctl stop`, reboot; `browser signin` over SSH and `kill -9` the CLI; a hand-started daemon is refused (`daemon_not_unit_main`) | pass | 2026-12-10 | amd64 headless-seat (Ubuntu 24.04) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M6 `browser update` with a deliberately broken pin (debug build) keeps the old version | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M7 `browser remove` with an unrelated directory inside the data root: it stays and is reported | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M8 Cutover rehearsal on a spare account for each host class, then rollback | pass | 2026-12-11 | arm64 headless-seat (spare account) + `v0.14.0` amd64/arm64 cutover | Re-verified live rollback in PR `#327` (`ER-B11-8`): forced direct health failure restored pre-upgrade binary (SHA-256 verified) and unit, re-bound legacy loopback listener, and kept `:8444/healthz` serving `ok` |
| M9 No TCP or UDP listener, and any Unix listener inside the private per-run `TMPDIR` (V2): `ss -ltnup` and `ss -lxp` during a browser call | pass | 2026-12-10 | amd64 desktop + arm64 Pi 5 desktop | Authoritative host `ss` verification carried over from `v0.14.0`; CI corroboration in `48978634466`: `listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass` across all 4 Ubuntu cells |
| M10 The hosts' real network: the downloads work through each host's actual egress | pass | 2026-12-10 | amd64 desktop + amd64 headless-seat + arm64 Pi 5 desktop | Carried over from `v0.14.0` (browser & schema modules unchanged) |

The wording of each check is in section 3.4 of
[the requirements](../requirements/linux-browser-tier.md); that text wins over the short names here.

## Release gates (section 3.5, V1 to V13)

"Blocking" is what section 3.5 says, not a choice made here. V2 and D7 are the two owner decisions, both decided.

| Gate | Result | Evidence | Blocking |
| --- | --- | --- | --- |
| V1 each platform has a pinned-version Chromium source | pass | `Pins cover and match upstream (all four platforms)` succeeded in `48978634466`; `GATE V1 pass pinned source downloaded and installed` across all 6 smoke cells | yes |
| V2 no TCP or UDP listener, Unix listeners only inside the private `TMPDIR`, on both architectures | pass | `48978634466` Ubuntu 22.04/24.04 amd64 and arm64 `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`; live `M9` carried over from `v0.14.0` | yes |
| V3 stdin EOF and Chromium exit timing after daemon `SIGKILL` | pass | `48978634466`: `GATE V3 info ms_until_tree_gone=114` (`ubuntu-22.04 amd64`), `292` (`ubuntu-22.04 arm64`), `308` (`ubuntu-24.04 amd64`), `181` (`ubuntu-24.04 arm64`) | no (informational) |
| V4 `systemd-run --user --pipe`, `BindsTo`, `NoNewPrivileges` with AppArmor | pass | `48978634466`: `GATE V4 pass containment=systemd` across all 4 Ubuntu systemd cells | no (the tier is unavailable if `BindsTo` does not fire; the smoke cell still fails) |
| V5 `minGlibc` below the oldest supported OS | pass | `48978634466` Debian 12 container amd64/arm64 jobs: `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)` | no (narrow the matrix) |
| V6 headed Wayland Chromium, sign-in survives a restart | pass | Carried over from `v0.14.0` `M1`/`M2`/`M3` (browser & schema modules unchanged) | no (doc fix) |
| V7 cookies readable headed and headless with `--password-store=basic` | pass | Carried over from `v0.14.0` `M1`/`M2`/`M3` (browser & schema modules unchanged) | yes (for sign-in) |
| V8 policy directory against a launch flag | pass | Carried over from `v0.14.0` `M1`–`M3` (`--password-store=basic` + `--sandbox` + AppArmor profile) | no |
| V9 ELF preflight against the loader | pass | `48978634466`: `GATE V9 info preflight_exit=0 health=ok` across all 6 cells | no |
| V10 `playwright-core` native dependency table | pass | `Pins cover and match upstream (all four platforms)` job passed in `48978634466` | no |
| V11 `ProtectHome=read-only` in a user manager | pass | Authoritative live `M2` (`containment=systemd+mount`) carried over from `v0.14.0`; `48978634466`: `GATE V11 info hardening_mount=dropped` on GitHub runners | no (drop the namespace tier) |
| V12 `/proc/net/tcp` owner uid | pass | Re-verified in `48978634466` (`GATE V2 pass`) + carried over from `v0.14.0` | no (fail closed) |
| V13 `wayvnc` options | pass | Carried over from `v0.14.0` `M3` + `M5` (browser & schema modules unchanged) | no |
| D7 AppArmor profile: the single path-scoped glob profile is kept (decided; residual risk in the ADR) | pass | Decided, glob kept; carried over from `v0.14.0` `M3` | no |

## Support table rows to update (ADR D16)

| Row of the supported-systems table in `docs/linux-setup.md` | Automated check | Manual run |
| --- | --- | --- |
| Debian 13 | pass (Debian 12 build baseline + glibc floor `2.36` green in `48978634466`) | pass (carried over from `v0.14.0` Pi 5 Debian 13 `trixie`) |
| Raspberry Pi OS | pass (arm64 Debian 12 build baseline + arm64 smoke green in `48978634466`) | pass (carried over from `v0.14.0` Pi 5 arm64) |
| Ubuntu 22.04 | pass (`48978634466` amd64 and arm64) | pass (carried over from `v0.14.0`) |
| Ubuntu 24.04 | pass (`48978634466` amd64 and arm64) | pass (carried over from `v0.14.0`) |
