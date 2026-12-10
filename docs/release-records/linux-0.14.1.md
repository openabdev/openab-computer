# Linux release record, 0.14.1

Release record for `v0.14.1`, cut from `release/0.14.1` (`v0.14.0` plus `#307` macOS installer backport). **Scope note:** `v0.14.1` changes only the macOS installer and packaging scripts; all Linux code (`poc/reverse-attach-linux/` and `scripts/install-linux.sh`) is byte-identical to `v0.14.0`. Automated smoke cells and `V1`–`V5`/`V9`/`V11` below are freshly verified against the `0.14.1` candidate commit (`5921c547`) in run `48552520685`; per release ruling, manual checks `M1`–`M10` carry over from today's (`2026-12-10`) `v0.14.0` verification recorded in [`linux-0.14.0.md`](linux-0.14.0.md). Host classes only are named below; no host names, tailnet names, addresses, logins or tokens appear.

## Release

| Field | Value |
| --- | --- |
| Version | 0.14.1 |
| Commit | `5921c547` (`chore: bump version to 0.14.1` on `release/0.14.1`; Linux source identical to `v0.14.0`) |
| Date | 2026-12-10 |
| Person | Release verification operator (`OpenAB` automation + owner sign-off flow) |
| Smoke run URL (`linux-release-smoke.yml`, dispatched on the release candidate) | <https://github.com/openabdev/openab-computer/actions/runs/48552520685> |

## Automated smoke cells (section 3.3, from the smoke run above)

| Cell | Result | Notes |
| --- | --- | --- |
| Ubuntu 22.04 amd64 | pass | `GATE V1 pass`, `GATE health pass`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE survivors pass`, `GATE V3 info ms_until_tree_gone=340` |
| Ubuntu 22.04 arm64 | pass | `GATE V1 pass`, `GATE health pass`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE survivors pass`, `GATE V3 info ms_until_tree_gone=275` |
| Ubuntu 24.04 amd64 | pass | `GATE V1 pass`, `GATE health pass`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE survivors pass`, `GATE V3 info ms_until_tree_gone=228` |
| Ubuntu 24.04 arm64 | pass | `GATE V1 pass`, `GATE health pass`, `GATE V4 pass containment=systemd`, `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass`, `GATE survivors pass`, `GATE V3 info ms_until_tree_gone=321` |
| Debian 12 container amd64 | pass | `GATE glibc pass ... needs GLIBC_2.34 at most (max 2.36)`, `GATE V1 pass`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok` |
| Debian 12 container arm64 | pass | `GATE glibc pass ... needs GLIBC_2.34 at most (max 2.36)`, `GATE V1 pass`, `GATE health pass headless health check`, `GATE V9 info preflight_exit=0 health=ok` |

## Manual checks (section 3.4, M1 to M10 — carried over from `2026-12-10` `v0.14.0`, Linux unchanged)

| Check | Result | Date | Host class | Notes |
| --- | --- | --- | --- | --- |
| M1 amd64 desktop host with a seat: install, consent text, sign-in, restart, session persists | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04, glibc 2.39) | Carried over from `v0.14.0` (`docs/release-records/linux-0.14.0.md`, identical Linux code): checked `browser plan` consent, `browser install` (`containment_selftest pass=true`), headed `browser signin` (`M1_014_SIGNIN_EXIT: 0`), and cookie persistence before and after `systemctl --user restart` (`backend: managed`, `containment: systemd`) |
| M2 arm64 desktop host with a seat: the same, plus memory in use | pass | 2026-12-10 | arm64 desktop (Raspberry Pi 5 Debian 13, glibc 2.41) | Carried over from `v0.14.0` (identical Linux code): `browser plan` + `browser preflight` (`ok`), `browser install` (`containment_selftest pass=true elapsed_ms=1846`), `browser signin` (`M2_SIGNIN_EXIT: 0`), cookie persisted across restart (`M2_BEFORE_RESTART: True`, `M2_AFTER_RESTART: True`); live browser tree memory `1152.1 MiB` RSS (`1179728` KiB across Chromium + Playwright MCP) |
| M3 Headless-seat host with the AppArmor restriction: profile listed, health check fails without it and succeeds with it, sign-in through `screenshot`, `mouse` and `key` | pass | 2026-12-10 | amd64 headless-seat (Ubuntu 24.04, AppArmor `unprivileged_userns=on`) | Carried over from `v0.14.0` (identical Linux code): preflight listed `oab-computer-chromium-<hash>`; `browser install` failed `class=health_check_failed` (`M3_NO_AA_EXIT=1`) without profile and passed after load (`containment_selftest pass=true elapsed_ms=1537`); `screenshot`, `mouse`, and `key` succeeded during live `browser signin`; `SIGNIN_EXIT: 0` and cookie persisted (`M3_014_COOKIE_RECHECK: True`) |
| M4 Each architecture: full install and run on the oldest supported host available (Debian 13 / Raspberry Pi OS hardware on arm64; Ubuntu 24.04 or Debian 13 on amd64), and glibc floor check against the build baseline (<= 2.36) | pass | 2026-12-10 | amd64 Ubuntu 24.04 + arm64 Pi 5 Debian 13 + Debian 12 builders | Carried over from `v0.14.0` (`glibc 2.39` / `2.41`); both Debian 12 container builds in `48552520685` passed `GATE glibc pass ... needs GLIBC_2.34 at most (max 2.36)` |
| M5 Transient-unit mode: `kill -9` the daemon, restart, `systemctl stop`, reboot; `browser signin` over SSH and `kill -9` the CLI; a hand-started daemon is refused (`daemon_not_unit_main`) | pass | 2026-12-10 | amd64 headless-seat (Ubuntu 24.04, owner-approved reboot) | Carried over from `v0.14.0` (identical Linux code): `kill -9` MainPID gave `0` survivors + auto-restart `active` (`M5_014_POST_KILL9_ERR: False`); `systemctl stop` gave `0` survivors; `kill -9` PTY `browser signin` swept cleanly; hand-started daemon refused `daemon_not_unit_main`; approved host reboot recovered seat and daemon |
| M6 `browser update` with a deliberately broken pin (debug build) keeps the old version | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04) | Carried over from `v0.14.0` (identical Linux code): zeroed `linux-x64` Node SHA-256 failed `update_failed class=digest_mismatch` (`M6_014_EXIT=1`); `browser status` retained pinned manifest with `pins_match: true` |
| M7 `browser remove` with an unrelated directory inside the data root: it stays and is reported | pass | 2026-12-10 | amd64 desktop (Ubuntu 24.04) | Carried over from `v0.14.0` (identical Linux code): `browser remove` printed `left in place: unrelated-keep-me (no installer marker)` and preserved `unrelated-keep-me/marker.txt` |
| M8 Cutover rehearsal on a spare account for each host class, then rollback | pass | 2026-12-10 | amd64 desktop + arm64 Pi 5 desktop (spare accounts) | Carried over from `v0.14.0` (identical Linux code): staged backup, disabled legacy unit, removed dedicated drop-in via `dropin_is_ours`, verified `backend: managed` + `kill -9` (`0` survivors), then executed full rollback restoring legacy unit and listener on both architectures |
| M9 No TCP or UDP listener, and any Unix listener inside the private per-run `TMPDIR` (V2): `ss -ltnup` and `ss -lxp` during a browser call | pass | 2026-12-10 | amd64 desktop + arm64 Pi 5 desktop | Carried over from `v0.14.0` (identical Linux code) and re-verified on live CI cells in `48552520685`: `listeners: tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass` |
| M10 The hosts' real network: the downloads work through each host's actual egress | pass | 2026-12-10 | amd64 desktop + amd64 headless-seat + arm64 Pi 5 desktop | Carried over from `v0.14.0` (identical Linux code): pinned Node.js, Chromium, and `@playwright/mcp` packages downloaded and verified through each host's egress |

The wording of each check is in section 3.4 of
[the requirements](../requirements/linux-browser-tier.md); that text wins over the short names here.

## Release gates (section 3.5, V1 to V13)

"Blocking" is what section 3.5 says, not a choice made here. V2 and D7 are the two owner decisions, both decided.

| Gate | Result | Evidence | Blocking |
| --- | --- | --- | --- |
| V1 each platform has a pinned-version Chromium source | pass | `Pins cover and match upstream (all four platforms)` job succeeded in smoke run `48552520685`; `GATE V1 pass pinned source downloaded and installed` across all 6 smoke cells | yes |
| V2 no TCP or UDP listener, Unix listeners only inside the private `TMPDIR`, on both architectures | pass | amd64 `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass` (`48552520685`); arm64 `GATE V2 pass listeners=tcp=0 udp=0 unix=2 unix_outside=0 tmpdir=ok result=pass` (`48552520685`); live `M9` carried over from `v0.14.0` | yes |
| V3 stdin EOF and Chromium exit timing after daemon `SIGKILL` | pass | `48552520685`: `GATE V3 info ms_until_tree_gone=228` (`ubuntu-24.04 amd64`), `321` (`ubuntu-24.04 arm64`), `340` (`ubuntu-22.04 amd64`), `275` (`ubuntu-22.04 arm64`) | no (informational) |
| V4 `systemd-run --user --pipe`, `BindsTo`, `NoNewPrivileges` with AppArmor | pass | `48552520685`: `GATE V4 pass containment=systemd` across all 4 Ubuntu systemd cells; live `M1`/`M2` carried over from `v0.14.0` | no (the tier is unavailable if `BindsTo` does not fire; the smoke cell still fails) |
| V5 `minGlibc` below the oldest supported OS | pass | `48552520685` Debian 12 container jobs: `GATE glibc pass poc/reverse-attach-linux/target/release/oab-computer needs GLIBC_2.34 at most (max 2.36)` (below `glibc 2.39` / `2.41`) | no (narrow the matrix) |
| V6 headed Wayland Chromium, sign-in survives a restart | pass | Carried over from `v0.14.0` `M1`/`M2`/`M3` (identical Linux code): all exited `0` and persisted across daemon restarts | no (doc fix) |
| V7 cookies readable headed and headless with `--password-store=basic` | pass | Carried over from `v0.14.0` `M1`/`M2`/`M3` (identical Linux code) | yes (for sign-in) |
| V8 policy directory against a launch flag | pass | Carried over from `v0.14.0` `M1`–`M3` (`--password-store=basic` + `--sandbox` + AppArmor profile) | no |
| V9 ELF preflight against the loader | pass | `48552520685`: `GATE V9 info preflight_exit=0 health=ok` across all 6 smoke cells | no |
| V10 `playwright-core` native dependency table | pass | `Pins cover and match upstream (all four platforms)` job passed in `48552520685` | no |
| V11 `ProtectHome=read-only` in a user manager | pass | `48552520685`: `GATE V11 info hardening_mount=dropped` on GitHub runners; live `M2` (`containment=systemd+mount`) carried over from `v0.14.0` | no (drop the namespace tier) |
| V12 `/proc/net/tcp` owner uid | pass | Re-verified in `48552520685` (`GATE V2 pass`) + carried over from `v0.14.0` `M1`/`M2`/`M9` | no (fail closed) |
| V13 `wayvnc` options | pass | Carried over from `v0.14.0` `M3` + `M5` (identical Linux code) | no |
| D7 AppArmor profile: the single path-scoped glob profile is kept (decided; residual risk in the ADR) | pass | Decided, glob kept; carried over from `v0.14.0` `M3` (`health_check_failed` without profile, `containment_selftest pass=true` with profile) | no |

## Support table rows to update (ADR D16)

| Row of the supported-systems table in `docs/linux-setup.md` | Automated check | Manual run |
| --- | --- | --- |
| Debian 13 | pass (Debian 12 build baseline + glibc floor `2.36` green in `48552520685`) | pass (carried over from `v0.14.0` Pi 5 Debian 13 `trixie` `M2`/`M4`/`M8`/`M9`/`M10`) |
| Raspberry Pi OS | pass (arm64 Debian 12 build baseline + arm64 smoke green in `48552520685`) | pass (carried over from `v0.14.0` Pi 5 arm64 `M2`/`M4`/`M8`/`M9`/`M10`) |
| Ubuntu 22.04 | pass (`48552520685` amd64 and arm64) | pass (carried over from `v0.14.0` policy + smoke) |
| Ubuntu 24.04 | pass (`48552520685` amd64 and arm64) | pass (carried over from `v0.14.0` `M1`/`M3`–`M10`) |
