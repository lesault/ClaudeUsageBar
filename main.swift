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

    /// Calls back with (usage, error). Exactly one is non-nil. The completion runs on
    /// a background queue — the caller hops to the main thread before touching UI.
    static func fetch(completion: @escaping (Usage?, String?) -> Void) {
        guard let token = readToken() else {
            completion(nil, "No token in Keychain"); return
        }
        var req = URLRequest(url: endpoint)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.timeoutInterval = 15
        session.dataTask(with: req) { data, resp, err in
            if let err = err { completion(nil, err.localizedDescription); return }
            guard let http = resp as? HTTPURLResponse else {
                completion(nil, "No response"); return
            }
            guard http.statusCode == 200 else {
                let hint = http.statusCode == 401 ? " — open Claude Code to refresh login" : ""
                completion(nil, "HTTP \(http.statusCode)\(hint)"); return
            }
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { completion(nil, "Bad JSON"); return }
            guard let u = Parse.usage(obj, now: Date()) else {
                // 200 but no usable window (missing/renamed/garbage fields): treat as a
                // failed fetch so the UI keeps last-good numbers + ⚠︎, never a false 0%.
                completion(nil, "Unexpected usage response"); return
            }
            completion(u, nil)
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

    private static let basePoll: TimeInterval = 60
    private static let maxPoll: TimeInterval = 300

    func start() {
        item.button?.title = "…"
        menu.delegate = self
        item.menu = menu
        refresh()
        scheduleNext()
    }

    // Self-rescheduling poll: 60 s on success, exponential backoff to a 5-minute cap
    // while failing (avoids hammering the endpoint through, e.g., an expired-token
    // 401). Tolerance lets the OS coalesce wakeups to save energy.
    private func scheduleNext() {
        timer?.invalidate()
        let interval = min(Controller.maxPoll, Controller.basePoll * Double(1 << min(failures, 3)))
        let t = Timer(timeInterval: interval, repeats: false) { [weak self] _ in self?.refresh() }
        t.tolerance = interval * 0.25
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    @objc func refresh() {
        if inFlight { return }               // coalesce overlapping timer/menu/manual triggers
        inFlight = true
        DispatchQueue.global(qos: .utility).async {
            Fetcher.fetch { [weak self] usage, error in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.inFlight = false
                    if let u = usage {
                        self.current = u; self.lastError = nil; self.failures = 0
                    } else {
                        self.lastError = error; self.failures += 1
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
        } else if let e = lastError {
            menu.addItem(disabledRow("Unavailable: \(e)"))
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
    // rapid opens don't spawn a fetch each time.
    func menuWillOpen(_ menu: NSMenu) {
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
