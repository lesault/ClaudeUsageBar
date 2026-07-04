# Changelog

All notable changes to ClaudeUsageBar. Newest entries at the top of each section.
Keep the `[Unreleased]` section in reverse-chronological order.

## [Unreleased]

### Fixed
- No longer crashes on a malformed `utilization` (NaN, infinity, or an absurdly
  large number) — values are validated as finite and clamped to 0–100, so a bad
  payload degrades to `⚠︎` instead of trapping and triggering a launchd restart
  loop.
- A 200 response with missing/renamed usage windows, or a non-numeric
  `utilization`, no longer renders a healthy-looking green `0%`. Such a window
  shows `—`; if no window is usable the fetch is treated as failed (keeps the
  last-known numbers with `⚠︎`).
- The menu-bar title's severity colour is now derived from the same rounded
  percentage that is displayed, so the number and its colour band can no longer
  disagree at a boundary (e.g. `69.5` → shown as `70%` in orange, not green).

### Changed
- The Keychain read now runs off the main thread, so a pending Keychain prompt or
  a slow `security` call can no longer beach-ball the UI or stall the menu opening.
- Poll loop backs off exponentially (60 s → 5 min cap) while fetches fail and
  resets to 60 s on success; overlapping refreshes are coalesced and the timer
  now sets a tolerance so the OS can batch wakeups (lower energy use).
- Menu-open only triggers a network refresh when the current data is stale
  (>30 s) instead of on every open.
- Network requests use a dedicated ephemeral `URLSession` that refuses redirects
  (defence-in-depth for the Bearer token); default TLS validation is unchanged.
- `build.sh` now compiles `Core.swift` + `main.swift`, fails the build if code
  signing fails (previously masked), and generates + installs + (re)starts the
  launchd agent from `$HOME` — no hardcoded user path, and no stray second
  instance from a manual `open` after a rebuild.

### Added
- Honors the HTTP `Retry-After` header on throttling/overload responses (`429`,
  `529` Overloaded, `503`):
  when the server asks the app to wait, the next poll is delayed at least that
  long (capped at 1 hour) instead of retrying on the shorter exponential-backoff
  schedule. During the cooldown the dropdown shows a `Rate limited · retry at
  <clock>` row and opening the menu no longer forces a refresh (the explicit
  **Refresh Now** item still works). This stops the app from re-tripping a rate
  limit while the `⚠︎` marker is showing. The backoff/cooldown interval decision
  is pure, testable logic in `Core.swift` (`Backoff`).
- Extracted the pure logic into `Core.swift` and added a dependency-free test
  runner (`Tests.swift` + `run-tests.sh`, compiled with `swiftc`, no package
  manager) covering parsing, formatting, severity thresholds, and the crash/
  degradation guards above.
- Governance pipeline: `.claude/skills/governance/` + `.claude/agents/` (adapted
  from the Yuzu framework) — 8-gate review runbook with security, docs,
  swift-safety, macOS-integration, performance, QA, correctness (happy/unhappy/
  consistency), chaos, and release-readiness agents. Run with `/governance <range>`.
  (Maintainer-local — `.claude/` is gitignored and not shipped in the repo.)
- Project `CLAUDE.md` documenting hard invariants and the governance policy.

## [1.0] — initial

### Added
- Native menu-bar app (`main.swift`) showing Claude Code session (5-hour) and
  weekly (7-day) usage: percent used/remaining and reset times, polled every 60 s
  from the Anthropic OAuth usage endpoint.
- `build.sh` — compiles with `swiftc -O`, installs to `~/Applications`, ad-hoc
  signs the bundle.
- launchd auto-start agent (`local.claudeusagebar`) — starts at login, relaunches
  on crash, respects ⌘Q.
