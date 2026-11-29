# ADR: Desktop floor slot — explicit transactions for exclusive tools

- **Status:** Proposed. Not implemented. This ADR describes planned behavior: no tool, flag or
  config named here exists in any release yet, and the README tool tables are unchanged.
- **Date:** 2026-11-29
- **Issue:** [#184](https://github.com/openabdev/openab-computer/issues/184) (problem statement and
  design posters); decision of record in
  [this comment](https://github.com/openabdev/openab-computer/issues/184#issuecomment-7240042579)
- **Related:** [openabdev/openab-sb#20](https://github.com/openabdev/openab-sb/issues/20) (caller
  identity and audit at the switchboard), [`reverse-attach.md`](reverse-attach.md),
  [`docs/tool-profiles.md`](../tool-profiles.md), [`docs/ui-tools.md`](../ui-tools.md)

## Context

Several agents can drive one computer at the same time: through direct `/mcp`, through a
switchboard that routes many callers down one attach socket, or through a lent session. Browser
work parallelizes, because each caller can use its own tab or context. Some tools cannot be
shared:

- `mouse` and `key` inject input into the one desktop session.
- `ui_action` presses, focuses and sets values in the frontmost app, and `activate: true` changes
  which app is frontmost.
- `osascript` can activate apps and move windows.

Pointer, keyboard and window focus are **one coupled resource**. If agent A clicks while agent B
switches windows, A's click lands in B's window. A lock per tool does not help: A's `mouse` and
B's `osascript` hold different locks and still collide. The unit of exclusion has to be the whole
desktop, for the same reason one PTY needs floor control.

A lock per call is also not enough. An agent takes a `screenshot` or `ui_snapshot`, reasons about
it, then clicks at the coordinates it saw. If another agent moves a window between the snapshot
and the click, the click is stale even though each call was exclusive on its own. That
time-of-check to time-of-use (TOCTOU) gap between observing and acting is the core problem in
issue #184.

Today the daemon has no notion of a holder. Exclusive calls from different callers interleave in
arrival order.

## Alternatives considered

| Alternative | Outcome |
|---|---|
| **A. Explicit transaction tools.** The caller calls `floor_acquire`, then observes and acts, then calls `floor_release`. Exclusive tools refuse to run outside a held floor. | **Chosen.** See the decision below. |
| **B. Implicit exclusive session.** The connection (MCP session) takes the floor at its first exclusive call and holds it until idle or disconnect, optionally with a `floor_release` tool to hand it back early. | Rejected. A snapshot taken *before* the first exclusive call runs outside the floor, so the observe step of observe-then-act is unprotected. That is exactly the TOCTOU gap above. Fixing it means taking the floor on the first read, which would put every `screenshot` under the floor and serialize readers. |
| **Lock per tool** (one mutex for `mouse`, one for `key`, …) | Rejected in the issue. The resource is coupled; separate locks let a click and a focus change from two callers interleave. |
| **Lock per call** (one desktop mutex held only for the duration of each exclusive call) | Rejected in the issue. Each call is exclusive but the snapshot-to-click sequence is not, so the TOCTOU gap remains. |
| **Bare lock with no expiry** | Rejected in the issue. A crashed or hung holder would block the desktop until someone intervenes. Hence a lease with a TTL and a fencing token. |

The council split on A versus B: Sol recommended A, Opus recommended B with an optional
`floor_release`, and the independent reviewer (fable) recommended A. The maintainer accepted A.
The
deciding argument is the one in row B: only an explicit transaction can cover the observe step
together with the act step. The cost of A is that callers must call two more tools; a caller that
forgets `floor_acquire` gets a clear refusal rather than a silent race, and a caller that forgets
`floor_release` is bounded by the lease.

## Decision

**Exclusive tools run only inside an explicit floor transaction, opened with `floor_acquire` and
closed with `floor_release`.** All of the following is planned, not built.

1. **One floor per computer.** There is exactly one desktop floor per running daemon. A caller
   holds it or does not; there is no shared or partial hold.
2. **Exclusive tools need the floor.** `mouse`, `key`, `ui_action` and `osascript` are refused
   with a clear error when the calling session does not hold the floor. The refusal says the
   floor is held and gives the floor epoch, so the caller can decide to wait or give up. Whether
   it also names the holder is left to the implementation PR: over a switchboard that would show
   one caller another caller's identity. The exact set of
   exclusive tools is fixed in the implementation PR, starting from these four. On Linux, where
   `ui_action` and `osascript` do not exist, the set is `mouse` and `key`.
3. **The transaction is the atomic unit.** The intended sequence is
   `floor_acquire → screenshot / ui_snapshot → mouse / key / ui_action → floor_release`. The
   transaction belongs to the MCP session that acquired it.
4. **Lease plus fencing token, never a bare lock.** Each `floor_acquire` grants a lease with a
   TTL that the holder may renew a limited number of times, under a hard cap per transaction.
   Each grant also issues a fencing token that increases monotonically. The daemon manages the
   token and rejects an exclusive call that carries a stale one, so a holder whose lease expired
   cannot act after a new holder took over. Whether callers see the token is open (question 1).
   Refusals and snapshots expose the floor epoch (items 2 and 7); whether the epoch is the same
   value as the fencing token is part of question 1.
5. **No preemption inside a transaction, with one exception.** A waiting caller never takes the
   floor from a holder mid-transaction; it waits for release or expiry. The exception is the
   human: physical input on the machine (a real mouse move, click or key press) revokes the
   current lease immediately. Events that openab-computer injects itself do not count as human
   input. The holder's next exclusive call is refused with the reason "revoked by local input".
6. **Waiting order: human, then interactive agents, then background callers.** A background
   caller is an agent doing unattended work, a priority class unrelated to the `exec_*` job
   tools in item 8. Background callers yield before acquiring. Their wait is bounded so
   continuous interactive load cannot starve them forever; the bound is open (question 2). How a
   caller is classified as interactive or background is not decided here and belongs to the
   implementation PR.
7. **Read-only tools stay outside the floor.** `screenshot`, `ui_snapshot` and `sys_info` never
   acquire or wait for the floor. `screenshot` and `ui_snapshot` results are stamped with the
   current floor epoch and holder (or "free"; the holder-identity caveat in item 2 applies), so a
   caller can tell whether what it sees is
   protected by its own transaction or is a glimpse that may already be stale.
8. **Tools outside the floor.** `browser_*` tools work in their own tabs or contexts and do not
   take the floor. `exec` (`bash` on Linux) and the `exec_*` job tools do not take it either; a shell command can still
   change focus (for example `open -a`), and the floor does not police that.
9. **Audit.** Every acquire, renew, release, expiry, revocation and exclusive call is recorded
   with the caller identity, so that after a mis-click the question "who held the floor at that
   second?" has an answer. The record format is open (question 3).

### Proposed defaults (not final)

These are working values from the decision comment, to be validated by measurement before
they ship. They are proposals, not decisions. The decision comment lists two behaviors under the
same working defaults, and they are working choices to validate in the same way: physical input
revoking the lease (item 5), and read-only results stamped with epoch and holder (item 7).

| Setting | Proposed value |
|---|---|
| Lease TTL | 45 s |
| Renewals per transaction | at most 2 |
| Hard cap per transaction | 135 s (45 s × 3: the first lease plus two renewals) |
| Background caller wait | soft bound of 5 min |

## Open questions

These are deliberately left open. This ADR does not answer them; each needs its own decision
before or during implementation.

1. **Open: fencing-token visibility.** The daemon manages the fencing token. Should callers see
   it (returned by `floor_acquire` and passed back on each exclusive call), or should the daemon
   carry it implicitly per MCP session so callers never handle it? Visible tokens make stale
   holders explicit but add an argument to every exclusive tool; implicit tokens keep the tool
   schemas unchanged but tie correctness to session identity, including across a switchboard.
2. **Open: starvation bound.** The exact bound on how long a background caller can wait under
   continuous interactive load, and what happens when it is reached (for example, the caller jumps
   ahead of waiting interactive callers, or `floor_acquire` returns a timeout). The 5 min figure
   above is a proposal only.
3. **Open: audit format.** Whether floor events use the same record format and identity fields as
   the switchboard caller-identity work in [openab-sb#20](https://github.com/openabdev/openab-sb/issues/20)
   (which proposes recording node, user and tags alongside `principal`), or a separate format in
   this daemon's own audit log. openab-sb#20 is itself open, so aligning with it may mean waiting
   for it.

## Consequences

**Bought**

- A caller that observes and acts inside one transaction cannot have its click redirected by
  another agent's focus change.
- A crashed or hung holder blocks the desktop for at most one lease, and for at most the hard
  cap in total.
- A human at the machine always wins.
- Readers keep their throughput, and every snapshot says whether it was taken under a floor.

**Paid**

- Two new tools, and every caller that uses `mouse`, `key`, `ui_action` or `osascript` must change:
  today those calls work without a transaction, and under this design they are refused outside
  one. Rollout needs a release note and probably a transition period; that plan belongs to the
  implementation PR.
- The daemon must tell injected input from physical input on both macOS and Linux. The mechanism
  is not chosen here.
- Holder identity over a switchboard depends on the daemon seeing distinct sessions for distinct
  callers, which ties this design to the switchboard's session handling.

## Non-goals

- Coordinating browser tabs or contexts between callers.
- Sandboxing `exec`. The floor is cooperative for shell commands.
- Preempting a holder mid-transaction for anything other than physical human input.
