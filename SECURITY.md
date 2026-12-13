# Security Policy

## Supported versions

Security fixes are released in new versions of openab-computer. Only the most
recent release is supported; if you are running an older version, upgrade
first and check whether the issue still reproduces. Published advisories list
the affected and patched versions for each issue.

## Reporting a vulnerability

Please report vulnerabilities privately through GitHub's private
vulnerability reporting:

https://github.com/openabdev/openab-computer/security/advisories/new

Do not open a public issue for a security problem.

A useful report includes:

- the affected version(s) and platform (macOS or Linux),
- a description of the issue and its security impact,
- steps to reproduce, or the code paths involved,
- any proposed fix, if you have one.

We aim to acknowledge new reports within 72 hours. We work with reporters on
coordinated disclosure: fixes are prepared privately, and the advisory is
published together with — or after — the release that fixes the issue.
Reporters are credited in the published advisory unless they prefer to remain
anonymous.

## Scope

This policy covers the openab-computer daemon, its installers, and the
release tooling in this repository.

## Switchboard Configuration Boundary (#368, #375)

Scope: macOS prebuilt installer (`scripts/install-prebuilt.sh`) file derivation.

Under the macOS same-user threat model, `oab-computer --menu-bar` loads
`switchboard.url`, `switchboard.secret`, and `switchboard.profile` at runtime
only after verifying `switchboard.menu-digest` against the Keychain-backed
HMAC-SHA256 key (#368, #369). Because `scripts/install-prebuilt.sh` cannot read
that Keychain item, a forged or unsealed config file cannot be laundered into
trusted dial-target, credential, or permission-profile flags in the LaunchAgent
plist.

### Closed exception: `switchboard.secure-set-value`

`~/.config/oab-computer/switchboard.secure-set-value` (first line, whitespace-stripped, equals `allow`)
-> `--switchboard-allow-secure-set-value` is a **named, closed**
operator-controlled exception outside the Keychain seal:

- **Rationale:** Under the declared same-user threat model, sealing this boolean
  adds no real guarantee: any same-user process that can write
  `switchboard.secure-set-value` can already edit the LaunchAgent plist
  directly.
- **Accepted residual risk:** This exception is an **accepted residual risk**
  (silent carry-over on installer re-run or upgrade), **not** a declaration that
  the file is trusted. To prevent silent carry-over, `scripts/install-prebuilt.sh`
  prints a prominent warning to `stderr` whenever it enables
  `--switchboard-allow-secure-set-value` from this file.

### Negative rule (closed allowlist)

- Any setting affecting the switchboard **dial target** (`--switchboard`),
  **credential** (`--switchboard-secret-file`), or **permission profile**
  (`--switchboard-profile`) is **permanently forbidden** from being derived by
  the installer from user-writable files.
- The closed list of installer file-derived switchboard flags contains **only**
  `switchboard.secure-set-value` -> `--switchboard-allow-secure-set-value`.
- New flags default to **forbidden**.
