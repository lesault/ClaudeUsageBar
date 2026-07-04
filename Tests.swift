import Foundation

// Standalone test runner for the pure logic in Core.swift. No XCTest, no SwiftPM —
// compiled directly with `swiftc Core.swift Tests.swift` (see run-tests.sh), which
// keeps the "no package manager" invariant intact. Exits non-zero on any failure.

var failures = 0
func check(_ cond: Bool, _ msg: String) {
    if cond { print("  ✓ \(msg)") } else { failures += 1; print("  ✗ \(msg)") }
}
func eq<T: Equatable>(_ got: T, _ want: T, _ msg: String) {
    check(got == want, "\(msg)  (got \(got), want \(want))")
}

// A fixed reference instant so countdown math is deterministic.
let now = Date(timeIntervalSince1970: 1_700_000_000)
func at(_ offset: TimeInterval) -> Date { now.addingTimeInterval(offset) }

@main
struct TestMain {
static func main() {
print("Parse.limit")
check(Parse.limit(nil) == nil, "nil dict → nil")
check(Parse.limit([:]) == nil, "missing utilization → nil (not 0%)")
eq(Parse.limit(["utilization": 42.5])?.percent, 42.5, "double utilization")
eq(Parse.limit(["utilization": 71])?.percent, 71, "int utilization bridges to 71")
check(Parse.limit(["utilization": "50"]) == nil, "string utilization → nil (B3: no silent 0%)")
check(Parse.limit(["utilization": NSNull()]) == nil, "null utilization → nil")
eq(Parse.limit(["utilization": 150])?.percent, 100, "over-100 clamps to 100")
eq(Parse.limit(["utilization": -5])?.percent, 0, "negative clamps to 0")
eq(Parse.limit(["utilization": 1e20])?.percent, 100, "absurd finite value clamps, no trap (B1)")
check(Parse.limit(["utilization": Double.infinity]) == nil, "Inf → nil (B1: no trap)")
check(Parse.limit(["utilization": Double.nan]) == nil, "NaN → nil (B1: no trap)")
check(Parse.limit(["utilization": 10])?.resetsAt == nil, "missing resets_at → nil date, limit still valid")
check(Parse.limit(["utilization": 10, "resets_at": "garbage"])?.resetsAt == nil, "bad resets_at → nil date, limit still valid")
check(Parse.limit(["utilization": 10, "resets_at": "2026-07-04T18:30:00Z"])?.resetsAt != nil, "good resets_at parses")

print("Parse.date")
check(Parse.date("2026-07-04T12:00:00.000Z") != nil, "fractional seconds")
check(Parse.date("2026-07-04T12:00:00Z") != nil, "no fractional seconds")
check(Parse.date("garbage") == nil, "garbage → nil")
eq(Parse.date("2026-07-04T12:00:00+02:00"), Parse.date("2026-07-04T10:00:00Z"), "offset resolves to same absolute instant")

print("Parse.usage")
check(Parse.usage([:], now: now) == nil, "empty object → nil (B2: no healthy 0%)")
check(Parse.usage(["foo": 1], now: now) == nil, "unrelated keys → nil (B2)")
check(Parse.usage(["five_hour": ["utilization": "x"]], now: now) == nil, "only window unparseable → nil (B2)")
do {
    let u = Parse.usage(["five_hour": ["utilization": 10]], now: now)
    check(u != nil && u?.session != nil && u?.weekly == nil, "session only → weekly nil, usage valid")
}
do {
    let u = Parse.usage(["five_hour": ["utilization": 10], "seven_day": ["utilization": 20]], now: now)
    eq(u?.session?.percent, 10, "both present: session")
    eq(u?.weekly?.percent, 20, "both present: weekly")
}

print("Parse.retryAfter")
check(Parse.retryAfter(nil, now: now) == nil, "nil header → nil (caller uses own backoff)")
check(Parse.retryAfter("", now: now) == nil, "empty header → nil")
check(Parse.retryAfter("   ", now: now) == nil, "whitespace-only → nil")
check(Parse.retryAfter("garbage", now: now) == nil, "unparseable → nil")
eq(Parse.retryAfter("120", now: now), 120, "delta-seconds → 120")
eq(Parse.retryAfter(" 90 ", now: now), 90, "delta-seconds trims whitespace")
eq(Parse.retryAfter("0", now: now), 0, "zero delta → 0")
eq(Parse.retryAfter("-5", now: now), 0, "negative delta clamps to 0")
check(Parse.retryAfter("nan", now: now) == nil, "non-finite delta → nil (no bogus timer)")
check(Parse.retryAfter("inf", now: now) == nil, "infinite delta → nil (no bogus timer)")
// now == 2023-11-14T22:13:20Z (Tue). HTTP-date form is resolved against `now`.
eq(Parse.retryAfter("Tue, 14 Nov 2023 22:15:20 GMT", now: now), 120, "HTTP-date → seconds from now")
eq(Parse.retryAfter("Tue, 14 Nov 2023 22:00:00 GMT", now: now), 0, "past HTTP-date clamps to 0")
eq(Parse.retryAfter("1.5", now: now), 1.5, "fractional delta preserved (not truncated)")
eq(Parse.retryAfter("1e2", now: now), 100, "exponent form parses via Double (documents permissiveness)")
check(Parse.retryAfter("1e400", now: now) == nil, "overflow exponent → Inf → nil")
check(Parse.retryAfter("Tue, 14 Nov 2023 22:15:20 gmt", now: now) == nil, "lowercase 'gmt' → nil (fixed-format, case-sensitive)")

print("Backoff.failureInterval")
eq(Backoff.failureInterval(failures: 0), 60, "0 failures → 60 s base")
eq(Backoff.failureInterval(failures: 1), 120, "1 failure → 120 s")
eq(Backoff.failureInterval(failures: 2), 240, "2 failures → 240 s")
eq(Backoff.failureInterval(failures: 3), 300, "3 failures → 300 s cap")
eq(Backoff.failureInterval(failures: 99), 300, "many failures pinned at 300 s cap")
eq(Backoff.failureInterval(failures: -1), 60, "negative failures floored to base (no shift underflow)")

print("Backoff.cooldownUntil")
check(Backoff.cooldownUntil(retryAfter: nil, now: now) == nil, "no retry-after → nil (no cooldown)")
eq(Backoff.cooldownUntil(retryAfter: 120, now: now), at(120), "120 s cooldown → now+120")
eq(Backoff.cooldownUntil(retryAfter: -5, now: now), now, "negative cooldown clamps to now")
eq(Backoff.cooldownUntil(retryAfter: 99999, now: now), at(3600), "huge cooldown clamped to 1 h ceiling")

print("Backoff.mergedCooldown")
check(Backoff.mergedCooldown(current: nil, retryAfter: nil, now: now) == nil, "no cooldown, no header → nil")
eq(Backoff.mergedCooldown(current: nil, retryAfter: 120, now: now), at(120), "fresh header arms cooldown")
// UP-1: a header-less failure must NOT erase a still-pending cooldown.
eq(Backoff.mergedCooldown(current: at(600), retryAfter: nil, now: now), at(600), "header-less failure preserves pending cooldown (UP-1)")
check(Backoff.mergedCooldown(current: at(-30), retryAfter: nil, now: now) == nil, "expired cooldown + no header → dropped")
eq(Backoff.mergedCooldown(current: at(600), retryAfter: 120, now: now), at(600), "shorter new header keeps the later pending deadline")
eq(Backoff.mergedCooldown(current: at(120), retryAfter: 600, now: now), at(600), "longer new header extends the deadline")
eq(Backoff.mergedCooldown(current: at(-30), retryAfter: 120, now: now), at(120), "expired pending + fresh header → fresh cooldown")

print("Backoff.nextInterval")
eq(Backoff.nextInterval(failures: 0, cooldownUntil: nil, now: now), 60, "no cooldown → base backoff")
eq(Backoff.nextInterval(failures: 3, cooldownUntil: nil, now: now), 300, "no cooldown, failing → backoff cap")
eq(Backoff.nextInterval(failures: 0, cooldownUntil: at(600), now: now), 600, "long cooldown overrides short backoff")
eq(Backoff.nextInterval(failures: 3, cooldownUntil: at(120), now: now), 300, "short cooldown floored by longer backoff")
eq(Backoff.nextInterval(failures: 0, cooldownUntil: at(-30), now: now), 60, "expired cooldown → base backoff (never < base)")

print("Fmt.relative")
eq(Fmt.relative(to: nil, now: now), "—", "nil → dash")
eq(Fmt.relative(to: at(0), now: now), "now", "0s → now")
eq(Fmt.relative(to: at(-10), now: now), "now", "past → now")
eq(Fmt.relative(to: at(59), now: now), "0m", "59s → 0m")
eq(Fmt.relative(to: at(60), now: now), "1m", "60s → 1m")
eq(Fmt.relative(to: at(3599), now: now), "59m", "3599s → 59m")
eq(Fmt.relative(to: at(3600), now: now), "1h 0m", "3600s → 1h 0m")
eq(Fmt.relative(to: at(86399), now: now), "23h 59m", "86399s → 23h 59m")
eq(Fmt.relative(to: at(86400), now: now), "1d 0h", "86400s → 1d 0h")
eq(Fmt.relative(to: at(90000), now: now), "1d 1h", "25h → 1d 1h")
check(!Fmt.relative(to: at(300 * 365 * 86400), now: now).isEmpty, "far-future date does not crash")

print("Fmt.clock (run under TZ=UTC for determinism)")
let reset = Parse.date("2026-07-04T18:30:00Z")
eq(Fmt.clock(reset, weekly: false), "18:30", "session clock → HH:mm")
check(Fmt.clock(reset, weekly: true).hasSuffix("4 Jul, 18:30"), "weekly clock → EEE d MMM, HH:mm")
eq(Fmt.clock(nil, weekly: false), "—", "nil → dash")

print("Severity.from")
eq(Severity.from(percent: 0), .ok, "0 → ok")
eq(Severity.from(percent: 69.9), .ok, "69.9 → ok")
eq(Severity.from(percent: 70), .warn, "70 → warn")
eq(Severity.from(percent: 89.9), .warn, "89.9 → warn")
eq(Severity.from(percent: 90), .critical, "90 → critical")
eq(Severity.from(percent: 100), .critical, "100 → critical")

print("")
if failures == 0 {
    print("All tests passed ✓")
    exit(0)
} else {
    print("\(failures) test(s) FAILED ✗")
    exit(1)
}
}
}
