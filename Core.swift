import Foundation

// Pure, Foundation-only logic shared by the app (main.swift) and the test runner
// (Tests.swift). No AppKit, no top-level side effects, no I/O — everything here is
// a value transformation so it can be compiled into a headless test binary.

// MARK: - Model

struct Limit {
    var percent: Double      // utilization, 0-100 (used) — guaranteed finite & clamped
    var resetsAt: Date?
}

struct Usage {
    var session: Limit?      // five_hour window
    var weekly: Limit?       // seven_day window
    var fetchedAt: Date
}

// Severity band for a utilization percentage. Kept AppKit-free so it is testable
// without a status bar; main.swift maps it to an NSColor.
enum Severity {
    case ok        // green
    case warn      // orange
    case critical  // red

    static func from(percent: Double) -> Severity {
        if percent >= 90 { return .critical }
        if percent >= 70 { return .warn }
        return .ok
    }
}

// MARK: - Parsing (defends invariant #6: never crash, never show a false number)

enum Parse {
    /// Parses the usage JSON object. Returns nil when *neither* window carries a
    /// usable number — the caller treats that as a failed fetch (keeps last-good
    /// numbers + shows ⚠︎) rather than rendering a healthy-looking "0%".
    static func usage(_ obj: [String: Any], now: Date) -> Usage? {
        let session = limit(obj["five_hour"] as? [String: Any])
        let weekly = limit(obj["seven_day"] as? [String: Any])
        if session == nil && weekly == nil { return nil }
        return Usage(session: session, weekly: weekly, fetchedAt: now)
    }

    /// A window is valid only if `utilization` is a *finite* number. A missing,
    /// non-numeric (e.g. JSON string), NaN/Inf, or absurd value yields nil — never
    /// a silent 0%. Finite values are clamped to 0-100 so the render path can never
    /// trap on `Int(Double)` overflow.
    static func limit(_ d: [String: Any]?) -> Limit? {
        guard let d = d,
              let num = d["utilization"] as? NSNumber,
              case let pct = num.doubleValue,
              pct.isFinite
        else { return nil }
        let clamped = min(100, max(0, pct))
        var resetsAt: Date?
        if let s = d["resets_at"] as? String { resetsAt = date(s) }
        return Limit(percent: clamped, resetsAt: resetsAt)
    }

    /// ISO-8601 with an offset, with or without fractional seconds. Absolute instant
    /// (rendered in local time later, per invariant #7).
    static func date(_ s: String) -> Date? {
        if let d = isoFrac.date(from: s) { return d }
        return isoPlain.date(from: s)
    }

    /// An HTTP `Retry-After` header (RFC 9110 §10.2.3) as a non-negative delay in
    /// seconds from `now`. Accepts either delta-seconds ("120") or an HTTP-date
    /// ("Wed, 21 Oct 2015 07:28:00 GMT"). Returns nil when the header is absent or
    /// unparseable (caller falls back to its own backoff); a value in the past
    /// clamps to 0. Never negative, never non-finite — so the caller can't schedule
    /// a bogus timer from a hostile header.
    static func retryAfter(_ header: String?, now: Date) -> TimeInterval? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        if let secs = Double(raw) {                       // delta-seconds form
            return secs.isFinite ? max(0, secs) : nil
        }
        if let d = httpDate.date(from: raw) {             // HTTP-date form
            return max(0, d.timeIntervalSince(now))
        }
        return nil
    }

    // Cached formatters — construction is expensive and these run per render/poll.
    // Read-only after setup (no formatOptions mutation), so safe to share across the
    // background parse and the main-thread render.
    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    // RFC 1123 fixed-format date, the canonical HTTP-date form for Retry-After.
    // POSIX locale + GMT so parsing is independent of the user's locale/timezone.
    private static let httpDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()
}

// MARK: - Poll scheduling

// Pure backoff/cooldown arithmetic, kept out of main.swift so the scheduling
// decision is unit-testable without launching AppKit (see Tests.swift).
enum Backoff {
    static let base: TimeInterval = 60           // steady-state poll interval
    static let cap: TimeInterval = 300           // exponential-backoff ceiling (5 min)
    static let maxRetryAfter: TimeInterval = 3600 // ceiling on a server-supplied cooldown (1 h)

    /// Exponential backoff for a run of consecutive failures: 60 s, 120, 240, then
    /// pinned at the 300 s cap.
    static func failureInterval(failures: Int) -> TimeInterval {
        min(cap, base * Double(1 << min(max(0, failures), 3)))
    }

    /// A server `Retry-After` delay (seconds) resolved to an absolute instant from
    /// `now`, clamped to `maxRetryAfter` so a hostile/huge header can't freeze polling
    /// indefinitely. Returns nil when there is no cooldown to honor.
    static func cooldownUntil(retryAfter: TimeInterval?, now: Date) -> Date? {
        guard let ra = retryAfter else { return nil }
        return now.addingTimeInterval(min(maxRetryAfter, max(0, ra)))
    }

    /// Fold a freshly-observed failure into the standing cooldown. A new `Retry-After`
    /// extends the deadline (the later instant wins); a failure carrying *no* header
    /// must NOT erase a still-pending server cooldown — it's preserved until it lapses,
    /// then dropped. This stops an unrelated header-less failure (a timeout, a 5xx)
    /// during a cooldown from silently resuming polling and re-tripping the rate limit.
    static func mergedCooldown(current: Date?, retryAfter: TimeInterval?, now: Date) -> Date? {
        let fresh = cooldownUntil(retryAfter: retryAfter, now: now)
        let pending = current.flatMap { $0 > now ? $0 : nil }   // drop an expired cooldown
        guard let f = fresh else { return pending }
        guard let p = pending else { return f }
        return max(f, p)
    }

    /// The next poll delay: never shorter than the failure backoff, and never earlier
    /// than a server-imposed cooldown. Always in `[base, maxRetryAfter]`.
    static func nextInterval(failures: Int, cooldownUntil: Date?, now: Date) -> TimeInterval {
        let backoff = failureInterval(failures: failures)
        guard let until = cooldownUntil else { return backoff }
        return max(backoff, max(0, until.timeIntervalSince(now)))
    }
}

// MARK: - Formatting

enum Fmt {
    /// Countdown to `date`. `now` is injectable for deterministic tests.
    static func relative(to date: Date?, now: Date = Date()) -> String {
        guard let date = date else { return "—" }
        let secs = Int(date.timeIntervalSince(now))
        if secs <= 0 { return "now" }
        let m = secs / 60, h = m / 60, d = h / 24
        if d >= 1 { return "\(d)d \(h % 24)h" }
        if h >= 1 { return "\(h)h \(m % 60)m" }
        return "\(m)m"
    }

    /// Absolute reset time in the user's local timezone. Weekly windows show the
    /// weekday + date; session windows show just the clock.
    static func clock(_ date: Date?, weekly: Bool) -> String {
        guard let date = date else { return "—" }
        return (weekly ? weeklyClock : sessionClock).string(from: date)
    }

    static func time(_ date: Date) -> String { timeClock.string(from: date) }

    private static let weeklyClock = formatter("EEE d MMM, HH:mm")
    private static let sessionClock = formatter("HH:mm")
    private static let timeClock = formatter("HH:mm:ss")
    private static func formatter(_ pattern: String) -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = pattern
        return f
    }
}
