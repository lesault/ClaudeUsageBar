import Cocoa

// The AppKit shell: Keychain read, network fetch, and menu-bar rendering.
// All pure value logic (parsing, formatting, severity, the model) lives in
// Core.swift so it can be unit-tested headlessly (see Tests.swift / run-tests.sh).

// MARK: - Fetcher

enum Fetcher {
    static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    // Dedicated session: ephemeral (no cookie/credential/disk cache) with a delegate
    // that refuses redirects, so the Bearer token can never be forwarded to another
    // host if the endpoint ever 3xx-redirects. Default TLS cert validation is
    // untouched (invariant #5).
    private static let session: URLSession = {
        URLSession(configuration: .ephemeral, delegate: RedirectBlocker(), delegateQueue: nil)
    }()

    /// Reads the Claude Code OAuth access token from the macOS Keychain via `security`.
    /// The first time an unrecognised process reads this item, macOS shows a keychain
    /// prompt — click "Always Allow" once and it stops asking. This blocks on the
    /// subprocess, so callers must run it OFF the main thread (see Controller.refresh).
    static func readToken() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let raw = String(data: data, encoding: .utf8)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              let jd = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: jd) as? [String: Any]
        else { return nil }
        let inner = (obj["claudeAiOauth"] as? [String: Any]) ?? obj
        return inner["accessToken"] as? String
    }

    /// Calls back with (usage, error, retryAfter). `usage` is non-nil only on success;
    /// otherwise `error` describes the failure. `retryAfter` is the server-requested
    /// cooldown in seconds, set only when a throttling response (e.g. 429/503) carries
    /// a `Retry-After` header — the caller waits at least that long before polling
    /// again. The completion runs on a background queue — the caller hops to the main
    /// thread before touching UI.
    static func fetch(completion: @escaping (Usage?, String?, TimeInterval?) -> Void) {
        guard let token = readToken() else {
            completion(nil, "No token in Keychain", nil); return
        }
        var req = URLRequest(url: endpoint)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.timeoutInterval = 15
        session.dataTask(with: req) { data, resp, err in
            if let err = err { completion(nil, err.localizedDescription, nil); return }
            guard let http = resp as? HTTPURLResponse else {
                completion(nil, "No response", nil); return
            }
            guard http.statusCode == 200 else {
                // Honor a server-supplied Retry-After ONLY on throttling/overload
                // responses so we back off exactly as long as asked. 429 = rate limited,
                // 529 = Anthropic "Overloaded", 503 = unavailable. Other failures (e.g. a
                // 401 expired token) must NOT arm a cooldown — that would suppress the
                // user's menu-open recovery after re-login.
                let throttled = [429, 503, 529].contains(http.statusCode)
                let retry = throttled
                    ? Parse.retryAfter(http.value(forHTTPHeaderField: "Retry-After"), now: Date())
                    : nil
                let hint = http.statusCode == 401 ? " — open Claude Code to refresh login" : ""
                completion(nil, "HTTP \(http.statusCode)\(hint)", retry); return
            }
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { completion(nil, "Bad JSON", nil); return }
            guard let u = Parse.usage(obj, now: Date()) else {
                // 200 but no usable window (missing/renamed/garbage fields): treat as a
                // failed fetch so the UI keeps last-good numbers + ⚠︎, never a false 0%.
                completion(nil, "Unexpected usage response", nil); return
            }
            completion(u, nil, nil)
        }.resume()
    }
}

/// Refuses every HTTP redirect so a Bearer-carrying request can never be replayed
/// against an attacker-chosen origin. Does not implement any auth-challenge method,
/// so default TLS cert validation is preserved.
final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// MARK: - Menu bar controller

final class Controller: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var current: Usage?
    private var lastError: String?
    private var timer: Timer?
    private var inFlight = false
    private var failures = 0
    private var retryUntil: Date?        // server-imposed earliest next fetch (from a Retry-After)

    func start() {
        item.button?.title = "…"
        menu.delegate = self
        item.menu = menu
        refresh()
        scheduleNext()
    }

    // Self-rescheduling poll: 60 s on success, exponential backoff to a 5-minute cap
    // while failing (avoids hammering the endpoint through, e.g., an expired-token
    // 401). A server Retry-After (from a 429/503) overrides the cap: we never poll
    // before `retryUntil`. The interval decision is pure logic in Backoff (Core.swift)
    // so it stays testable. Tolerance lets the OS coalesce wakeups to save energy.
    private func scheduleNext() {
        timer?.invalidate()
        let interval = Backoff.nextInterval(failures: failures, cooldownUntil: retryUntil, now: Date())
        let t = Timer(timeInterval: interval, repeats: false) { [weak self] _ in self?.refresh() }
        t.tolerance = interval * 0.25
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    @objc func refresh() {
        if inFlight { return }               // coalesce overlapping timer/menu/manual triggers
        inFlight = true
        DispatchQueue.global(qos: .utility).async {
            Fetcher.fetch { [weak self] usage, error, retryAfter in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.inFlight = false
                    if let u = usage {
                        self.current = u; self.lastError = nil; self.failures = 0
                        self.retryUntil = nil
                    } else {
                        self.lastError = error; self.failures += 1
                        // Honor a server Retry-After (clamped so a hostile header can't
                        // freeze the widget), but never let a header-less failure erase a
                        // still-pending cooldown — that would re-trip the rate limit.
                        self.retryUntil = Backoff.mergedCooldown(
                            current: self.retryUntil, retryAfter: retryAfter, now: Date())
                    }
                    self.render()
                    self.scheduleNext()
                }
            }
        }
    }

    private func nsColor(for s: Severity) -> NSColor {
        switch s {
        case .ok: return .systemGreen
        case .warn: return .systemOrange
        case .critical: return .systemRed
        }
    }

    // Title text + optional color for one window. A missing/invalid window renders
    // "—" (never a fabricated "0%"), and the color is derived from the SAME rounded
    // integer that is displayed, so number and band can't disagree at a boundary.
    private func segment(_ label: String, _ limit: Limit?) -> (text: String, color: NSColor?) {
        guard let p = limit?.percent else { return ("\(label) —", nil) }
        let n = Int(p.rounded())             // p is already clamped 0-100 in Parse.limit
        return ("\(label) \(n)%", nsColor(for: Severity.from(percent: Double(n))))
    }

    // Updates only the menu-bar title. The dropdown is rebuilt lazily on open
    // (menuNeedsUpdate) so we never swap an open menu out from under the user.
    private func render() {
        guard let btn = item.button else { return }
        guard let u = current else { btn.title = "⚠︎"; return }
        let s = segment("S", u.session)
        let w = segment("W", u.weekly)
        let title = s.text + "  " + w.text + (lastError != nil ? " ⚠︎" : "")
        let attr = NSMutableAttributedString(string: title)
        attr.addAttribute(.font, value: NSFont.menuBarFont(ofSize: 0),
                          range: NSRange(location: 0, length: attr.length))
        if let color = s.color, let r = title.range(of: s.text) {
            attr.addAttribute(.foregroundColor, value: color, range: NSRange(r, in: title))
        }
        btn.attributedTitle = attr
    }

    // While a server Retry-After cooldown is active, say so — otherwise a frozen
    // "Updated HH:mm" timestamp reads like a hung app rather than a deliberate wait.
    private func addCooldownRow(_ m: NSMenu) {
        if let until = retryUntil, Date() < until {
            m.addItem(disabledRow("Rate limited · retry at \(Fmt.clock(until, weekly: false))"))
        }
    }

    private func disabledRow(_ s: String, indent: Bool = false) -> NSMenuItem {
        let it = NSMenuItem(title: (indent ? "    " : "") + s, action: nil, keyEquivalent: "")
        it.isEnabled = false
        return it
    }

    private func header(_ s: String) -> NSMenuItem {
        let it = NSMenuItem(title: s, action: nil, keyEquivalent: "")
        it.isEnabled = false
        it.attributedTitle = NSAttributedString(string: s, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        return it
    }

    // NSMenuDelegate: populate the existing menu in place right before it displays,
    // so the "resets in" countdown is recomputed fresh on every open.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if let u = current {
            menu.addItem(header("Session · 5-hour window"))
            addWindow(menu, u.session, weekly: false)
            menu.addItem(.separator())
            menu.addItem(header("Weekly · 7-day window"))
            addWindow(menu, u.weekly, weekly: true)
            menu.addItem(.separator())
            menu.addItem(disabledRow("Updated \(Fmt.time(u.fetchedAt))"))
            if let e = lastError { menu.addItem(disabledRow("⚠︎ \(e)")) }
            addCooldownRow(menu)
        } else if let e = lastError {
            menu.addItem(disabledRow("Unavailable: \(e)"))
            addCooldownRow(menu)
        } else {
            menu.addItem(disabledRow("Loading…"))
        }
        menu.addItem(.separator())
        let r = NSMenuItem(title: "Refresh Now", action: #selector(refresh), keyEquivalent: "r")
        r.target = self
        menu.addItem(r)
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApp.terminate(_:)), keyEquivalent: "q"))
    }

    // Refresh data when the menu opens only if what we have is stale (>30 s), so
    // rapid opens don't spawn a fetch each time. While a server Retry-After cooldown
    // is in effect, don't auto-fetch — that would defeat the backoff and re-trip the
    // rate limit. (The explicit "Refresh Now" item is still honored.)
    func menuWillOpen(_ menu: NSMenu) {
        if let until = retryUntil, Date() < until { return }
        if current == nil || Date().timeIntervalSince(current!.fetchedAt) > 30 {
            refresh()
        }
    }

    private func addWindow(_ m: NSMenu, _ limit: Limit?, weekly: Bool) {
        guard let l = limit else { m.addItem(disabledRow("no data", indent: true)); return }
        let used = Int(l.percent.rounded())
        let remaining = max(0, 100 - used)
        m.addItem(disabledRow("\(used)% used  ·  \(remaining)% remaining", indent: true))
        m.addItem(disabledRow("resets in \(Fmt.relative(to: l.resetsAt))  (\(Fmt.clock(l.resetsAt, weekly: weekly)))", indent: true))
    }
}

// MARK: - Entry

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = Controller()
controller.start()
app.run()
