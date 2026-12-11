# Linux release record, 0.15.1

Release record for `v0.15.1` from `main` (`58d5c99d` plus the `0.15.1` version bump in `Sources/oab-computer/main.swift`, the `scripts/install-prebuilt.sh` deprecation-message cleanup, and this release record). Automated smoke cells and `V1`–`V5`/`V9`/`V10`–`V12` below are freshly verified against `origin/main` (`58d5c99d`) in `linux-release-smoke.yml` run `48855842721` (8/8 jobs `success`), and PR checks on `#329` passed 16/16. Per owner and release ruling (`2026-12-10`), manual browser-tier checks `M1`–`M10` carry over from `v0.14.0` verification recorded in [`linux-0.14.0.md`](linux-0.14.0.md), with `M8` installer cutover/rollback re-verified against `#327` (`ER-B11-8`). Host classes only are named below; no host names, tailnet names, addresses, logins or tokens appear.

## Changed surfaces (`v0.15.0..58d5c99`, 31 files) & per-PR attribution

- **Unchanged managed browser-tier & schema-validation surfaces:** `git diff --stat v0.15.0..58d5c99` is `0` files changed across the 28 browser-tier/schema `.rs` modules under `poc/reverse-attach-linux/src/` (`backend.rs`, `browser_cli.rs`, `cancel.rs`, `catalog.rs`, `child.rs`, `consent.rs`, `containment.rs`, `download.rs`, `elf.rs`, `external.rs`, `extract.rs`, `hardening.rs`, `health.rs`, `install.rs`, `legacy.rs`, `manifest.rs`, `npm.rs`, `probe.rs`, `proc.rs`, `procnet.rs`, `run_record.rs`, `schema_shape.rs`, `signin.rs`, `sigstop.rs`, `state.rs`, `stdio_client.rs`, `sweep.rs`, `unit.rs`) and `poc/reverse-attach-linux/src/platform/`.
- **PR `#319` (`2744ff4`, `#318`) — `.github/workflows/ci.yml`:** Adds pinned ShellCheck `0.12.0` CI gate; no runtime, browser, or installer code changes.
- **PR `#315` (`b576b28`, `#265`) — `poc/reverse-attach-linux/src/direct_bind.rs`:** Publishes TLS certificate and private key as one atomic generation; verified by unit/integration tests and CI `Linux hands node`.
- **PR `#316` (`686ad58`, `#270`) — `docs/linux-setup.md`, `poc/reverse-attach-linux/src/{audit.rs,direct_bind.rs,docs_table.rs,http.rs}`:** Bounds pre-auth WhoIs lookups and audit log cost; auth/audit surfaces verified by unit tests (`ER-B11-1`/`ER-B11-2`/`ER-B11-3` pre-auth & audit checks in `#316` review) and head CI (`16/16`).
- **PR `#317` (`aea0bff`, `#292`) — `Sources/InstanceMCPCore/{AuthPolicy.swift,FirstRunSetup.swift,MCPHTTPEndpoint.swift}`, `Sources/oab-computer/{StatusItemController.swift,main.swift}`, `Tests/InstanceMCPCoreTests/{FirstRunSetupTests.swift,HTTPConformanceTests.swift}`, `docs/designs/short-lived-credentials.md`, `docs/linux-setup.md`, `docs/requirements/authn.md`, `poc/reverse-attach-linux/src/{auth.rs,docs_table.rs,main.rs}`, `scripts/{install-linux.sh,install-prebuilt.sh,test-install-linux.sh}`:** Adds per-node `rotate-token` and live token reload; token/installer/auth surfaces verified by `auth`/`main` tests, `test-install-linux.sh` (`flock` rotation cases), `#317` review (`ER-B11-1`/`ER-B11-2`/`ER-B11-3`), and head CI (`16/16`).
- **PR `#324` (`961e746`, `#321`) — `poc/reverse-attach-linux/src/http.rs`:** Extracts parameterized direct-bind audit helper; verified by `http` tests and head CI (`16/16`).
- **PR `#323` (`7d20eaf`, `#320`) — `poc/reverse-attach-linux/src/procnet_tests.rs`:** Isolates stub socket scan into a dedicated child test helper; test-only.
- **PR `#327` (`58d5c99`, `#326`) — `README.md`, `docs/{linux-cutover.md,linux-setup.md,oracle-cloud-refarch.md,parity-checklist.md,requirements/linux-browser-tier.md}`, `poc/reverse-attach-linux/{README.md,smoke.sh,src/auth.rs,src/direct_bind.rs,src/docs_table.rs,src/http.rs,tests/switchboard.rs}`, `scripts/{install-linux.sh,test-install-linux.sh,test-legacy-agent.sh,test-name-consistency.sh}`:** Removes plain-HTTP loopback listener and `BIND` parsing (direct-only Linux), narrows `:8444` cleanup with pre-removal revalidation, and restores both binary and unit on health-check rollback; verified by `smoke.sh`, `tests/switchboard.rs`, `test-install-linux.sh`, live `ER-B11-8`, `linux-release-smoke.yml` (`48855842721`, `8/8`), and head CI (`16/16`).
- **Carry-over justification (`M1`–`M10`):** All 28 managed browser-tier and schema modules plus `platform/` are unchanged across `v0.15.0..58d5c99`. Surfaces modified by `#315`, `#316`, `#317`, `#319`, `#323`, `#324`, and `#327` (including token, installer, and auth paths) are covered by per-PR verification (`ER-B11-1`/`ER-B11-2`/`ER-B11-3`, `ER-B11-8`), `linux-release-smoke.yml` run `48855842721` (`8/8` cells/gates `success`), and `#329` CI (`16/16`), with `M8` installer cutover/rollback re-verified against `#327`.

## Release

| Field | Value |
| --- | --- |
| Version | 0.15.1 |
| Commit | `58d5c99d` (informational: smoke-verified `origin/main` base commit; `v0.15.1` will tag the PR merge commit adding `main.swift`, `install-prebuilt.sh`, and this record) |
| Date | 2026-12-11 |
| Person | Release verification operator (`OpenAB` automation + owner sign-off flow) |
| Smoke run URL (`linux-release-smoke.yml`, dispatched on `main`) | <https://github.com/openabdev/openab-computer/actions/runs/48855842721> |

## Automated smoke cells (section 3.3, from the smoke run above)

| Cell | Result | Notes |
| --- | --- | --- |
| Ubuntu 22.04 amd64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=336` |
| Ubuntu 22.04 arm64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=292` |
| Ubuntu 24.04 amd64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=231` |
| Ubuntu 24.04 arm64 | pass | `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE V11 info hardening_mount=dropped`, `GATE survivors pass nothing from the install directory remains`, `GATE V3 info ms_until_tree_gone=308` |
| Debian 12 container amd64 | pass | `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)`, `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok` |
| Debian 12 container arm64 | pass | `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)`, `GATE V1 pass pinned source downloaded and installed`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok` |

## Manual checks (section 3.4, M1 to M10 — carried over from `2026-12-10` `v0.14.0`, `M8` re-verified on `#327`)

| Check | Result | Date | Host class | Notes |
| --- | --- | --- | --- | --- |
| M1 amd64 desktop host with a seat: install, consent text, sign-in, restart, session persists | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04, glibc 2.39) | Carried over from `v0.14.0` (`docs/release-records/linux-0.14.0.md`; browser & schema modules unchanged) |
| M2 arm64 desktop host with a seat: the same, plus memory in use | pass | 2026-12-10 | arm64 desktop (Raspberry Pi 5 Debian 13, glibc 2.41) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M3 Headless-seat host with the AppArmor restriction: profile listed, health check fails without it and succeeds with it, sign-in through `screenshot`, `mouse` and `key` | pass | 2026-12-10 | amd64 headless-seat (Ubuntu 24.04, AppArmor `unprivileged_userns=on`) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M4 Each architecture: full install and run on the oldest supported host available (Debian 13 / Raspberry Pi OS hardware on arm64; Ubuntu 24.04 or Debian 13 on amd64), and glibc floor check against the build baseline (<= 2.36) | pass | 2026-12-10 | amd64 Ubuntu 24.04 + arm64 Pi 5 Debian 13 + Debian 12 builders | Authoritative host run carried over from `v0.14.0`; Debian 12 container builds in `48855842721` passed `GATE glibc pass ... needs GLIBC_2.34 at most (max 2.36)` |
| M5 Transient-unit mode: `kill -9` the daemon, restart, `systemctl stop`, reboot; `browser signin` over SSH and `kill -9` the CLI; a hand-started daemon is refused (`daemon_not_unit_main`) | pass | 2026-12-10 | amd64 headless-seat (Ubuntu 24.04) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M6 `browser update` with a deliberately broken pin (debug build) keeps the old version | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M7 `browser remove` with an unrelated directory inside the data root: it stays and is reported | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04) | Carried over from `v0.14.0` (browser & schema modules unchanged) |
| M8 Cutover rehearsal on a spare account for each host class, then rollback | pass | 2026-12-11 | arm64 headless-seat (spare account) + `v0.14.0` amd64/arm64 cutover | Re-verified live rollback in PR `#327` (`ER-B11-8`): forced direct health failure restored pre-upgrade binary (SHA-256 verified) and unit, re-bound legacy loopback listener, and kept `:8444/healthz` serving `ok` |
| M9 No TCP or UDP listener, and any Unix listener inside the private per-run `TMPDIR` (V2): `ss -ltnup` and `ss -lxp` during a browser call | pass | 2026-12-10 | amd64 desktop + arm64 Pi 5 desktop | Authoritative host `ss` verification carried over from `v0.14.0`; CI corroboration in `48855842721`: `listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass` across all 4 Ubuntu cells |
| M10 The hosts' real network: the downloads work through each host's actual egress | pass | 2026-12-10 | amd64 desktop + amd64 headless-seat + arm64 Pi 5 desktop | Carried over from `v0.14.0` (browser & schema modules unchanged) |

The wording of each check is in section 3.4 of
[the requirements](../requirements/linux-browser-tier.md); that text wins over the short names here.

## Release gates (section 3.5, V1 to V13)

"Blocking" is what section 3.5 says, not a choice made here. V2 and D7 are the two owner decisions, both decided.

| Gate | Result | Evidence | Blocking |
| --- | --- | --- | --- |
| V1 each platform has a pinned-version Chromium source | pass | `Pins cover and match upstream (all four platforms)` succeeded in `48855842721`; `GATE V1 pass pinned source downloaded and installed` across all 6 smoke cells | yes |
| V2 no TCP or UDP listener, Unix listeners only inside the private `TMPDIR`, on both architectures | pass | `48855842721` Ubuntu 22.04/24.04 amd64 and arm64 `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`; live `M9` carried over from `v0.14.0` | yes |
| V3 stdin EOF and Chromium exit timing after daemon `SIGKILL` | pass | `48855842721`: `GATE V3 info ms_until_tree_gone=336` (`ubuntu-22.04 amd64`), `292` (`ubuntu-22.04 arm64`), `231` (`ubuntu-24.04 amd64`), `308` (`ubuntu-24.04 arm64`) | no (informational) |
| V4 `systemd-run --user --pipe`, `BindsTo`, `NoNewPrivileges` with AppArmor | pass | `48855842721`: `GATE V4 pass containment=systemd` across all 4 Ubuntu systemd cells | no (the tier is unavailable if `BindsTo` does not fire; the smoke cell still fails) |
| V5 `minGlibc` below the oldest supported OS | pass | `48855842721` Debian 12 container amd64/arm64 jobs: `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)` | no (narrow the matrix) |
| V6 headed Wayland Chromium, sign-in survives a restart | pass | Carried over from `v0.14.0` `M1`/`M2`/`M3` (browser & schema modules unchanged) | no (doc fix) |
| V7 cookies readable headed and headless with `--password-store=basic` | pass | Carried over from `v0.14.0` `M1`/`M2`/`M3` (browser & schema modules unchanged) | yes (for sign-in) |
| V8 policy directory against a launch flag | pass | Carried over from `v0.14.0` `M1`–`M3` (`--password-store=basic` + `--sandbox` + AppArmor profile) | no |
| V9 ELF preflight against the loader | pass | `48855842721`: `GATE V9 info preflight_exit=0 health=ok` across all 6 cells | no |
| V10 `playwright-core` native dependency table | pass | `Pins cover and match upstream (all four platforms)` job passed in `48855842721` | no |
| V11 `ProtectHome=read-only` in a user manager | pass | Authoritative live `M2` (`containment=systemd+mount`) carried over from `v0.14.0`; `48855842721`: `GATE V11 info hardening_mount=dropped` on GitHub runners | no (drop the namespace tier) |
| V12 `/proc/net/tcp` owner uid | pass | Re-verified in `48855842721` (`GATE V2 pass`) + carried over from `v0.14.0` | no (fail closed) |
| V13 `wayvnc` options | pass | Carried over from `v0.14.0` `M3` + `M5` (browser & schema modules unchanged) | no |
| D7 AppArmor profile: the single path-scoped glob profile is kept (decided; residual risk in the ADR) | pass | Decided, glob kept; carried over from `v0.14.0` `M3` | no |

## Support table rows to update (ADR D16)

| Row of the supported-systems table in `docs/linux-setup.md` | Automated check | Manual run |
| --- | --- | --- |
| Debian 13 | pass (Debian 12 build baseline + glibc floor `2.36` green in `48855842721`) | pass (carried over from `v0.14.0` Pi 5 Debian 13 `trixie`) |
| Raspberry Pi OS | pass (arm64 Debian 12 build baseline + arm64 smoke green in `48855842721`) | pass (carried over from `v0.14.0` Pi 5 arm64) |
| Ubuntu 22.04 | pass (`48855842721` amd64 and arm64) | pass (carried over from `v0.14.0`) |
| Ubuntu 24.04 | pass (`48855842721` amd64 and arm64) | pass (carried over from `v0.14.0`) |
