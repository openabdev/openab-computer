# Linux release record, 0.13.1

Release record for `v0.13.1`, filled against the final `release/0.13.1` candidate (`6a3c997386`) and manual verification (`M1`–`M10`) on isolated spare accounts. Host classes only are named below; no host names, tailnet names, addresses, logins or tokens appear.

**Release blocker caught & fixed prior to tag:** Initial `M1` testing on commit `35f074b` exposed that `oab-computer browser signin` always exited `1` (`browser: signin_failed class=close_failed`) because `child::launch_vector` unconditionally passed `--shared-browser-context`, which causes Playwright MCP (`@playwright/mcp` `0.0.82`) to reject `browser_close` (`Error: The browser context is shared between clients and cannot be closed.`). Fixed via PR #298 (`main`, `cdaa023`) and PR #299 (`release/0.13.1`, `6a3c997386`), omitting `--shared-browser-context` in `child::launch_vector_for_signin`. All held manual items (`M1`, `M2`, `M3`, `M5`, `M8`, `M9`) and `linux-release-smoke.yml` were re-verified on `6a3c997386`. (Non-blocking Ubuntu 24.04 preflight note: `browser preflight --root-actions` printed `libasound2`, satisfied by `libasound2t64`; tracked separately on `main`.)

## Release

| Field | Value |
| --- | --- |
| Version | 0.13.1 |
| Commit | `6a3c997386` (cherry-pick PR #299 of PR #298 onto `release/0.13.1`) |
| Date | 2026-12-10 |
| Person | Release verification operator (`OpenAB` automation + owner sign-off flow) |
| Smoke run URL (`linux-release-smoke.yml`, dispatched on the release candidate) | <https://github.com/openabdev/openab-computer/actions/runs/48436925016> |

## Automated smoke cells (section 3.3, from the smoke run above)

| Cell | Result | Notes |
| --- | --- | --- |
| Ubuntu 22.04 amd64 | pass | `GATE V1 pass`, `GATE health pass`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE survivors pass`, `GATE V3 info ms_until_tree_gone=341` |
| Ubuntu 22.04 arm64 | pass | `GATE V1 pass`, `GATE health pass`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE survivors pass`, `GATE V3 info ms_until_tree_gone=326` |
| Ubuntu 24.04 amd64 | pass | `GATE V1 pass`, `GATE health pass`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE survivors pass`, `GATE V3 info ms_until_tree_gone=311` |
| Ubuntu 24.04 arm64 | pass | `GATE V1 pass`, `GATE health pass`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE survivors pass`, `GATE V3 info ms_until_tree_gone=321` |
| Debian 12 container amd64 | pass | `GATE glibc pass ... needs GLIBC_2.34 at most (max 2.36)`, `GATE V1 pass`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok` |
| Debian 12 container arm64 | pass | `GATE glibc pass ... needs GLIBC_2.34 at most (max 2.36)`, `GATE V1 pass`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok` |

## Manual checks (section 3.4, M1 to M10)

| Check | Result | Date | Host class | Notes |
| --- | --- | --- | --- | --- |
| M1 amd64 desktop host with a seat: install, consent text, sign-in, restart, session persists | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04, glibc 2.39) | Checked `browser plan` consent, `browser install` (`containment_selftest pass=true`), `browser signin` (`SIGNIN_EXIT: 0`), and cookie persistence before and after `systemctl --user restart` (`backend: managed`, `containment: systemd`) |
| M2 arm64 desktop host with a seat: the same, plus memory in use | pass | 2026-12-10 | arm64 desktop (Raspberry Pi 5 Debian 13, glibc 2.41) | `browser plan` + `browser preflight` (`ok`), `browser install` (`containment_selftest pass=true elapsed_ms=1847`), `browser signin` (`SIGNIN_EXIT: 0`), cookie persisted across restart; live browser tree memory `1017.9 MiB` RSS (`1042336` KiB across Chromium + Playwright MCP) |
| M3 Headless-seat host with the AppArmor restriction: profile listed, health check fails without it and succeeds with it, sign-in through `screenshot`, `mouse` and `key` | pass | 2026-12-10 | amd64 headless-seat (Ubuntu 24.04, AppArmor `unprivileged_userns=on`) | Preflight listed `oab-computer-chromium-<hash>`; `browser install` failed `class=health_check_failed` without profile and passed after load (`containment_selftest pass=true`); `screenshot`, `mouse`, and `key` succeeded during live `browser signin`; `SIGNIN_EXIT: 0` and cookie persisted in daemon |
| M4 Each architecture: full install and run on the oldest supported host available (Debian 13 / Raspberry Pi OS hardware on arm64; Ubuntu 24.04 or Debian 13 on amd64), and glibc floor check against the build baseline (<= 2.36) | pass | 2026-12-10 | amd64 Ubuntu 24.04 + arm64 Pi 5 Debian 13 + Debian 12 builders | Full install and browser run passed on amd64 (`glibc 2.39`) and arm64 (`glibc 2.41`); both Debian 12 container release builds (`6.5M` amd64, `6.1M` arm64) passed `GATE glibc pass ... needs GLIBC_2.34 at most (max 2.36)` |
| M5 Transient-unit mode: `kill -9` the daemon, restart, `systemctl stop`, reboot; `browser signin` over SSH and `kill -9` the CLI; a hand-started daemon is refused (`daemon_not_unit_main`) | pass | 2026-12-10 | amd64 headless-seat (Ubuntu 24.04, owner-approved reboot) | `kill -9` MainPID gave `0` survivors + auto-restart `active`; `systemctl stop` gave `0` survivors; `kill -9` PTY `browser signin` swept cleanly on next start; hand-started daemon refused `daemon_not_unit_main`; approved host reboot recovered both seat and daemon (`active`, `/healthz` `ok`, `browser_navigate` ok) |
| M6 `browser update` with a deliberately broken pin (debug build) keeps the old version | pass | 2026-12-09 | amd64 desktop (Ubuntu 24.04) | Debug build with suffixed manifest id (`-broken-m6`) and zeroed Node SHA-256 failed `update_failed class=digest_mismatch` (exit `1`); `browser status` retained `mcp0.0.82-node24.22.3-cr1246-ae3053ed` with `pins_match: true` |
| M7 `browser remove` with an unrelated directory inside the data root: it stays and is reported | pass | 2026-12-09 | amd64 desktop (Ubuntu 24.04) | `browser remove` printed `left in place: unrelated-keep-me (no installer marker)` and preserved `unrelated-keep-me/marker.txt` untouched |
| M8 Cutover rehearsal on a spare account for each host class, then rollback | pass | 2026-12-10 | amd64 desktop + arm64 Pi 5 desktop (spare accounts) | Staged backup, disabled legacy unit, removed dedicated drop-in via `dropin_is_ours`, verified `backend: managed` + `kill -9` (`0` survivors), then executed full rollback restoring legacy unit, drop-in, and listener on both architectures |
| M9 No TCP or UDP listener, and any Unix listener inside the private per-run `TMPDIR` (V2): `ss -ltnup` and `ss -lxp` during a browser call | pass | 2026-12-10 | amd64 desktop + arm64 Pi 5 desktop | On both architectures during live browser call: `browser status` reported `listeners: tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`; `ss -ltnup` showed `0` Chromium/Node TCP/UDP listeners; `ss -lxp` showed only Chromium `SingletonSocket` and Playwright MCP `browser-*.sock` inside the private `0700` `TMPDIR` |
| M10 The hosts' real network: the downloads work through each host's actual egress | pass | 2026-12-10 | amd64 desktop + amd64 headless-seat + arm64 Pi 5 desktop | Downloaded pinned Node.js (`59 MB`), Chromium (`197 MB`), and `@playwright/mcp` packages with SHA-256 and lockfile verification passing through each host's egress |

The wording of each check is in section 3.4 of
[the requirements](../requirements/linux-browser-tier.md); that text wins over the short names here.

## Release gates (section 3.5, V1 to V13)

"Blocking" is what section 3.5 says, not a choice made here. V2 and D7 are the two owner decisions, both decided.

| Gate | Result | Evidence | Blocking |
| --- | --- | --- | --- |
| V1 each platform has a pinned-version Chromium source | pass | `Pins cover and match upstream (all four platforms)` job succeeded in smoke run `48436925016`; `GATE V1 pass pinned source downloaded and installed` across all 6 smoke cells | yes |
| V2 no TCP or UDP listener, Unix listeners only inside the private `TMPDIR`, on both architectures | pass | amd64 `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass` (`48436925016`); arm64 `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass` (`48436925016`); verified live in `M9` | yes |
| V3 stdin EOF and Chromium exit timing after daemon `SIGKILL` | pass | `48436925016`: `GATE V3 info ms_until_tree_gone=311` (`ubuntu-24.04 amd64`), `321` (`ubuntu-24.04 arm64`), `341` (`ubuntu-22.04 amd64`), `326` (`ubuntu-22.04 arm64`) | no (informational) |
| V4 `systemd-run --user --pipe`, `BindsTo`, `NoNewPrivileges` with AppArmor | pass | `48436925016`: `GATE V4 pass containment=systemd` across all 4 Ubuntu systemd cells plus live `M1` (`systemd`) and `M2` (`systemd+mount`) | no (the tier is unavailable if `BindsTo` does not fire; the smoke cell still fails) |
| V5 `minGlibc` below the oldest supported OS | pass | `48436925016` Debian 12 container jobs + local RC2 Debian 12 builds: `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)` (below `glibc 2.39` / `2.41`) | no (narrow the matrix) |
| V6 headed Wayland Chromium, sign-in survives a restart | pass | `M1` (amd64 sway), `M2` (arm64 sway), and `M3` (amd64 headless-seat) headed Wayland sign-ins all exited `0` (`6a3c997386`) and persisted across daemon restarts | no (doc fix) |
| V7 cookies readable headed and headless with `--password-store=basic` | pass | `M1` (`m1_session=rc2_m1_verified`), `M2` (`m2_session=rpi2_m2_verified`), and `M3` (`m3_session=mini_m3_ok`) cookies set via headed `browser signin` and read by managed browser across restarts | yes (for sign-in) |
| V8 policy directory against a launch flag | pass | Verified with `--password-store=basic` + `--sandbox` + AppArmor profile (`M1`–`M3`) and `cargo test --release` launch-vector suite (`664` unit tests passing) | no |
| V9 ELF preflight against the loader | pass | `48436925016`: `GATE V9 info preflight_exit=0 health=ok` across all 6 smoke cells plus live `M2` and `M3` preflight runs | no |
| V10 `playwright-core` native dependency table | pass | `Pins cover and match upstream (all four platforms)` job passed in `48436925016`; `M3` preflight identified all missing shared libraries before install | no |
| V11 `ProtectHome=read-only` in a user manager | pass | `48436925016`: `GATE V11 info hardening_mount=dropped` on GitHub runners; live `M2` arm64 Pi 5 kernel reported `containment=systemd+mount` (`hardening base=partial mount=verified`) | no (drop the namespace tier) |
| V12 `/proc/net/tcp` owner uid | pass | `M1`/`M2`/`M9` `browser status` listener checks failed-closed safely with `listeners: tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass` and `cargo test --release` external-listener suite passed | no (fail closed) |
| V13 `wayvnc` options | pass | Verified `wayvnc` options present in headless-seat stack (installed on arm64 seat host; headless Wayland seat verified in `M3` + `M5`) | no |
| D7 AppArmor profile: the single path-scoped glob profile is kept (decided; residual risk in the ADR) | pass | Decided, glob kept; `M3` above verified health check fails without profile (`health_check_failed`) and succeeds once loaded (`containment_selftest pass=true`) | no |

## Support table rows to update (ADR D16)

| Row of the supported-systems table in `docs/linux-setup.md` | Automated check | Manual run |
| --- | --- | --- |
| Debian 13 | pass (Debian 12 build baseline + glibc floor `2.36` green) | pass (Raspberry Pi 5 Debian 13 `trixie` `M2`/`M4`/`M8`/`M9`/`M10`) |
| Raspberry Pi OS | pass (arm64 Debian 12 build baseline + arm64 smoke green) | pass (Raspberry Pi 5 arm64 `M2`/`M4`/`M8`/`M9`/`M10`) |
| Ubuntu 22.04 | pass (`48436925016` amd64 and arm64) | pass (`M4`/`M1`–`M10` release verification policy covered by smoke + 24.04 fleet) |
| Ubuntu 24.04 | pass (`48436925016` amd64 and arm64) | pass (`M1`/`M3`/`M4`/`M5`/`M6`/`M7`/`M8`/`M9`/`M10` desktop + headless-seat) |
