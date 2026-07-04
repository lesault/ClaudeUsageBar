# ClaudeUsageBar

A native macOS menu-bar indicator for Claude Code usage. Built with Apple's Swift
toolchain only — no third-party dependencies.

## What it shows

- **Menu-bar title:** `S <n>%  W <n>%` — Session (5-hour) usage on the left, its
  percentage coloured green (`<70%`) / orange (`≥70%`) / red (`≥90%`) by pressure;
  Weekly (7-day) usage on the right, shown uncoloured.
  - Before the first successful fetch the title reads `…`; if that first fetch
    fails it reads `⚠︎` alone (no numbers), with the reason in the dropdown
    (`Loading…`, or `Unavailable: <reason>` such as `Unavailable: No token in
    Keychain`).
  - Once data has loaded, a later failed refresh keeps the last-known `S/W`
    numbers with a trailing `⚠︎`, and adds an `⚠︎ <reason>` row to the dropdown.
  - A window whose data is missing or unparseable shows `—` (never a
    fabricated `0%`).
- **Dropdown:**
  - **Session · 5-hour window** — `<n>% used · <n>% remaining`, `resets in … (clock)`
  - **Weekly · 7-day window** — `<n>% used · <n>% remaining`, `resets in … (clock)`
  - Last-updated time, **Refresh Now** (⌘R), **Quit** (⌘Q)

Reset times are shown in your local timezone. The dropdown countdown is recomputed
each time the menu opens (it doesn't tick while the menu stays open). Polls every
60 seconds on success, backing off to a 5-minute maximum while a fetch keeps
failing, plus a refresh on menu-open when the current data is stale.

If the server responds to a poll with a rate-limit / overload / unavailable status
(HTTP 429, 529, or 503) carrying a `Retry-After` header, the app waits at least that long
(capped at 1 hour) before polling again, rather than re-tripping the limit on the
normal backoff schedule. During that cooldown the dropdown shows a `Rate limited ·
retry at <clock>` row, and opening the menu does **not** force a refresh — use
**Refresh Now** if you want to try immediately.

## How it works

Reads your existing Claude Code OAuth token from the macOS Keychain
(`Claude Code-credentials`) and calls
`https://api.anthropic.com/api/oauth/usage` — the same endpoint Claude Code's
`/usage` command uses. The token is held in memory only and sent solely as a
`Bearer` header to that endpoint over a dedicated ephemeral session that refuses
redirects; it is never logged, stored, or shown.

## Requirements

- **macOS 13 (Ventura) or later.**
- **Xcode Command Line Tools** — provides `swiftc` to build from source. If
  `./build.sh` reports `swiftc: command not found`, run `xcode-select --install`.
- **Claude Code, installed and signed in.** This app has no login of its own — it
  reads the OAuth token that Claude Code stores in your Keychain
  (`Claude Code-credentials`). If you don't use Claude Code, or aren't signed in,
  there's no token to read and the indicator shows `⚠︎` with
  `Unavailable: No token in Keychain`.

## Install

```bash
git clone https://github.com/lesault/ClaudeUsageBar.git
cd ClaudeUsageBar
./build.sh   # compiles, installs to ~/Applications, installs the launchd agent, and starts it
```

`build.sh` builds the bundle, generates the launchd agent for your account, and
starts (or restarts) it — you don't need to `open` it yourself.

On first Keychain access macOS shows a prompt — *"…wants to use the 'Claude
Code-credentials' item."* Click **Always Allow** once. (The grant is remembered
for the system `security` helper that reads the item, so rebuilding the app does
not re-prompt.)

## Auto-start at login

`build.sh` installs a launchd agent at
`~/Library/LaunchAgents/local.claudeusagebar.plist` (generated from your `$HOME`,
so it is not tied to one account) — it starts at login, relaunches if it crashes,
and stays quit when you ⌘Q.

```bash
# stop for this session
launchctl bootout gui/$(id -u)/local.claudeusagebar
# start again
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.claudeusagebar.plist
# after a rebuild, pick up the new binary
launchctl kickstart -k gui/$(id -u)/local.claudeusagebar
# disable auto-start permanently
launchctl disable gui/$(id -u)/local.claudeusagebar
```

## Development & governance

The app is two files: `Core.swift` (pure, Foundation-only logic — parsing,
formatting, severity) and `main.swift` (the AppKit shell — Keychain, networking,
menu-bar rendering). Splitting the pure logic out lets it be unit-tested without
launching the app. See `CLAUDE.md` for the hard invariants (token hygiene,
main-thread UI, TLS, graceful degradation).

Run the tests (Apple toolchain only, no package manager):

```bash
./run-tests.sh   # compiles Core.swift + Tests.swift with swiftc and runs them
```

The multi-gate governance review is a **maintainer-local** tool: its agents and
runbook live under `.claude/`, which is intentionally gitignored and is therefore
**not present after a fresh clone**. When it is available, review a change with:

```
/governance <commit-range>
```

This runs the adapted review (security, docs, swift-safety, macOS-integration,
performance, QA, correctness, chaos, release-readiness).
